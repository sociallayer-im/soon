class TicketWaitlistNotificationJob < ApplicationJob
  def perform(entry_id, offer_at)
    entry = TicketWaitlistEntry.find(entry_id)
    entry.with_lock do
      return unless entry.status == "offered" && !entry.notification_sent_at? &&
        entry.updated_at.iso8601(6) == offer_at

      delivery = EventMailer.ticket_waitlist_offer(entry_id: entry.id, notified_at: offer_at)
      # A skipped delivery may become eligible again. Leave it retryable.
      if delivery.message.to.present?
        delivery.deliver_now
        entry.update_column(:notification_sent_at, Time.current)
      end
    end
  end
end
