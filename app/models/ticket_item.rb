class TicketItem < ApplicationRecord
  default_scope do
    if (ids = SurfGroupVisibility.group_ids)
      where(event_id: Event.select(:id)).or(where(event_id: nil, group_id: ids))
    end
  end

  include SiteNotifiable

  attr_readonly :wechat_fee_bps, :platform_fee_bps, :wechat_fee_cents, :platform_fee_cents,
                :organizer_net_cents, :fee_rule_id, :legacy_fee_pool
  before_create :snapshot_wechat_fees, if: -> { payment_provider == "wechat" }

  def fee_rates
    return WechatFeeRule::ORIGINAL unless wechat_fee_bps
    WechatFeeRule::Rates.new(wechat_fee_bps, platform_fee_bps, fee_rule_id)
  end

  def snapshot_wechat_fees
    self.attributes = WechatFeeRule.current(event&.group_id || group_id).snapshot(amount.to_i)
  end
  belongs_to :user, optional: true
  belongs_to :ticket
  belongs_to :event, optional: true
  belongs_to :participant, optional: true
  belongs_to :payment_method, optional: true
  belongs_to :group, optional: true
  belongs_to :coupon, optional: true

  has_many :refund_requests, dependent: :destroy
  has_many :refunds, dependent: :destroy
  # dependent: nil — an order's history outlives the order. Cascading the
  # delete would erase exactly the record a chargeback needs.
  has_many :ticketing_activities, as: :subject, class_name: "Ticketing::Activity", dependent: nil

  class InvalidTransition < StandardError; end

  # The order state machine (design/PAYMENTS_PLAN.md §3.6). Wire names are
  # kept from the legacy vocabulary — pending == awaiting_payment,
  # succeeded == paid, timeout == expired — because the deployed frontend
  # matches on these strings. "unbounded" (sails' unclaimed email-grant
  # state) was removed 2026-07-30; that flow lives in GroupInvite now.
  #
  #   pending ──(payment verified)──► succeeded ──► refunded | partially_refunded | disputed
  #      └──(user cancel | sweeper)──► cancelled | timeout
  #   disputed ──(dispute won)──► succeeded, (lost/conceded)──► refunded
  TRANSITIONS = {
    "pending"             => %w[succeeded cancelled timeout],
    # succeeded → cancelled is allowed only for a FREE order (nothing to
    # refund), so a comped/free RSVP can be withdrawn. A paid order must go
    # through the refund flow; #transition! enforces that below, not just the
    # controller.
    "succeeded"           => %w[refunded partially_refunded disputed cancelled],
    "partially_refunded"  => %w[refunded partially_refunded disputed],
    "disputed"            => %w[succeeded refunded],
    "cancelled"           => [],
    "timeout"             => [],
    "refunded"            => []
  }.freeze

  validates :status, inclusion: { in: TRANSITIONS.keys }
  validates :ticket_type, inclusion: { in: %w(event group membership_card) }

  enum :auth_type, { free: "free", payment: "payment", badge: "badge", invite: "invite" }

  scope :awaiting_registration_approval, -> {
    joins(:participant).where(status: %w[pending succeeded], participants: { status: "pending" })
  }

  # Every status change funnels through here so the allowed-transition table
  # is actually enforced — nothing else may write `status`.
  #
  # It is also where the audit row is written, for the same reason: this is
  # the one place a status change is guaranteed to pass through, so recording
  # here cannot be forgotten at a call site.
  # `metadata:` is a separate kwarg rather than part of **attrs on purpose:
  # everything in attrs is written as a column, so a stray audit field there
  # raises UnknownAttributeError from inside a payment.
  def transition!(to, source: "system", actor: nil, reason: nil, action: nil, metadata: {}, **attrs)
    with_lock do
      to = to.to_s
      from = status
      unless TRANSITIONS.fetch(status, []).include?(to)
        raise InvalidTransition, "ticket_item #{id}: #{status} → #{to}"
      end
      if status == "succeeded" && to == "cancelled" && amount.to_i.positive?
        raise InvalidTransition, "ticket_item #{id} was paid — refund it instead of cancelling"
      end
      update!(attrs.merge(status: to))

      Ticketing::Activity.record!(
        self, action || Ticketing::Activity.action_for_transition(from, to),
        source: source, from: from, to: to, actor: actor, reason: reason,
        **{ provider: payment_provider, amount: amount, currency: currency }.merge(metadata)
      )
    end
  end

  # Non-transition events worth remembering: a retry, a rejected callback, a
  # prepay re-issued. None of them change status, which is exactly why the
  # status column can never explain them.
  def record_activity!(action, source:, actor: nil, reason: nil, **metadata)
    Ticketing::Activity.record!(self, action, source: source, actor: actor, reason: reason, **metadata)
  end

  scope :active_group_passes, ->(user_id, group_id) {
    where(user_id: user_id, group_id: group_id, ticket_type: "group",
      status: %w[succeeded partially_refunded], group_pass_revoked_at: nil).includes(:ticket)
  }

  scope :with_private_track_grants, -> { where("cardinality(ticket_items.private_track_ids) > 0") }

  attr_writer :private_track_grant_snapshot

  before_validation :assign_private_track_grants, on: :create, if: -> { ticket_type == "group" }

  def assign_private_track_grants
    return unless ticket

    self.private_track_scope_ids = @private_track_grant_snapshot || ticket.private_track_ids
    self.private_track_ids = private_track_scope_ids if private_track_ids.empty?
  end
  private :assign_private_track_grants

  # Only meaningful for group tickets: checks whether this ticket's date/track
  # restrictions grant access to a specific event within the group.
  def check_permission(event)
    return false unless ticket_type == "group"

    return false unless group_id == event.group_id && event.start_time && event.end_time

    group_zone = event.group.timezone.presence
    group_zone = "Asia/Hong_Kong" if group_zone == "Hongkong"
    tz = ActiveSupport::TimeZone[group_zone || "UTC"] || ActiveSupport::TimeZone[event.event_timezone]
    event_period = (event.start_time.in_time_zone(tz).to_date..event.end_time.in_time_zone(tz).to_date)

    return false unless ticket.group_pass_covers_dates?(event_period)

    if private_track_scope_ids.present?
      return false unless private_track_scope_ids.include?(event.track_id.to_s)
    end

    if ticket.tracks_allowed.present?
      event_tracks = Array(event.tags) + [event.track_id.to_s].reject(&:empty?)
      return false unless ticket.tracks_allowed.intersect?(event_tracks)
    end

    true
  end

  def self_service_deadline
    start = event&.local_start
    return unless ticket_type == "event" && start

    date = start.to_date - 1
    start.time_zone.local(date.year, date.month, date.day)
  end

  def cancel_free_ticket!(actor:, deadline:)
    event&.lock!
    holder = participant
    transition!(:cancelled, source: "api", actor: actor, metadata: { self_service: true, deadline: deadline })
    release_resources!
    settle_participant!(holder) do
      notify_self_service_cancellation(holder)
    end
  end

  # An InvalidTransition so callers that already turn a refused move into a
  # user-facing error (registration review, webhooks) handle it the same way.
  PaymentStillOpen = Class.new(InvalidTransition)

  def cancel(source: "api", actor: nil, provider_closed: false)
    with_lock do
      next unless status == "pending"

      # A crypto order counts as open once its transaction was reported: the
      # money may already be on its way, bound to this order's id.
      if !provider_closed && %w[stripe wechat evm].include?(payment_provider) &&
          (provider_ref.present? || payment_provider == "wechat")
        outcome = Ticketing::PaymentClosure.check(self, record_payment: false)
        unless outcome == :closed
          raise PaymentStillOpen, "payment could not be closed; check the order status and retry"
        end
      end
      close!("cancelled", source: source, actor: actor)
    end
  end

  def timeout(source: "sweeper")
    close!("timeout", source: source)
  end

  def private_track_payment_denied?
    event && !EventPolicy.new(user, event).private_track_access?
  end

  def accepts_payment_confirmation?
    status == "pending" || (%w[cancelled timeout].include?(status) &&
      (private_track_payment_blocked_at? || event&.cancellation_started?))
  end

  # Confirms payment on every rail (crypto verify_payment, webhook
  # set_payment_status, and stripe_callback all funnel through here) so the
  # succeed-side effects can't drift between paths. Verification of the payment
  # itself happens in the controller before this is called.
  def confirm_payment!(txhash: nil, sender_address: nil, source: "system", actor: nil)
    attrs = { paid_at: Time.current }
    attrs[:txhash] = txhash if txhash.present?
    attrs[:sender_address] = sender_address if sender_address.present?
    # Read before with_lock: its reload resets previously_new_record?.
    just_created = previously_new_record?

    with_lock do
      if event&.cancellation_started?
        return unless %w[pending cancelled timeout].include?(status)

        previous = status
        if previous == "pending"
          transition!(:succeeded, source: source, actor: actor, **attrs)
        else
          # Confirmed funds can arrive after a local timeout or cancellation.
          # Keep them refundable, even after the reservation has been released.
          update!(attrs.merge(status: "succeeded"))
        end
        record_activity!("payment_received_after_event_cancellation", source: source, actor: actor,
          previous_status: previous, transaction_id: txhash)
        notify_owner_of_late_payment(actor)
        return
      end

      return if private_track_payment_blocked_at? && !accepts_payment_confirmation?
      if accepts_payment_confirmation? && (private_track_payment_blocked_at? || private_track_payment_denied?)
        record_payment_without_track_access!(attrs, source: source, actor: actor)
        return
      end

      newly_paid = participant && participant.payment_status != "succeeded"
      # membership_card's grant EXTENDS on every call — unlike the "group"
      # branch below, it has no exists?-based idempotency to fall back on — so
      # it must only run on the transition that actually pays this order, not
      # on a repeat webhook/callback for an order that was already succeeded
      # (Stripe and friends deliver webhooks at-least-once; this method is
      # explicitly written to tolerate repeat calls, see newly_paid above).
      # A free order is created already succeeded and confirmed once, on the
      # same instance, straight after its INSERT — that is its first
      # confirmation too, or a free membership_card would never grant anything.
      # Repeat webhooks load a fresh record, where previously_new_record? is false.
      first_confirmation = status != "succeeded" || just_created
      if status == "succeeded"
        # Already-paid items (free path creates them succeeded directly, and
        # this also runs for the confirm side effects) just take the attrs.
        update!(attrs)
      else
        transition!(:succeeded, source: source, actor: actor, **attrs)
      end
      if ticket_type == "group" && group && !group.memberships.active.exists?(user_id: user_id)
        group.add_member(user_id, "member")
      elsif ticket_type == "membership_card" && group && first_confirmation
        group.grant_or_extend_membership(user_id, ticket.membership_duration_days.days)
      end
      if participant
        participant.refresh_payment_status!
        participant.transition!(:attending, payment_due_at: nil) if participant.status == "awaiting_payment"
        participant.notify_registration!(initiator: actor || user)
      end
      # Only on the first confirmation — a repeat webhook/callback for an
      # already-succeeded purchase shouldn't re-email the buyer.
      EventMailer.ticket_purchased(participant_id: participant.id).deliver_later if newly_paid && participant.seated?
      notify_group_owner
    end
  end

  def notify_group_owner
    return unless ticket_type == "group" && group.present? && status == "succeeded"
    return if group_owner_notified_at

    group_owner = group.users.joins(:memberships).where(memberships: { role: "owner" }).first
    return unless group_owner&.email.present?

    update!(group_owner_notified_at: Time.current)
    GroupMailer.ticket_purchased(ticket_item_id: id, recipient: group_owner.email).deliver_later
  end

  private

  def record_payment_without_track_access!(attrs, source:, actor:)
    event.lock!
    previous = status
    holder = participant
    paid = attrs.merge(participant_id: nil, private_track_payment_blocked_at: private_track_payment_blocked_at || Time.current)
    if status == "pending"
      transition!(:succeeded, source: source, actor: actor, **paid)
    else
      update!(paid.merge(status: "succeeded"))
    end
    release_resources!
    settle_participant!(holder) { event.promote_waitlist!(initiator: actor || event.owner) }
    ticketing_activities.create!(action: "payment_received_without_private_track_access",
      source: source, actor: actor, metadata: { previous_status: previous, transaction_id: txhash })
    notify_owner_of_late_payment(actor)
  end

  # Money arrived for an order that can no longer be honoured; the organizer
  # has to refund it by hand.
  def notify_owner_of_late_payment(actor)
    Activity.create!(item: event, initiator: actor || user || event.owner, receiver: event.owner,
      action: "event/late_payment_requires_refund", payload: { ticket_item_id: id, event_id: event_id })
  end

  # Shared teardown for cancel/timeout: releases the reserved ticket unit and
  # refunds the coupon usage consumed at RSVP. The seat is NOT given back here
  # — that follows the participant's status, in Participant#sync_event_seat!.
  def close!(new_status, source: "system", actor: nil)
    with_lock do
      next unless status == "pending"

      event&.lock!
      closing_participant = participant
      transition!(new_status, source: source, actor: actor, participant_id: nil)
      release_resources!
      # Withdraw the person only when this was their LAST live order. They may
      # hold several for one event (a second ticket type, a re-purchase after
      # an abandoned checkout); cancelling one used to flip the participant to
      # cancelled outright, dropping an attendance they had already paid for.
      settle_participant!(closing_participant, reason: new_status)
    end
  end

  # Keeps the participant's summary in step with its orders, and withdraws
  # them only if nothing live is left. Public because a lost dispute has the
  # same outcome as a full refund and settles from the webhook.
  public def settle_participant!(target = participant, reason: nil)
    return unless target

    target.with_lock do
      live = TicketItem.where(participant_id: target.id, status: %w[pending succeeded partially_refunded disputed])
                       .where.not(id: id)
      if live.none? && !target.status.in?(%w[cancelled declined])
        target.transition!(:cancelled, cancellation_reason: reason, payment_due_at: nil)
        yield if block_given?
      else
        target.refresh_payment_status!
      end
    end
  end

  # Finalizes a refund that Stripe has confirmed (webhook, sweeper, or
  # reconciliation) and applies the decision-#10 side effects: a full refund
  # releases the seat/coupon/count, cancels the participant, and revokes a
  # group-ticket auto-join membership; a partial refund moves money only.
  public def apply_refund_success!(refund, source: "webhook")
    with_lock do
      next if refund.reload.status == "succeeded"

      event&.lock! if refund.full_refund
      refund.update!(status: "succeeded")
      if refund.full_refund
        holder = participant
        transition!(:refunded, source: source, reason: refund.reason, metadata: { refund_id: refund.id })
        release_resources!
        settle_participant!(holder) do
          notify_self_service_cancellation(holder, refund: refund) if refund.self_service?
        end
        revoke_purchase_membership!
        if ticket_type == "group" && user_id && group&.tracks&.private_tracks&.exists?
          ActiveRecord.after_all_transactions_commit do
            PrivateTrackPaymentClosureJob.perform_later(group_id: group_id, user_ids: [user_id])
          end
        end
      else
        transition!(:partially_refunded, source: source, reason: refund.reason, metadata: { refund_id: refund.id })
      end
    end
  end

  def notify_self_service_cancellation(holder, refund: nil)
    cancelled_at = holder.cancelled_at.iso8601
    Activity.create!(item: holder, initiator: user, action: "registration/withdrawal_recorded",
      payload: { event_id: event_id, user_id: user_id, status: "cancelled",
        self_service: true, ticket_item_id: id, refund_id: refund&.id })
    ActiveRecord.after_all_transactions_commit do
      EventMailer.self_service_cancellation(ticket_item_id: id, participant_id: holder.id,
        cancelled_at: cancelled_at, refund_id: refund&.id).deliver_later
    end
  end
  private :notify_self_service_cancellation

  # Only the plain membership the purchase auto-join created — never an
  # owner/manager role the user holds for other reasons.
  public def revoke_purchase_membership!
    return unless ticket_type == "group" && group

    return if TicketItem.active_group_passes(user_id, group.id).exists?

    group.memberships.find_by(user_id: user_id, role: "member")&.destroy
  end

  # Inventory is handed back exactly once per order, guarded by released_at —
  # never inferred from status. A second close/expire/refund path arriving
  # later becomes a no-op instead of double-crediting quantity or the coupon.
  # Public: the sweeper and the refund finalizer call it directly.
  #
  # Order-scoped only: the ticket unit and the coupon usage belong to THIS
  # order. The event's seat does not — one person can hold several orders, and
  # an order can exist for someone who was never seated, so decrementing here
  # took a seat away that this order never occupied. That now lives on the
  # participant (Participant#sync_event_seat!).
  public def release_resources!
    with_lock do
      next if released_at

      update!(released_at: Time.current)
      coupon&.decrement!(:order_usage_count) if coupon && coupon.order_usage_count.to_i > 0
      # An unlimited ticket reserves no unit (inventory_reserved: false).
      ticket.release! if inventory_reserved?
      Ticketing::Activity.record!(self, "inventory_released", source: "system",
        coupon_id: coupon_id, ticket_id: ticket_id)
    end
  end
end
