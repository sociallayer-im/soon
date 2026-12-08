class Event < ApplicationRecord
  belongs_to :group, inverse_of: :events
  belongs_to :owner, class_name: "User"
  # Set by a group manager (EventsController#wechat_payee): this event's
  # WeChat revenue goes to its organizer's own pool, not the group's.
  belongs_to :wechat_payee, class_name: "User", optional: true
  belongs_to :place, optional: true
  belongs_to :track, optional: true
  belongs_to :venue, optional: true
  belongs_to :recurring, optional: true
  belongs_to :form, optional: true
  has_many :participants, dependent: :destroy
  has_many :participant_users, through: :participants, source: :user
  has_many :event_roles, dependent: :destroy
  has_many :tickets, dependent: :destroy
  has_many :ticket_items, dependent: :destroy
  has_many :ticket_waitlist_entries
  has_many :coupons, dependent: :destroy

  accepts_nested_attributes_for :coupons, allow_destroy: true

  STATUSES = %w(draft pending published archived closed cancelling cancelled).freeze
  # normal            — default; publicly listed, joining follows the group's
  #                      can_join_event setting like any other event.
  # open_registration — publicly listed like normal, but bypasses the group's
  #                      can_join_event restriction: anyone can join even when
  #                      the group requires member/manager to join events.
  # unlisted           — not in public listings; visible to anyone with a
  #                      direct link, like an unlisted YouTube video (was
  #                      "private", which really was owner/member-only —
  #                      EventPolicy#show? wasn't updated to match the rename
  #                      until 2026-08-24).
  VISIBILITIES = %w(normal open_registration unlisted).freeze

  validates :title, presence: true
  validates :start_time, presence: true
  validates :end_time, presence: true
  validates :status, inclusion: { in: STATUSES }, allow_nil: true
  validates :max_participant, numericality: { only_integer: true, greater_than_or_equal_to: 0 },
            allow_nil: true, if: :will_save_change_to_max_participant?

  # Single policy point for a future per-event waitlist setting.
  def waitlist_enabled?
    tickets.loaded? ? tickets.empty? : !tickets.exists?
  end

  def registration_closed?
    %w[closed cancelling cancelled archived].include?(status) || (end_time.present? && end_time <= Time.current)
  end

  def ticket_registration_open?
    status.in?(["published", nil]) && !registration_closed?
  end

  def participant_capacity_error(excluding_participant: nil)
    venue_capacity = venue&.capacity.to_i
    return unless max_participant || venue_capacity.positive?

    count = participant_count.to_i + ticket_review_seats(excluding_participant: excluding_participant)
    return "event is full" if max_participant && count >= max_participant
    return "exceed venue capacity" if venue_capacity.positive? && count >= venue_capacity

    nil
  end

  def ticket_review_seats(excluding_participant: nil)
    scope = ticket_items.awaiting_registration_approval
    scope = scope.where.not(participants: { id: excluding_participant.id }) if excluding_participant
    scope.distinct.count(:participant_id)
  end

  # Call while holding the event row lock. The same lock serializes seat
  # assignment, withdrawal and ticket creation for ordinary RSVPs.
  def promote_waitlist!(initiator:)
    return unless waitlist_enabled? && !registration_closed?

    queue = participants.where(status: "waitlisted").order(:waitlisted_at, :id)
    pass_required = EventPolicy.new(nil, self).group_pass_required?
    until participant_capacity_error
      participant = if pass_required
        queue.includes(:user).find { |entry| EventPolicy.new(entry.user, self).group_pass_allows_join? }
      else
        queue.first
      end
      break unless participant

      participant.event = self
      EventActivity.with_actor(source: "waitlist") { participant.transition!(:attending) }
      participant.notify_registration!(initiator: initiator)
      EventMailer.participant_approved(participant_id: participant.id).deliver_later
    end
  end

  # Whether this is the group's membership-ticket event. Derived solely from
  # groups.group_ticket_event_id — the single source of truth. `kind` means the
  # event's CATEGORY (talk, workshop, …) and never carried this.
  def group_ticket_event? = persisted? && group&.group_ticket_event_id == id

  # Minimum WeChat fiat price on a ticket that is still on sale. Null means
  # there is no such price, which is not the same thing as free.
  def listed_ticket_price
    prices = tickets.flat_map { |ticket|
      next [] unless ticket.status == "normal"

      ticket.payment_methods.select { |pm| pm.chain == "wechat" && pm.kind == "fiat" }.map(&:price)
    }.compact
    prices.min
  end

  # True when any payment method is left out of listed_ticket_price: another
  # rail, or a WeChat price hanging on a ticket that is not on sale.
  def listed_non_wechat_price?
    tickets.any? do |ticket|
      ticket.payment_methods.any? do |pm|
        !(ticket.status == "normal" && pm.chain == "wechat" && pm.kind == "fiat")
      end
    end
  end
  validates :visibility, inclusion: { in: VISIBILITIES }, allow_nil: true
  validate :end_time_after_start_time

  # An event with no explicit timezone inherits its group's. Fixed at creation:
  # a later change to the group's zone leaves existing events untouched.
  before_validation :inherit_group_timezone, on: :create

  # Statuses that never appear in ANY listing, for anybody — not even the
  # organizer or a group manager. A cancelled event is not happening, so
  # drawing it on a schedule grid or in a browse list is wrong regardless of
  # who is looking (decided 2026-07-30; this previously re-admitted cancelled
  # events for the owner/managers via the branches below, which put cancelled
  # occurrences back onto the group calendar — the schedule grid has no
  # "Cancelled" badge to disambiguate them the way CardEvent does).
  # It stays reachable by direct link: EventPolicy#show? does not gate
  # cancelled, so /event/detail/:id still renders for everyone.
  UNLISTED_STATUSES = %w[cancelled].freeze

  # Events a user is allowed to see in a listing: public & not draft/pending/
  # archived to everyone (pending = awaiting manager approval via #approve —
  # see EventsController#pending_approval — must stay unlisted until then, same
  # as a draft), plus anything they own or manage (group admin/owner). Callers
  # still scope by group membership on top of this.

  # List queries (index, discover, search) render EventBlueprint's default view,
  # which never reads these. content can be several MB of base64 images, and
  # Postgres would otherwise ship it to Rails for every row on the page.
  LIST_EXCLUDED_COLUMNS = %w[content notes image_note op_assigned_users op_labels op_priority op_status].freeze
  scope :list_columns, -> { select(*(column_names - LIST_EXCLUDED_COLUMNS).map { |c| arel_table[c] }) }
  scope :visible_to, ->(user) {
    managed = Membership.where(user_id: user&.id, role: %w[manager owner]).select(:group_id)
    # NULL-safe on purpose: `status` has a default but no NOT NULL constraint,
    # and a bare `where.not(status: [...])` evaluates to NULL for a NULL status,
    # which would silently drop every legacy row that has none.
    where("events.status IS NULL OR events.status NOT IN (:unlisted)", unlisted: UNLISTED_STATUSES).where(
      "(events.visibility IN ('normal', 'open_registration') AND events.status NOT IN ('draft', 'pending', 'archived')) " \
      "OR events.owner_id = :uid OR events.group_id IN (:managed)",
      uid: user&.id, managed: managed
    )
  }

  # Filter before pagination, using the same per-pass date rules as the detail
  # policy. Only occurrences in tracks actually granted to the viewer are loaded.
  scope :with_track_access, ->(user) {
    relation = all
    private_tracks = Track.private_tracks.select(:id)
    public_events = relation.where("events.track_id IS NULL OR events.track_id NOT IN (?)", private_tracks)
    if user.nil?
      public_events
    elsif user.platform_admin?
      relation
    else
      managed_groups = user.memberships.where(role: %w[manager owner]).pluck(:group_id)
      passes = TicketItem.active_group_passes(user.id, Group.select(:id))
                         .with_private_track_grants.group_by(&:group_id)
      track_ids = passes.values.flatten.flat_map(&:private_track_ids).uniq
      eligible = relation.where(track_id: private_tracks.where(id: track_ids))
                         .where.not(group_id: managed_groups)
                         .except(:includes, :preload, :order).preload(:track, :group).filter_map do |event|
        event.id if EventPolicy.new(user, event).private_track_access?(passes: passes.fetch(event.group_id, []), manager: false)
      end
      public_events.or(relation.where(group_id: managed_groups)).or(relation.where(id: eligible))
    end
  }

  # The event's display zone: its own `timezone`, else the group's, else UTC.
  # Always a valid IANA/Rails zone — free-text junk falls back to UTC so callers
  # can safely `in_time_zone(event_timezone)` without rescuing.
  def event_timezone
    candidate = timezone.presence || group&.timezone.presence
    candidate && ActiveSupport::TimeZone[candidate] ? candidate : "UTC"
  end

  # Wall-clock start in the event's own zone (for emails and display).
  def local_start = start_time&.in_time_zone(event_timezone)

  def cancellation_started?
    %w[cancelling cancelled].include?(status)
  end

  def cancel_by!(actor)
    with_lock do
      next false if cancelled?

      unless status == "cancelling"
        update!(status: "cancelling")
        Activity.create!(item: self, initiator: actor, action: "event/cancellation_requested")
        ActiveRecord.after_all_transactions_commit do
          TicketingSweeperJob.perform_later(event_id: id) if reload.status == "cancelling"
        end
      end
      finish_cancellation!(actor)
    end
  end

  def finish_cancellation!(actor = nil)
    with_lock do
      next false unless status == "cancelling"
      next false if ticket_items.where(status: %w[pending succeeded partially_refunded disputed]).where("amount > 0").exists?

      actor ||= Activity.where(item: self, action: "event/cancellation_requested").order(created_at: :desc).first!.initiator
      update!(status: "cancelled")
      Activity.create!(item: self, initiator: actor, action: "event/cancellation_recorded")
      ActiveRecord.after_all_transactions_commit do
        InboxNotice.event_cancelled(self, initiator: actor)
        EventAttendeeMailJob.perform_later(event_id: id, mailer_action: "cancelled")
      end
      true
    end
  end

  def cancelled? = status == "cancelled"

  # Human-readable place: physical place name, else the meeting/external link.
  def location_text
    place&.name.presence || meeting_url.presence || external_url.presence
  end

  # May this event take WeChat payments as far as its owner is concerned?
  # Yes when the owner is accountable for the pool the money lands in: a
  # group owner/manager (the group's pool), or the payee a manager routed
  # this event's revenue to (their own pool). `group_role` answers "is this
  # user an owner/manager of the event's group" for the caller.
  def wechat_owner_accountable?(group_role)
    return false if owner_id.blank?

    group_role.call(owner_id) || wechat_payee_id == owner_id
  end

  private

  def inherit_group_timezone
    self.timezone = group&.timezone if timezone.blank?
  end

  def end_time_after_start_time
    return unless start_time && end_time
    errors.add(:end_time, "must be after start time") if end_time <= start_time
  end

end
