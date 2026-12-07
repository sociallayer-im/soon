class PrivateTrackPaymentClosureJob < ApplicationJob
  queue_as :stripe

  def perform(group_id:, user_ids:)
    events = Event.where(group_id: group_id, track_id: Track.private_tracks.select(:id))
    TicketItem.where(event_id: events.select(:id), user_id: user_ids, status: "pending",
      payment_provider: %w[stripe wechat]).find_each do |item|
      self.class.close_if_ineligible(item)
    rescue StandardError => error
      Rails.error.report(error, handled: true, context: {ticket_item_id: item.id})
    end
  end

  def self.close_if_ineligible(item)
    item.with_lock do
      return false unless item.status == "pending" && item.private_track_payment_denied?

      outcome = Ticketing::PaymentClosure.check(item)
      item.record_activity!("private_track_payment_closure", source: "sweeper", outcome: outcome.to_s)
      if outcome == :closed
        item.update!(private_track_payment_blocked_at: Time.current)
        item.cancel(source: "sweeper", provider_closed: true)
      elsif outcome == :unresolved
        item.update!(reserved_until: 5.minutes.from_now)
      end
      true
    end
  end
end
