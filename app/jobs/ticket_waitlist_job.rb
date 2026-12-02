class TicketWaitlistJob < ApplicationJob
  def perform
    events = TicketWaitlistEntry.active.select(:event_id)
    Event.where(id: events).find_each do |event|
      event.with_lock { Ticketing::Waitlist.new(event).promote! }
    rescue => error
      Rails.error.report(error, handled: true, context: { event_id: event.id })
    end
  end
end
