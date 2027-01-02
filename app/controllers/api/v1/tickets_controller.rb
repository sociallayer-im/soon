class Api::V1::TicketsController < Api::BaseController
  skip_before_action :authenticate!, only: %i[set_payment_status list_group_ticket_types check_coupon coupon_price]
  before_action :authenticate_optional!, only: %i[check_coupon coupon_price]
  before_action :set_event, only: %i[create update destroy rsvp join_waitlist leave_waitlist waitlist_roster remove_waitlist_entry]
  before_action :set_ticket, only: %i[update destroy rsvp]

  STRIPE_MIN_CENTS = PaymentMethod::STRIPE_MIN_CENTS

  # How long an unpaid order holds its inventory before the sweeper expires
  # it. Uniform across rails (PAYMENTS_PLAN §6.5): sized to Stripe's 30-min
  # Checkout Session floor plus slack.
  RESERVATION_TTL = 35.minutes

  # Raised when a coupon is exhausted between quoting and checkout; rolls back rsvp.
  class CouponUnavailable < StandardError; end

  # POST /api/v1/events/:event_id/tickets
  def create
    authorize @event, :manage_tickets?
    return if stripe_setting_rejected?(@event)
    return if wechat_organizer_rejected?(@event)
    return if new_payment_method_rejected?(@event)
    ticket = @event.with_lock do
      if @event.participants.where(status: "waitlisted").exists?
        return render_error("resolve the waitlist before adding tickets")
      end

      @event.tickets.create(ticket_params)
    end
    if ticket.persisted?
      render json: TicketBlueprint.render(ticket, view: :extended), status: :created
    else
      render_error(ticket.errors.full_messages.join(", "))
    end
  end

  # PATCH /api/v1/events/:event_id/tickets/:ticket_id
  def update
    authorize @event, :manage_tickets?
    return render_not_found unless @ticket
    authorize @event.group, :manage?, policy_class: GroupPolicy if @ticket.private_track_ids.present?
    return if stripe_setting_rejected?(@event)
    return if wechat_organizer_rejected?(@event)
    return if new_payment_method_rejected?(@event, @ticket)

    attrs = ticket_params.to_h
    # total_quantity (Surf mini program) is the whole allocation, sold and
    # reserved units included; quantity stores only what is left to sell.
    total_supplied = params.require(:ticket).key?(:total_quantity)
    return render_error("quantity and total_quantity cannot be changed together") if total_supplied && attrs.key?("quantity")

    saved = @event.with_lock do
      @ticket.reload.lock!
      if total_supplied
        raw = params.require(:ticket)[:total_quantity]
        if raw.nil? || raw == ""
          attrs["quantity"] = nil
        else
          return render_error("total_quantity must be a non-negative integer") unless raw.to_s.match?(/\A\d+\z/)

          occupied = @ticket.ticket_items.where(inventory_reserved: true, released_at: nil).count
          return render_error("total_quantity cannot be below reserved or sold tickets (#{occupied})") if raw.to_i < occupied

          attrs["quantity"] = raw.to_i - occupied
        end
      end
      @ticket.update(attrs)
    end
    if saved
      render json: TicketBlueprint.render(@ticket, view: :extended)
    else
      render_error(@ticket.errors.full_messages.join(", "))
    end
  end

  # DELETE /api/v1/events/:event_id/tickets/:ticket_id
  # Sold tickets must stay (ticket_items reference them) — retire with status
  # "inactive" instead; unsold tickets are destroyed outright.
  def destroy
    authorize @event, :manage_tickets?
    return render_not_found unless @ticket
    authorize @event.group, :manage?, policy_class: GroupPolicy if @ticket.private_track_ids.present?

    @event.with_lock do
      if @ticket.ticket_items.exists? || @event.ticket_waitlist_entries.where(ticket: @ticket).exists?
        @ticket.update!(status: "inactive")
      else
        @ticket.destroy!
      end
    end
    head :no_content
  end

  # GET /api/v1/events/:event_id/tickets
  def index
    event = Event.find(params[:event_id])
    authorize event, :show? if event.track&.requires_private_pass?
    render_collection event.tickets, blueprint: TicketBlueprint, view: :extended
  end

  # GET /api/v1/tickets/list_group_ticket_types?group_id=
  def list_group_ticket_types
    group = Group.find_by(id: params[:group_id]) || Group.find_by(name: params[:group_id]) || Group.find_by(nickname: params[:group_id])
    return render_not_found unless group

    render json: TicketBlueprint.render(group.tickets)
  end

  # POST /api/v1/tickets/:event_id/:ticket_id/rsvp   (event_id = params[:event_id], ticket_id = params[:ticket_id])
  def rsvp
    if @ticket&.ticket_type == "group"
      current_user.with_lock { @event.with_lock { create_rsvp } }
    else
      @event.with_lock { create_rsvp }
    end
  end

  def join_waitlist
    @event.with_lock do
      set_ticket
      return render_not_found unless @ticket
      return unless ticket_registration_allowed?
      waitlist = Ticketing::Waitlist.new(@event)
      return render_error("waitlist is only available for paid event tickets") unless waitlist.supported?(@ticket)

      return render_error("you already have a registration or order for this event") if waitlist.existing_registration?(current_user)

      entries = @event.ticket_waitlist_entries
      if (entry = entries.active.find_by(user: current_user))
        return render_error("leave your current ticket waitlist before joining another") if entry.ticket_id != @ticket.id
        return render json: entry.buyer_state
      end
      if @event.participant_capacity_error.nil? && (@ticket.quantity.nil? || @ticket.quantity.positive?)
        return render json: { error: "A ticket is available now. Open the ticket to check out.", code: "TICKET_AVAILABLE" }, status: :unprocessable_entity
      end

      entry = entries.create!(ticket: @ticket, user: current_user)
      entry.record_activity!("registration/ticket_waitlist_joined", current_user)
      render json: entry.buyer_state, status: :created
    end
  end

  def leave_waitlist
    @event.with_lock do
      entry = @event.ticket_waitlist_entries.active.find_by(user: current_user, ticket_id: params[:ticket_id])
      cancel_waitlist_entry(entry, "registration/ticket_waitlist_left")
    end
    head :no_content
  end

  def waitlist_roster
    authorize @event, :update?
    entries = @event.ticket_waitlist_entries.active
      .includes(:user).order(:created_at, :id)
    render_collection entries, blueprint: TicketWaitlistEntryBlueprint
  end

  def remove_waitlist_entry
    authorize @event, :update?
    @event.with_lock do
      entry = @event.ticket_waitlist_entries.active.find_by(id: params[:entry_id])
      cancel_waitlist_entry(entry, "registration/ticket_waitlist_removed")
    end
    head :no_content
  end

  def create_rsvp
    set_ticket
    return render_not_found unless @ticket
    return unless ticket_registration_allowed?
    waitlist = Ticketing::Waitlist.new(@event)
    waitlist_entry = @event.ticket_waitlist_entries.active.find_by(user: current_user, ticket: @ticket)
    participant = Participant.find_by(event: @event, user: current_user)
    if !participant&.seated? && (error = @event.participant_capacity_error(excluding_participant: participant))
      return render_waitlist_error("TICKET_WAITLIST_AVAILABLE", error) if waitlist.supported?(@ticket)
      return render_error(error)
    end
    # A live order for THIS ticket already exists — a double-click, or a retry
    # during the post-payment confirmation window. Reserving again would hold a
    # second unit of inventory for one seat; the existing order is what needs
    # finishing (checkout_session hands back its open Stripe session).
    # Deliberately per-ticket: buying a DIFFERENT ticket type of the same event
    # stays allowed.
    if TicketItem.exists?(event_id: @event.id, ticket_id: @ticket.id, user_id: current_user.id, status: "pending")
      return render_error("you already have an unpaid order for this ticket")
    end
    if TicketItem.exists?(event_id: @event.id, ticket_id: @ticket.id, user_id: current_user.id, status: %w[succeeded partially_refunded])
      return render_error("you already have a paid order for this ticket")
    end
    FormBuilder.check_answers!(@event, params[:answers], params[:form_revision])
    if @event.form_id && FormBuilder.missing_required_answers?(@event.form.form_fields, params[:answers])
      return render_error("missing required form fields")
    end
    unless @ticket.reserve!
      return render_waitlist_error("TICKET_WAITLIST_AVAILABLE", "run out of ticket") if waitlist.supported?(@ticket)
      return render_error("run out of ticket")
    end
    @ticket.lock!
    inventory_reserved = !@ticket.quantity.nil?

    # Buying a ticket does not skip the door: an event that requires approval
    # or sells a need_approval ticket puts the buyer in "pending" until a
    # manager approves them. An application form alone does not. rsvp used to hardcode
    # "attending", so paying bypassed approval entirely — while the free join
    # path (participants#create) honoured it.
    is_manager = current_user.memberships.exists?(group: @event.group, role: %w[manager owner])
    needs_approval = !is_manager &&
      (@event.require_approval || @ticket.need_approval)
    new_status = needs_approval ? "pending" : "attending"

    # A withdrawn (soft-deleted) participant is reused rather than re-inserted
    # — (user_id, event_id) is unique — and registered_at is re-stamped since
    # they signed up again.
    was_seated = participant&.seated?
    if participant.nil?
      participant = @event.participants.new(user: current_user, status: new_status, registered_at: Time.current, message: params[:message])
    elsif participant.cancelled? || participant.status == "declined"
      participant.assign_attributes(status: new_status, registered_at: Time.current, message: params[:message])
    end

    ticket_item =
      if @ticket.payment_methods.any?
        build_paid_ticket_item(participant)
      else
        TicketItem.new(ticket_type: @ticket.ticket_type, status: "succeeded", user: current_user, ticket: @ticket, event: @event, participant: participant, amount: 0, original_price: 0, payment_provider: "free", paid_at: Time.current)
      end
    if performed? # an inline error was already rendered by build_paid_ticket_item
      @ticket.release! if inventory_reserved
      return
    end
    if participant.status == "pending" && ticket_item.status == "pending"
      ticket_item.reserved_until = [Ticketing::Waitlist::REVIEW_TTL.from_now, @event.end_time].compact.min
    end
    ticket_item.pricing_version = @ticket.pricing_version
    ticket_item.pricing_reason = if ticket_item.payment_method_id.nil?
      "no_payment_method"
    elsif ticket_item.original_price.to_i.zero?
      "zero_price"
    elsif ticket_item.amount.zero?
      "fully_discounted"
    else
      "priced"
    end
    ticket_item.inventory_reserved = inventory_reserved
    # Both group-scoped ticket types need the group on the order:
    # confirm_payment! grants the membership from it. membership_card orders
    # used to be left without one, so buyers were charged and never got the
    # membership they paid for.
    ticket_item.group_id = @ticket.group_id if ticket_item.ticket_type.in?(%w[group membership_card])

    # Use a savepoint inside the event lock so handled validation errors
    # roll back the order and participant before releasing the reservation.
    ActiveRecord::Base.transaction(requires_new: true) do
      participant.save!
      # Only a seated participant counts, and only once — buying a second
      # ticket for an event you already attend must not count twice, and a
      # pending (unapproved) buyer holds no seat until approval.
      @event.increment!(:participant_count) if participant.seated? && !was_seated
      ticket_item.save!
      waitlist_entry&.update!(status: "claimed", ticket_item: ticket_item)
      @event.ticket_waitlist_entries.active.where(user: current_user).update_all(status: "cancelled", updated_at: Time.current)
      ticket_item.record_activity!("order_placed", source: "api", actor: current_user,
        amount: ticket_item.amount, currency: ticket_item.currency,
        provider: ticket_item.payment_provider, ticket_id: ticket_item.ticket_id)
      consume_coupon!(ticket_item)
      save_form_submission!(participant) if @event.form_id && (params[:answers].present? || participant.status == "pending")
      # payment_status is a summary of the orders, never set by hand:
      # confirm_payment! refreshes it for a settled order, so only an order
      # still awaiting payment needs the explicit call.
      if ticket_item.status == "succeeded"
        ticket_item.confirm_payment!
        participant.reload
      else
        participant.refresh_payment_status!
      end
    end

    waitlist.reset_after_checkout!(@ticket)
    participant.notify_registration!(initiator: current_user)
    render json: {
      participant: ParticipantBlueprint.render_as_hash(participant, view: :with_message),
      ticket_item: TicketItemBlueprint.render_as_hash(ticket_item)
    }
  rescue CouponUnavailable
    @ticket.release! if inventory_reserved
    render_error("coupon is not available")
  rescue ActiveRecord::RecordInvalid => e
    @ticket.release! if inventory_reserved
    render_error(e.record.errors.full_messages.join(", "))
  end

  private :create_rsvp

  # POST /api/v1/tickets/verify_payment
  def verify_payment
    ticket_item = TicketItem.find_by(id: params[:ticket_item_id])
    return render_error("ticket_item not found") unless ticket_item
    return render_error("not authorized", status: :forbidden) unless ticket_item.user_id == current_user.id

    if ticket_item.status == "succeeded"
      return render json: { participant: ParticipantBlueprint.render_as_hash(ticket_item.participant), ticket_item: TicketItemBlueprint.render_as_hash(ticket_item) }
    end
    return render_error("ticket_item is not pending") unless ticket_item.status == "pending"
    return unless approved_for_payment?(ticket_item)

    if ticket_item.amount.to_i > 0
      return unless payment_proof_ok?(ticket_item, chain: ticket_item.chain, txhash: params[:txhash])
    end

    ticket_item.update!(provider_ref: nil) if ticket_item.payment_provider == "evm" && ticket_item.provider_ref.present?
    ticket_item.confirm_payment!(txhash: settled_txhash(ticket_item), sender_address: params[:sender_address])
    render json: { result: "ok", participant: ParticipantBlueprint.render_as_hash(ticket_item.participant), ticket_item: TicketItemBlueprint.render_as_hash(ticket_item) }
  rescue ActiveRecord::RecordNotUnique
    # Two orders racing to claim one transaction: the unique index on txhash
    # lets only one through. Was a 500.
    render_error("this transaction was already used for another ticket")
  end

  # POST /api/v1/tickets/report_crypto_tx  {ticket_item_id, txhash}
  #
  # Called by the buyer's browser the moment a crypto payment is broadcast,
  # before it is mined. The order then outlives its 35-minute reservation
  # while that transaction is pending (TicketingSweeperJob asks the chain
  # before expiring it), instead of expiring under a payment already sent.
  # Only a hint: nothing is marked paid until the transaction verifies.
  def report_crypto_tx
    ticket_item = TicketItem.find_by(id: params[:ticket_item_id])
    return render_error("ticket_item not found") unless ticket_item
    return render_error("not authorized", status: :forbidden) unless ticket_item.user_id == current_user.id
    return render_error("ticket_item is not a crypto order") unless ticket_item.payment_provider == "evm"
    return render json: { result: "ok" } unless ticket_item.status == "pending"

    txhash = params[:txhash].to_s.strip
    return render_error("invalid txhash") unless txhash.match?(/\A0x\h{64}\z/)

    ticket_item.with_lock do
      next unless ticket_item.status == "pending"

      ticket_item.update!(provider_ref: txhash,
        reserved_until: [ ticket_item.reserved_until, 15.minutes.from_now ].compact.max)
    end
    render json: { result: "ok" }
  rescue ActiveRecord::RecordNotUnique
    render_error("this transaction was already reported for another order")
  end

  # POST /api/v1/tickets/cancel_unpaid_item
  #
  # Abandoning a registration that never completed. Cancelling releases the
  # held unit and (if it was their last live order) withdraws the participant,
  # which is what lets the person sign up again afterwards — rsvp treats a
  # cancelled participant as a fresh one.
  def cancel_unpaid_item
    ticket_item = find_ticket_item_by_order
    return render_error("ticket_item not found") unless ticket_item
    # Ownership BEFORE status: the old order answered "only for pending" for
    # someone else's order, which told a stranger its status.
    return render_error("not allowed", status: :forbidden) unless ticket_item.user_id == current_user.id
    return render json: { result: "ok", message: "only for pending ticket_item" } unless ticket_item.status == "pending"

    ticket_item.cancel(actor: current_user)
    render json: { ticket_item: TicketItemBlueprint.render_as_hash(ticket_item) }
  rescue TicketItem::PaymentStillOpen => e
    render_error(e.message)
  end

  # POST /api/v1/tickets/set_payment_status  (webhook-style, shared-secret auth)
  def set_payment_status
    return render_error("invalid next token", status: :forbidden) unless next_token_ok?

    ticket_item = find_ticket_item_by_order
    return render_error("ticket_item not found") unless ticket_item
    return render json: { result: "ok", message: "skip verify succeeded ticket_item" } if ticket_item.status == "succeeded"
    return render_error("amount invalid") if params[:amount].to_i < ticket_item.amount.to_i

    # Fiat orders confirm exclusively through a signature-verified callback or
    # the sweeper's server-side query — never through this shared-secret
    # endpoint, which skipped real verification and let any NEXT_TOKEN holder
    # mint paid tickets (PAYMENTS_PLAN §3.5). Written against the rail set so
    # a new rail is closed by default rather than open until someone notices.
    if PaymentMethod::FIAT_CHAINS.include?(ticket_item.chain)
      return render_error("#{ticket_item.chain} orders are confirmed via webhook only", status: :forbidden)
    end

    if ticket_item.amount.to_i > 0
      # The order's own chain, never one from the request: verifying on another
      # chain checks a different token contract than the order was quoted in.
      return unless payment_proof_ok?(ticket_item, chain: ticket_item.chain, txhash: params[:txhash])
    end

    ticket_item.confirm_payment!(txhash: params[:txhash], sender_address: params[:sender_address])
    render json: { participant: ParticipantBlueprint.render_as_hash(ticket_item.participant), ticket_item: TicketItemBlueprint.render_as_hash(ticket_item) }
  rescue ActiveRecord::RecordNotUnique
    render_error("this transaction was already used for another ticket")
  end

  # POST /api/v1/tickets/checkout_session  {ticket_item_id}
  #
  # Mints (or re-serves) the Stripe-hosted Checkout page for a pending stripe
  # order. One open session per order: closing the tab and clicking "pay"
  # again returns the SAME session, never an orphaned duplicate (§2.2).
  def checkout_session
    return render_not_found unless stripe_enabled?

    ticket_item = TicketItem.find_by(id: params[:ticket_item_id])
    return render_error("ticket_item not found") unless ticket_item
    return render_error("not authorized", status: :forbidden) unless ticket_item.user_id == current_user.id
    return render_error("ticket_item is not for stripe") unless ticket_item.payment_provider == "stripe"
    return render_error("ticket_item is not pending") unless ticket_item.status == "pending"
    return unless approved_for_payment?(ticket_item)

    setting = StripeSetting.find_by(id: ticket_item.stripe_setting_id)
    unless setting&.status == "active"
      return render_error("stripe is not configured for this ticket")
    end

    # The whole lookup-or-create runs under a row lock: two double-clicked
    # requests would otherwise BOTH create payable sessions carrying the same
    # metadata before either provider_ref write lands — both chargeable, only
    # one order. The lock holds across the Stripe call; that's a per-order
    # serialization, acceptable and simpler than any optimistic scheme.
    checkout = nil
    stale = false
    ticket_item.with_lock do
      # Re-check under the lock — the pre-lock check can go stale.
      if ticket_item.status != "pending" || ticket_item.event.cancellation_started?
        stale = true
        next
      end

      return unless approved_for_payment?(ticket_item)

      if ticket_item.provider_ref.present?
        existing = StripeGateway.retrieve_checkout_session(setting, ticket_item.provider_ref)
        if existing&.status == "open"
          checkout = existing
          next
        end
        unless existing&.status == "expired"
          stale = true
          next
        end
      end

      session = StripeGateway.create_checkout_session(setting, ticket_item)
      # Keep the reservation alive at least as long as the session Stripe
      # will happily accept payment on, plus sweeper slack.
      ticket_item.record_activity!("checkout_session_created", source: "api", actor: current_user,
        credential_version: setting.credential_version)
      ticket_item.update!(provider_ref: session.id, credential_version: setting.credential_version,
        reserved_until: Time.zone.at(session.expires_at) + 2.minutes)
      checkout = session
    end
    return render_error("ticket_item is no longer payable") if stale

    render json: { result: "ok", checkout_url: checkout.url, session_id: checkout.id }
  rescue Stripe::StripeError => e
    render_error("stripe error: #{e.message}")
  end

  # POST /api/v1/tickets/wechat_prepay  {ticket_item_id}
  #
  # Places the JSAPI order and returns the parameters WeixinJSBridge needs.
  # Unlike Stripe there is no reuse-the-open-session dance: WeChat keys an
  # order by out_trade_no (our ticket_item id) and only one payment can ever
  # succeed against it, so re-placing simply supersedes the previous
  # prepay_id. The row lock is still needed for the writes below and to
  # re-check the status that the pre-lock check may have read stale.
  def wechat_prepay
    return render_not_found unless wechat_pay_enabled?

    ticket_item = TicketItem.find_by(id: params[:ticket_item_id])
    return render_error("ticket_item not found") unless ticket_item
    return render_error("not authorized", status: :forbidden) unless ticket_item.user_id == current_user.id
    return render_error("ticket_item is not for wechat") unless ticket_item.payment_provider == "wechat"
    return render_error("ticket_item is not pending") unless ticket_item.status == "pending"
    return unless approved_for_payment?(ticket_item)

    setting = WechatPaySetting.find_by(id: ticket_item.wechat_pay_setting_id)
    return render_error("wechat pay is not configured for this ticket") unless setting&.status == "active"

    # JSAPI cannot place an order without the payer's openid, and it must be
    # one issued by THIS merchant's appid. Buyers who signed in by email have
    # none, so answer with a code the frontend can act on — a silent
    # snsapi_base authorize — rather than a dead end.
    openid = wechat_payer_openid(setting)
    if openid.blank?
      return render json: { error: "wechat openid required", code: "OPENID_REQUIRED" }, status: :unprocessable_entity
    end

    prepay_id = nil
    stale = false
    ticket_item.with_lock do
      if ticket_item.status != "pending" || ticket_item.event.cancellation_started?
        stale = true
        next
      end

      return unless approved_for_payment?(ticket_item)

      prepay_id = WechatPayGateway.create_jsapi_order(setting, ticket_item, payer_openid: openid)
      # Hold the seat until just past the point WeChat will still accept
      # payment, so the sweeper is never the thing that expires a payable order.
      # A second prepay on the same order is a retry — the buyer closed the
      # sheet and came back. It changes no status, so this row is the only
      # place it is ever visible.
      ticket_item.record_activity!(
        ticket_item.provider_ref.present? ? "payment_retried" : "prepay_created",
        source: "api", actor: current_user, prepay_id: prepay_id, previous_ref: ticket_item.provider_ref,
        credential_version: setting.credential_version
      )
      ticket_item.update!(provider_ref: prepay_id, credential_version: setting.credential_version,
        reserved_until: WechatPayGateway::ORDER_TTL.from_now + 2.minutes)
    end
    return render_error("ticket_item is no longer payable") if stale

    render json: { result: "ok", pay_params: WechatPayGateway.pay_params(setting, prepay_id) }
  rescue WechatPayGateway::Error => e
    render_error("wechat pay error: #{e.message}")
  end

  # POST /api/v1/tickets/:ticket_item_id/self_service_cancel
  def self_service_cancel
    item = TicketItem.find_by(id: params[:ticket_item_id], user_id: current_user.id)
    return render_not_found unless item

    request_refund(item, self_service: true)
  end

  # POST /api/v1/tickets/:ticket_item_id/refund
  def refund
    item = TicketItem.find_by(id: params[:ticket_item_id])
    return render_error("ticket_item not found") unless item
    return render_not_found if item.payment_provider == "stripe" && !stripe_enabled?
    return render_not_found if item.payment_provider == "wechat" && !wechat_pay_enabled?
    return render_error("only card and WeChat orders can be refunded here") unless fiat_refund_enabled?(item)

    authorize item, :refund?
    request_refund(item)
  end

  def request_refund(ticket_item, self_service: false)
    refund = ticket_item.with_lock do
      ticket_item.event&.lock! if self_service
      if self_service
        eligibility = self_service_cancellation(ticket_item)
        unless eligibility&.fetch(:status) == "available"
          return render json: { error: "self-service cancellation is unavailable",
            code: eligibility&.fetch(:status) || "unavailable" }, status: :unprocessable_entity
        end

        if ticket_item.amount.to_i.zero?
          ticket_item.cancel_free_ticket!(actor: current_user, deadline: eligibility[:deadline])
          next nil
        end
      end

      unless %w[succeeded partially_refunded].include?(ticket_item.status)
        return render_error("ticket_item is not refundable (status: #{ticket_item.status})")
      end
      # A WeChat refund can be addressed by our own order number, so only a
      # card order needs the stored PaymentIntent.
      if ticket_item.txhash.blank? && ticket_item.payment_provider != "wechat"
        return render_error("order has no captured payment reference")
      end

      setting = Ticketing::RefundDispatch.setting_for(ticket_item)
      return render_error("the collecting account is no longer available") unless setting

      refunds = ticket_item.refunds
      if refunds.exists?(self_service: true, status: "pending")
        return render_error("a refund for this order is already in progress")
      end
      # `amount` here is how much of the ORDER is being refunded. What the
      # buyer is actually sent can be less — see Ticketing::RefundTerms.
      remaining = ticket_item.amount.to_i - refunds.where(status: %w[pending succeeded]).sum(Arel.sql(Refund::COVERED_SQL))
      # Approving an attendee's refund application (Surf mini program) refunds
      # whatever is left, whatever amount the client sent.
      application = nil
      if !self_service && params[:refund_request_id].present?
        application = ticket_item.refund_requests.find_by(id: params[:refund_request_id])
        unless application&.status == "requested"
          return render_error("该退款申请已处理，请刷新订单")
        end
      end
      amount = !self_service && !application && params[:amount].present? ? params[:amount].to_i : remaining
      return render_error("invalid refund amount") unless amount.positive? && amount <= remaining

      terms = Ticketing::RefundTerms.for(ticket_item, covered: amount, remaining: remaining)
      return render_error("refund amount is too small to cover the service fee") unless terms.payout.positive?

      # A WeChat refund is paid out of the platform's pooled account. If the
      # group has already withdrawn the money it would be paid with other
      # groups' takings, so it is refused instead. The group row is locked so
      # this cannot interleave with a withdrawal request for the same pool.
      # The fee itself is not part of the test: failing to collect it costs
      # the platform nothing it has to pay out.
      if ticket_item.payment_provider == "wechat" && (pool = Ticketing::RefundTerms.group_for(ticket_item))
        pool.lock!
        needed = Ticketing::RefundTerms.net_reduction(ticket_item, remaining, amount)
        if Withdrawal.unclaimed_funds(pool, currency: ticket_item.currency || "cny") < needed
          return render json: { code: "INSUFFICIENT_GROUP_BALANCE",
            error: mini_program_text("this group's WeChat Pay balance has already been withdrawn and cannot cover the refund") },
            status: :unprocessable_entity
        end
      end

      refund = refunds.create!(
        requested_by: current_user, amount: terms.payout, fee_amount: terms.fee, fee_bearer: terms.bearer,
        self_service: self_service, dispatch_recoverable: true,
        currency: ticket_item.currency || (ticket_item.payment_provider == "wechat" ? "cny" : "usd"),
        full_refund: amount == remaining, reason: self_service ? nil : params[:reason].presence
      )
      # A full refund answers the attendee's open application either way.
      application ||= ticket_item.refund_requests.where(status: %w[requested failed]).order(created_at: :desc).first if refund.full_refund
      application&.update!(status: "processing", refund: refund, reviewed_at: Time.current, reviewed_by: current_user)
      ticket_item.record_activity!("refund_requested", source: "api", actor: current_user,
        reason: refund.reason, refund_id: refund.id, amount: refund.amount,
        currency: refund.currency, full_refund: refund.full_refund,
        fee_amount: refund.fee_amount, fee_bearer: refund.fee_bearer,
        self_service: self_service, deadline: eligibility&.fetch(:deadline))
      refund
    end
    return render json: { result: "ok", status: "cancelled" } unless refund

    result = Ticketing::RefundDispatch.new(refund).send_request
    if result == :failed
      return render json: { error: "Refund could not be submitted", code: "refund_failed" },
        status: :unprocessable_entity if self_service

      return render_error("refund failed: #{refund.reload.error}")
    end

    render json: { result: "ok", refund_id: refund.id, status: refund.reload.status,
      amount: refund.amount, fee_amount: refund.fee_amount, fee_bearer: refund.fee_bearer,
      awaiting_confirmation: result == :uncertain }
  rescue ActiveRecord::RecordNotUnique
    render_error("a refund for this order is already in progress")
  end

  # POST /api/v1/tickets/add_group_ticket_item
  #
  # Manager grants a group ticket to an email address. A matching account gets
  # the TicketItem + membership immediately; an unknown email gets a
  # GroupInvite (ticket_id set) that auto-accepts — see
  # GroupInvite#auto_accept_ticket_invites_for — the moment that email is
  # verified via signup/bind/trusted_signin.
  def invite_group_passes
    return render_error("select at least one group pass") unless params.key?(:ticket_ids)

    add_group_ticket_item(send_invite_email: true)
  end

  def add_group_ticket_item(send_invite_email: false)
    group_key = params[:group_id]
    group = Group.find_by(id: group_key) || Group.find_by(name: group_key) || Group.find_by(nickname: group_key)
    return render_not_found unless group
    authorize group, :manage?, policy_class: GroupPolicy

    email = params[:email].to_s.strip.downcase
    unless email.match?(URI::MailTo::EMAIL_REGEXP) && email.split("@").last.include?(".")
      return render_error("invalid email address")
    end

    user = User.find_by("LOWER(email) = ?", email)
    grant = proc do
      group.with_lock do
        scope = group.tickets.where(event_id: group.group_ticket_event_id, ticket_type: "group")
        tickets = if params.key?(:ticket_ids)
          ids = params[:ticket_ids]
          unless ids.is_a?(Array) && ids.size.between?(1, 50) && ids.all? { |id| id.is_a?(String) && id.present? }
            return render_error("select between 1 and 50 group passes")
          end
          matches = scope.where(id: ids.uniq).index_by { |ticket| ticket.id.to_s }
          return render_error("one or more passes do not belong to this group's ticket event") unless ids.all? { |id| matches.key?(id) }

          ids.uniq.map { |id| matches.fetch(id) }
        else
          legacy_ticket = scope.find_by(content: params[:title].to_s.strip)
          return render_error("ticket type not found") unless legacy_ticket

          [ legacy_ticket ]
        end

        if user
          grants = tickets.map { |ticket| grant_group_pass!(group, ticket, email, user) }
          membership = group.memberships.find_by(user: user)
          if membership
            membership.update!(active: true, expires_at: nil)
          else
            group.add_member(user.id, "member")
          end
          grants
        else
          tickets.map do |ticket|
            GroupInvite.pending_for_email(email).find_or_create_by!(
              group: group, ticket: ticket, receiver_address_type: "email", receiver_address: email, status: "sending"
            ) do |record|
              record.role = "member"
              record.sender = current_user
            end
            { ticket_id: ticket.id.to_s, status: "pending_signup" }
          end
        end
      end
    end
    results = user ? user.with_lock(&grant) : grant.call

    if send_invite_email
      GroupPassInvitationDelivery.enqueue_once!(
        group: group, recipient: email, ticket_ids: results.pluck(:ticket_id), message: params[:message].to_s
      )
    end

    render json: { result: "ok", grants: results }
  rescue TicketItem::InvalidTransition, ActiveRecord::RecordInvalid => e
    render_error(e.message)
  end

  def update_group_passes
    group = Group.resolve!(params[:group_id])
    authorize group, :manage?, policy_class: GroupPolicy

    add_ids = params.fetch(:add_ticket_ids, [])
    revoke_ids = params.fetch(:revoke_ticket_item_ids, [])
    valid_ids = [add_ids, revoke_ids].all? do |ids|
      ids.is_a?(Array) && ids.size <= 50 && ids.all? { |id| id.is_a?(String) && id.present? }
    end
    return render_error("provide up to 50 IDs per operation and at least one change") unless valid_ids && (add_ids.any? || revoke_ids.any?)

    reason = params[:reason]
    return render_error("reason must be text") unless reason.nil? || reason.is_a?(String)

    user = User.find(params[:user_id])
    results = user.with_lock do
      group.with_lock do
        return render_not_found unless group.memberships.exists?(user: user)
        return render_error("a verified account email is required to grant passes") if add_ids.any? && user.email.blank?

        tickets = group.tickets.where(event_id: group.group_ticket_event_id, ticket_type: "group", id: add_ids).index_by(&:id)
        items = TicketItem.where(user: user, group: group, ticket_type: "group", id: revoke_ids).order(:id).lock.index_by(&:id)
        return render_error("one or more ticket types do not belong to this group's ticket event") unless (add_ids - tickets.keys).empty?
        unless (revoke_ids - items.keys).empty? && items.values.all? { |item| item.group_pass_revoked_at || %w[succeeded partially_refunded].include?(item.status) }
          return render_error("only held group passes belonging to this member can be revoked")
        end

        revocations = revoke_ids.uniq.map do |id|
          item = items.fetch(id)
          if item.group_pass_revoked_at
            { ticket_item_id: id, status: "already_revoked" }
          else
            item.update!(group_pass_revoked_at: Time.current)
            item.ticketing_activities.create!(action: "group_pass_revoked", source: "api", actor: current_user, reason: reason)
            { ticket_item_id: id, status: "revoked" }
          end
        end

        grants = add_ids.uniq.map { |id| grant_group_pass!(group, tickets.fetch(id), user.email.strip.downcase, user, reason: reason) }
        { grants: grants, revocations: revocations }
      end
    end
    if results[:revocations].any? { |entry| entry[:status] == "revoked" }
      PrivateTrackPaymentClosureJob.perform_later(group_id: group.id, user_ids: [user.id])
    end
    render json: results
  rescue TicketItem::InvalidTransition, ActiveRecord::RecordInvalid => e
    render_error(e.message)
  end

  # POST /api/v1/tickets/set_coupon
  def set_coupon
    event = Event.find(params[:event_id])
    authorize event, :manage_tickets?

    # _destroy is translated to a soft delete (removed: true): ticket_items
    # keep a valid coupon_id for their audit trail, and Coupon#available?
    # stops the code redeeming. A hard destroy would sever that history.
    attrs = coupon_params.map do |c|
      if c[:_destroy].present? && c[:id].present?
        { id: c[:id], removed: true }
      else
        c.except(:_destroy)
      end
    end
    event.coupons_attributes = attrs
    return render_error(event.errors.full_messages.join(", ")) unless event.save

    render json: { result: "ok" }
  end

  # GET /api/v1/tickets/check_coupon?event_id=&code=
  def check_coupon
    coupon = Coupon.find_by(event_id: params[:event_id], code: params[:code])
    return render_not_found if coupon && !EventPolicy.new(current_user, coupon.event).private_track_access?
    coupon = nil if coupon&.removed # a soft-deleted code looks like no code at all
    render json: { coupon: coupon ? CouponBlueprint.render_as_hash(coupon, view: :with_code) : nil }
  end

  # GET /api/v1/tickets/get_coupon?id=
  def get_coupon
    coupon = Coupon.find(params[:id])
    authorize coupon.event, :manage_tickets?
    render json: { coupon_id: coupon.id, code: coupon.code }
  end

  # GET /api/v1/tickets/coupon_price?code=&payment_method_id=&amount=
  #
  # The quote must agree with what rsvp will actually accept, or the buyer
  # sees one price and checkout rejects it — both paths run Ticketing::Quote.
  def coupon_price
    coupon = Coupon.find_by(selector_type: "code", code: params[:code])
    return render_error("coupon not found") if coupon.nil? || coupon.removed ||
      !EventPolicy.new(current_user, coupon.event).private_track_access?

    paymethod = PaymentMethod.find_by(id: params[:payment_method_id])
    if paymethod
      quote = Ticketing::Quote.call(paymethod: paymethod, coupon: coupon, base_amount: params[:amount])
      return render_error(quote.error) unless quote.ok?
      amount = quote.amount
    else
      # Legacy chainless preview: no payment context at all, discount as-is.
      amount, = coupon.get_discounted_price(params[:amount], nil)
    end
    render json: { coupon_id: coupon.id, amount: amount }
  end

  private :request_refund

  def fiat_refund_enabled?(item)
    (item.payment_provider == "stripe" && stripe_enabled?) ||
      (item.payment_provider == "wechat" && wechat_pay_enabled?)
  end

  def self_service_cancellation(item)
    deadline = item.self_service_deadline
    return unless deadline && item.event.group&.self_service_ticket_refunds?
    return unless %w[succeeded partially_refunded].include?(item.status)
    return unless item.participant && !item.participant.cancelled?
    return if item.event.cancellation_started?

    refunds = item.refunds.to_a
    remaining = item.amount.to_i - refunds.select { |refund| refund.status == "succeeded" }.sum(&:covered_amount)
    # What the buyer would actually be sent, and the service fee kept from it
    # when this group's rule puts that fee on the buyer.
    terms = Ticketing::RefundTerms.for(item, covered: [ remaining, 0 ].max, remaining: [ remaining, 0 ].max)
    status = if refunds.any? { |refund| refund.status == "pending" }
      "pending"
    elsif Time.current >= deadline
      "deadline_passed"
    elsif item.amount.to_i.zero? ||
        (remaining.positive? && fiat_refund_enabled?(item) && (item.txhash.present? || item.payment_provider == "wechat"))
      "available"
    else
      "unavailable"
    end
    { status: status, deadline: deadline, timezone: deadline.time_zone.tzinfo.name,
      amount: terms.payout, currency: item.currency || (item.payment_provider == "wechat" ? "cny" : "usd"),
      fee_amount: terms.bearer == "buyer" ? terms.fee : 0, fee_percent: item.fee_rates.percent,
      payment_provider: item.payment_provider }
  end
  private :fiat_refund_enabled?, :self_service_cancellation

  # Order ownership can outlive event access. Return only fields needed to
  # manage cancellation, without embedding any private event data.
  def my_restricted_orders
    private_events = Event.where(track_id: Track.private_tracks.select(:id))
    items = TicketItem.where(user_id: current_user.id, ticket_type: "event", event_id: private_events.select(:id),
      status: %w[succeeded partially_refunded]).includes(:participant, :refunds, event: [:group, :track])
      .order(created_at: :desc)
    render json: items.filter_map { |item|
      next if EventPolicy.new(current_user, item.event).private_track_access? && !item.private_track_payment_blocked_at?
      eligibility = self_service_cancellation(item)
      next unless eligibility

      { id: item.id, self_service_cancellation: eligibility }
    }
  end

  # GET /api/v1/tickets/list?profile_handle=&event_id=
  def list
    # `mine` is the Surf mini program's way to ask for the caller's own
    # orders: WeChat and phone sign-ups often have no username to pass as
    # profile_handle.
    mine = ActiveModel::Type::Boolean.new.cast(params[:mine])
    if mine
      user = current_user
      history = params[:scope] == "history"
      items = TicketItem.where(user_id: user.id)
      items = items.where(event_id: params[:event_id]) unless history
    elsif params[:profile_handle].present?
      user = User.find_by(name: params[:profile_handle])
      return render_error("user not found") unless user
      return render_error("not authorized", status: :forbidden) unless user.id == current_user.id || event_manager?(params[:event_id])

      items = TicketItem.where(user_id: user.id, event_id: params[:event_id])
    else
      # No user filter: the whole event's order list — managers only.
      return render_error("not authorized", status: :forbidden) unless event_manager?(params[:event_id])
      items = TicketItem.where(event_id: params[:event_id])
    end
    items = items.where(status: params[:status]) if params[:status].present?

    manager = !history && event_manager?(params[:event_id])
    paged = history || params[:page].present? || params[:limit].present?

    if (mine || params[:profile_handle].present?) && user.id == current_user.id
      # Your own orders always carry the ticket's title and the payment
      # provider: resuming a pending order needs both even after its ticket
      # was taken off sale (surf-mini#3), and nothing in them is anyone
      # else's. Refunds still come only with include_refunds.
      include_refunds = ActiveModel::Type::Boolean.new.cast(params[:include_refunds])
      view = manager ? :order_detail : (include_refunds ? :buyer_detail : :buyer_order)
      own_items = items.includes(:user, :participant, :refunds, :refund_requests, :ticket, refunds: :requested_by,
        ticketing_activities: :actor, event: :group)
      own_items = own_items.order(created_at: :desc, id: :desc)
      row = ->(item) {
        TicketItemBlueprint.render_as_hash(item, view: view, viewer: current_user).merge(
          event_id: item.event_id, event_title: item.event&.title, self_service_cancellation: self_service_cancellation(item)
        )
      }
      return render json: own_items.map(&row) unless paged

      pagy = Pagy::Offset.new(count: own_items.count(:all), page: params.fetch(:page, 1).to_i,
        limit: [ [ params.fetch(:limit, PAGY_DEFAULT_LIMIT).to_i, 1 ].max, PAGY_MAX_LIMIT ].min)
      return render json: { data: pagy.records(own_items).map(&row), meta: history ? pagy_metadata(pagy).merge(scope: "history") : pagy_metadata(pagy) }
    end

    if manager
      items = items.joins(:refund_requests).where(refund_requests: {id: params[:refund_request_id]}) if params[:refund_request_id].present?
      scope = items.includes(:user, :ticket, :event, :refund_requests, refunds: :requested_by, ticketing_activities: :actor)
                   .order(created_at: :desc, id: :desc)
      return render_collection(scope, blueprint: TicketItemBlueprint, view: :order_detail, viewer: current_user) if paged

      return render json: TicketItemBlueprint.render(scope, view: :order_detail, viewer: current_user)
    end

    render json: TicketItemBlueprint.render(items.includes(:user), view: :with_profile)
  end

  # GET /api/v1/tickets/order_summary?event_id= — organizer-only revenue
  # rollup for the orders tab. Gross is broken out per rail+currency since an
  # event can sell tickets on more than one rail; only wechat gets a fee
  # breakdown/withdrawable figure, because it's the only rail where the
  # platform (rather than the organizer's own merchant account or wallet)
  # actually holds the money — see Withdrawal.
  def order_summary
    return render_error("not authorized", status: :forbidden) unless event_manager?(params[:event_id])

    scope = TicketItem.where(event_id: params[:event_id], status: %w[succeeded partially_refunded])
    breakdown = scope.group(:payment_provider, :currency).sum(:amount)
    # A fully refunded event can still owe organizer-paid fees, even when
    # there are no remaining live orders to create the currency row.
    TicketItem.where(event_id: params[:event_id], status: "refunded", payment_provider: "wechat")
      .joins(:refunds).where(refunds: { fee_bearer: "organizer", status: %w[pending succeeded] })
      .distinct.pluck("ticket_items.currency").each { |currency| breakdown[["wechat", currency]] ||= 0 }
    summary = breakdown.map do |(provider, currency), gross_amount|
      entry = { payment_provider: provider, currency: currency, gross_amount: gross_amount }
      if provider == "wechat"
        orders = TicketItem.where(event_id: params[:event_id], currency: currency, payment_provider: provider,
          status: %w[succeeded partially_refunded refunded])
        rates = orders.distinct.pluck(:wechat_fee_bps, :platform_fee_bps)
        if rates.one?
          entry[:wechat_fee_pct] = (rates.first[0] || WechatFeeRule::ORIGINAL.wechat_bps) / 100.0
          entry[:sola_fee_pct] = (rates.first[1] || WechatFeeRule::ORIGINAL.platform_bps) / 100.0
        end
        totals = Withdrawal.order_totals(orders)
        entry[:fee_amount] = totals[:service_fee] + totals[:refund_fees]
        entry[:withdrawable_amount] = totals[:net]
      end
      entry
    end

    render json: { summary: summary }
  end

  # GET /api/v1/tickets/coupons?event_id=
  def coupons
    event = Event.find(params[:event_id])
    authorize event, :manage_tickets?
    render json: CouponBlueprint.render(event.coupons.where(removed: [false, nil]))
  end

  # GET /api/v1/tickets/coupon?id=
  def coupon
    coupon = Coupon.find(params[:id])
    authorize coupon.event, :manage_tickets?
    render json: CouponBlueprint.render(coupon)
  end

  # GET /api/v1/tickets/coupon_usage?coupon_id=
  def coupon_usage
    coupon = Coupon.find(params[:coupon_id])
    authorize coupon.event, :manage_tickets?
    render json: TicketItemBlueprint.render(TicketItem.includes(:user).where(coupon_id: coupon.id), view: :with_profile)
  end

  private

  def grant_group_pass!(group, ticket, email, user, reason: nil)
    held = TicketItem.active_group_passes(user.id, group.id).find_by(ticket_id: ticket.id)
    return { ticket_id: ticket.id.to_s, ticket_item_id: held.id.to_s, status: "already_held" } if held

    item = TicketItem.create_with(status: "succeeded", user: user, paid_at: Time.current).find_or_create_by!(
      event: ticket.event, ticket: ticket, selector_type: "email", selector_address: email,
      ticket_type: "group", group: group, auth_type: "invite", group_pass_revoked_at: nil
    )
    if item.previously_new_record?
      item.record_activity!("ticket_granted", source: "api", actor: current_user, reason: reason)
    else
      item.transition!(:succeeded, source: "api", actor: current_user, action: "ticket_granted", reason: reason,
        user: user, paid_at: Time.current)
    end
    { ticket_id: ticket.id.to_s, ticket_item_id: item.id.to_s, status: "granted" }
  end

  def set_event
    @event = Event.find(params[:event_id])
  end

  def set_ticket
    @ticket = @event ? Ticket.find_by(id: params[:ticket_id], event_id: @event.id) : nil
  end

  # The miniprogram merchant issues wechat_mini_openid. Every other app id
  # still pays with the official-account openid.
  # A mini-program sign-in records its OpenID per AppID, which is exactly what
  # a merchant bound to that AppID needs.
  def wechat_payer_openid(setting)
    mapped = current_user.wechat_miniprogram_identities.find_by(appid: setting.app_id)&.openid if setting.app_id.present?
    return mapped if mapped.present?
    if setting.app_id.present? && setting.app_id == ENV["WECHAT_MINI_APPID"]
      current_user.wechat_mini_openid
    else
      current_user.wechat_openid
    end
  end

  def event_manager?(event_id)
    event = Event.find_by(id: event_id)
    event && (event.owner_id == current_user.id || current_user.memberships.exists?(group: event.group, role: %w[manager owner]))
  end

  # `ticket_item_id` is the direct form; the chain/product_id/item_id triple is
  # sails' vocabulary, kept because deployed clients still send it. The triple
  # cannot address a card order at all — those have no `chain` — so anything
  # that has to cancel a Stripe or WeChat order uses the direct form.
  def find_ticket_item_by_order
    return TicketItem.find_by(id: params[:ticket_item_id]) if params[:ticket_item_id].present?

    TicketItem.find_by(chain: params[:chain], event_id: params[:product_id], id: params[:item_id])
  end

  def cancel_waitlist_entry(entry, action)
    return unless entry

    entry.update!(status: "cancelled")
    entry.record_activity!(action, current_user)
    Ticketing::Waitlist.new(@event).promote!
  end

  def ticket_registration_allowed?
    policy = EventPolicy.new(current_user, @event)
    unless policy.private_track_access?
      render_error("a group pass valid for this private track is required", status: :forbidden)
      return false
    end
    unless @event.ticket_registration_open?
      render_error("event closed")
      return false
    end
    unless @event.group_ticket_event? || policy.join?
      message = policy.group_pass_required? ? "a group pass valid for this event is required" : "you are not allowed to join this event"
      render_error(message, status: :forbidden)
      return false
    end
    if (error = Ticketing::Waitlist.sale_error(@ticket))
      render_error(error)
      return false
    end
    if (error = Ticketing::Waitlist.eligibility_error(@ticket, current_user))
      render_error(error, status: :forbidden)
      return false
    end
    true
  end

  def render_waitlist_error(code, message)
    render json: { error: message, code: code }, status: :unprocessable_entity
  end

  # Consumes one coupon usage for a persisted ticket_item, re-checking
  # availability under a row lock so concurrent RSVPs can't over-redeem the
  # last unit. Raises CouponUnavailable (rolling back the enclosing rsvp
  # transaction) if the coupon was exhausted between quoting and checkout.
  def consume_coupon!(ticket_item)
    return unless ticket_item.coupon_id

    coupon = ticket_item.coupon
    coupon.with_lock do
      raise CouponUnavailable unless coupon.available?
      coupon.increment!(:order_usage_count)
    end
    # A redemption otherwise leaves only a counter, which a refund decrements
    # back — so afterwards there is no way to say WHICH orders used a coupon,
    # or that a given order used one at all once it has been refunded.
    ticket_item.record_activity!("coupon_redeemed", source: "api", actor: current_user,
      coupon_id: coupon.id, code: coupon.code,
      discount_value: ticket_item.discount_value)
  end

  def save_form_submission!(participant)
    submission = FormSubmission.find_or_initialize_by(form_id: @event.form_id, user_id: current_user.id)
    # Pending only while the participant awaits review (require_approval or a
    # need_approval ticket); otherwise the answers are already final.
    submission.status = participant.status == "pending" ? "pending" : "approved"
    submission.submitted_at = Time.current
    submission.save!
    field_ids = @event.form.form_fields.where(for_admin: false).pluck(:id)
    FormBuilder.record_answers!(submission, params[:answers], field_ids)
  end

  # Verifies that a payment actually settled, per the item's rail. Returns true
  # when confirmed; on a hard failure it renders the error itself and returns
  # false, so callers just `return unless payment_proof_ok?(...)`.
  def payment_proof_ok?(ticket_item, chain:, txhash:)
    case ticket_item.chain
    when "stripe"
      return true if stripe_payment_confirmed?(ticket_item)
      render_error("stripe payment not confirmed")
      return false
    when "wechat"
      # Without this branch a WeChat order falls through to the crypto path
      # below and is asked for a txhash it will never have.
      return true if wechat_payment_confirmed?(ticket_item)
      render_error("wechat payment not confirmed")
      return false
    end

    if txhash.blank?
      render_error("txhash is required for crypto payments")
      return false
    end
    # A single on-chain transfer must not be replayed across multiple orders —
    # in any status: a refunded order's transaction is just as spent.
    if TicketItem.where(txhash: txhash).where.not(id: ticket_item.id).exists?
      render_error("this transaction was already used for another ticket")
      return false
    end
    pm = ticket_item.payment_method
    unless pm
      render_error("payment_method not found")
      return false
    end

    result = EvmPaymentVerifier.verify(
      txhash: txhash, chain: chain,
      token_address: pm.token_address_for_chain(chain),
      receiver_address: pm.receiver_address, amount: ticket_item.amount,
      product_id: ticket_item.event_id, item_id: ticket_item.id
    )
    unless result.success
      render_error("tx verification failed: #{result.error}")
      return false
    end
    true
  end

  # Confirms a Stripe PaymentIntent server-side (the item stores the intent id
  # in txhash), using the key snapshotted on the order — items with no
  # snapshot (pre-stripe_settings legacy) can never confirm this way. Any
  # Stripe/API error is treated as "not confirmed".
  def stripe_payment_confirmed?(ticket_item)
    return false if ticket_item.txhash.blank?

    setting = StripeSetting.find_by(id: ticket_item.stripe_setting_id)
    return false unless setting

    intent = Stripe::PaymentIntent.retrieve(ticket_item.txhash, { api_key: setting.secret_key })
    intent.status == "succeeded" && intent.amount.to_i >= ticket_item.amount.to_i
  rescue Stripe::StripeError
    false
  end

  # Asks WeChat directly, keyed by our own order id. A nil answer means the
  # merchant API could not be reached, which is not evidence of payment.
  def wechat_payment_confirmed?(ticket_item)
    setting = WechatPaySetting.find_by(id: ticket_item.wechat_pay_setting_id)
    return false unless setting

    order = WechatPayGateway.query_order(setting, ticket_item.id)
    return false unless order

    paid = order["trade_state"] == "SUCCESS" && order.dig("amount", "total").to_i >= ticket_item.amount.to_i
    @wechat_transaction_id = order["transaction_id"].presence if paid
    paid
  end

  # What goes into the order's txhash when verify_payment settles it. On a
  # fiat rail that column is the provider's own payment reference — the thing
  # a refund is addressed to — so it is never the client's to supply:
  #
  # - WeChat: the transaction_id from the query that just proved the payment.
  #   This used to be dropped (and params[:txhash] stored instead), so an order
  #   confirmed here before its callback landed had no reference at all, and
  #   the callback, finding it already settled, never filled one in. Such an
  #   order could not be refunded.
  # - Stripe: the PaymentIntent already stored at checkout; a txhash sent by
  #   the buyer must not overwrite it.
  # - Crypto: the transaction hash the buyer sent and the chain confirmed.
  def settled_txhash(ticket_item)
    case ticket_item.chain
    when "wechat" then @wechat_transaction_id
    when "stripe" then nil
    else params[:txhash]
    end
  end

  # rsvp puts a participant into "pending" until a manager approves them
  # (event.require_approval / ticket.need_approval), but that used
  # to only affect seat counting — the TicketItem it built was payable right
  # away, so a buyer could pay via any rail before ever being approved. This
  # is the shared gate the three payment endpoints (checkout_session,
  # wechat_prepay, verify_payment) all call before moving money.
  def approved_for_payment?(ticket_item)
    if ticket_item.event && !EventPolicy.new(current_user, ticket_item.event).private_track_access?
      render_error("a group pass valid for this private track is required", status: :forbidden)
      return false
    end

    participant = ticket_item.participant
    if participant&.status == "declined" || participant&.status == "cancelled"
      render_error("registration is no longer active")
      return false
    end
    return true unless participant&.status == "pending"

    render_error("registration is awaiting approval — payment is not available until then")
    false
  end

  def build_paid_ticket_item(participant)
    paymethod = PaymentMethod.find_by(id: params[:payment_method_id], item_type: "Ticket", item_id: @ticket.id)
    unless paymethod
      render_error("payment_method not found")
      return nil
    end

    quote = Ticketing::Quote.call(
      paymethod: paymethod, requested_chain: params[:chain].presence,
      require_chain: true, coupon_code: params[:coupon].presence,
      event: @event, ticket: @ticket
    )
    unless quote.ok?
      render_error(quote.error)
      return nil
    end

    status = quote.amount.zero? ? "succeeded" : "pending"
    # The fiat rail this order is priced on, or nil for crypto. It decides the
    # provider, the currency and which collecting account gets snapshotted, so
    # all three stay consistent by construction instead of by three separate
    # `== "stripe"` tests that a new rail could each be added to separately.
    rail = Ticketing::Quote.fiat_rail(paymethod, quote.chain)
    setting_id, settings = case rail
    when "stripe" then [paymethod.stripe_setting_id, StripeSetting]
    when "wechat" then [paymethod.wechat_pay_setting_id, WechatPaySetting]
    end
    credential_version = settings.lock("FOR SHARE").where(id: setting_id).pick(:credential_version) if setting_id
    if setting_id && !credential_version
      render_error("payment configuration is no longer available")
      return nil
    end

    TicketItem.new(
      status: status, ticket_type: @ticket.ticket_type, user: current_user, ticket: @ticket, event: @event,
      chain: quote.chain, protocol: paymethod.protocol, participant: participant, amount: quote.amount,
      original_price: paymethod.price, payment_method_id: paymethod.id,
      discount_value: quote.discount_value, discount_data: quote.discount_data,
      # Record the coupon on the item; usage is consumed only once the item
      # actually persists (see consume_coupon!), never on an aborted request.
      coupon_id: quote.discount_value ? quote.coupon&.id : nil,
      payment_provider: rail || "evm",
      # Snapshot the currency as charged. Re-deriving it later from the rail
      # would rewrite the history of any order taken before a rail's default
      # changed — and refunds must be issued in the currency that was paid.
      currency: rail ? paymethod.currency : nil,
      # Snapshot the collecting account: refunds/verification use the account
      # that took the money, never "current event owner" (§2.1). One of these
      # per rail — neither is set for a crypto order.
      credential_version: credential_version,
      stripe_setting_id: rail == "stripe" ? paymethod.stripe_setting_id : nil,
      wechat_pay_setting_id: rail == "wechat" ? paymethod.wechat_pay_setting_id : nil,
      paid_at: status == "succeeded" ? Time.current : nil,
      reserved_until: status == "pending" ? RESERVATION_TTL.from_now : nil
    )
  end

  # Money always lands in the event owner's account (decision #5): whoever is
  # editing — owner, co-host, group manager — a stripe payment method may only
  # reference one of the EVENT OWNER's keys. Without this, any editor could
  # silently point ticket revenue at their own Stripe account.
  def stripe_setting_rejected?(event)
    ids = Array(ticket_params[:payment_methods_attributes]).filter_map { |pm| pm[:stripe_setting_id].presence }
    return false if ids.empty?

    owned = EventPolicy.new(current_user, event).selectable_stripe_settings.where(id: ids.uniq).pluck(:id)
    if (ids.uniq - owned).any?
      render_error("stripe key must belong to the event owner")
      return true
    end
    false
  end

  # WeChat's single-merchant model pools every organizer's revenue into the
  # platform's own account (Withdrawal), and that pool is now shared at the
  # GROUP level across all its managers — so a WeChat-paid ticket may only be
  # set up by someone who is themselves accountable for that pool, and by an
  # event whose owner is too. A plain member who can merely publish events
  # (can_publish_event) could otherwise create a paid WeChat event nobody
  # but the group's managers can ever withdraw for — or worse, one whose
  # revenue nobody who touched it is authorized to see settled.
  def wechat_organizer_rejected?(event)
    # `chains` too: PaymentMethod#fiat_chain reads either, so a method sent as
    # chains: ["wechat"] is a WeChat method that the chain-only test let past.
    wechat = Array(ticket_params[:payment_methods_attributes]).any? do |pm|
      pm[:chain] == "wechat" || Array(pm[:chains]).include?("wechat")
    end
    return false unless wechat

    group_role = ->(user_id) { event.group.memberships.exists?(user_id: user_id, role: %w[manager owner]) }

    unless group_role.call(current_user.id)
      render_error("only a group manager or owner may set up a WeChat-paid ticket")
      return true
    end
    unless event.owner_id.present? && group_role.call(event.owner_id)
      render_error("the event owner must be a group manager or owner for a WeChat-paid ticket")
      return true
    end
    false
  end

  def new_payment_method_rejected?(event, ticket = nil)
    message = Ticketing::NewPaymentMethodRules.error(
      event: event, user: current_user, ticket: ticket,
      attributes: ticket_params[:payment_methods_attributes]
    )
    return false unless message

    render_error(message)
    true
  end

  def ticket_params
    params.require(:ticket).permit(:title, :content, :check_badge_class_id, :quantity, :end_time,
      :need_approval, :status, :ticket_type, :group_id, :start_date, :end_date, :membership_duration_days,
      days_allowed: [], tracks_allowed: [], check_group_ids: [],
      payment_methods_attributes: [:id, :chain, :kind, :token_name, :token_address, :receiver_address, :price, :protocol, :currency, :stripe_setting_id, :_destroy, chains: []])
  end

  def coupon_params
    params.require(:coupons).map do |c|
      c.permit(:id, :selector_type, :label, :code, :receiver_address, :discount_type, :discount,
        :expires_at, :max_allowed_usages, :order_usage_count, :_destroy,
        applicable_ticket_ids: [], ticket_item_ids: [])
    end
  end
end
