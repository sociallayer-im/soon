# Availability notifications do not reserve inventory. Checkout is serialized
# by the event lock and uses the same capacity checks for every buyer.
class Ticketing::Waitlist
  REVIEW_TTL = 24.hours
  LIVE_ORDERS = %w[pending succeeded partially_refunded disputed].freeze

  def initialize(event)
    @event = event
    @entries = event.ticket_waitlist_entries
  end

  def self.sale_error(ticket)
    return "ticket is not on sale" unless ticket.status == "normal"
    return "ticket sale has ended" if ticket.end_time && ticket.end_time <= Time.current

    nil
  end

  def self.eligibility_error(ticket, user)
    if ticket.check_badge_class_id.present? &&
        !Badge.where(badge_class_id: ticket.check_badge_class_id, owner_id: user.id).where.not(status: "burned").exists?
      return "this ticket requires a badge you do not hold"
    end
    if ticket.check_group_ids.present? && !user.memberships.active.exists?(group_id: ticket.check_group_ids)
      return "this ticket is limited to members of specific groups"
    end

    nil
  end

  def supported?(ticket)
    !@event.group_ticket_event? && ticket.ticket_type == "event" &&
      ticket.payment_methods.any? { |method| method.price.to_i.positive? }
  end

  def existing_registration?(user)
    @event.participants.where(user: user, status: %w[attending pending]).exists? ||
      @event.ticket_items.where(user: user, status: LIVE_ORDERS).exists?
  end

  def promote!
    now = Time.current
    if @event.cancellation_started? || (@event.end_time && @event.end_time <= now)
      @entries.active.update_all(status: "cancelled", updated_at: now)
      return
    end
    unless @event.ticket_registration_open?
      @entries.offered.update_all(status: "waiting", updated_at: now)
      return
    end

    event_full = @event.participant_capacity_error.present?
    @entries.active.includes(:user, ticket: :payment_methods).each do |entry|
      ticket = entry.ticket
      if self.class.sale_error(ticket) || !supported?(ticket)
        entry.update!(status: "cancelled")
      elsif event_full || ticket.quantity == 0
        entry.update!(status: "waiting") if entry.status == "offered"
      elsif eligible?(entry)
        entry.update!(status: "offered", notification_sent_at: nil) if entry.status == "waiting"
        enqueue_notification_after_commit(entry) if entry.user.email.present? && !entry.notification_sent_at?
      end
    end
  end

  # Record a sellout as part of checkout so even a quick cancellation and
  # restock between two sweeps can notify everyone still waiting again.
  def reset_after_checkout!(ticket)
    offers = @entries.offered
    unless @event.participant_capacity_error
      return unless ticket.quantity == 0

      offers = offers.where(ticket: ticket)
    end
    offers.update_all(status: "waiting", updated_at: Time.current)
  end

  private

  def enqueue_notification_after_commit(entry)
    offer_at = entry.updated_at.iso8601(6)
    ActiveRecord.after_all_transactions_commit do
      job = TicketWaitlistNotificationJob.perform_later(entry.id, offer_at)
      unless job
        Rails.error.report(ActiveJob::EnqueueError.new("could not enqueue ticket waitlist notification"),
          handled: true, context: { waitlist_entry_id: entry.id })
      end
    rescue StandardError => error
      Rails.error.report(error, handled: true, context: { waitlist_entry_id: entry.id })
    end
  end

  def eligible?(entry)
    policy = EventPolicy.new(entry.user, @event)
    policy.show? && policy.join? &&
      self.class.eligibility_error(entry.ticket, entry.user).nil? &&
      !existing_registration?(entry.user)
  end
end
