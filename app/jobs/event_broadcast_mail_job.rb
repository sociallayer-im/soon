# An organizer's message to an event's registrants (EventsController#send_email).
# Same shape as GroupBroadcastMailJob: the fan-out happens here, off the
# request, and each recipient gets its own delivery so one bad address retries
# or fails on its own.
class EventBroadcastMailJob < ApplicationJob
  queue_as :mailers

  def perform(event_id:, subject:, content:, audiences:)
    event = Event.find(event_id)

    EventBroadcast.recipients(event, audiences).each do |email, user_id|
      EventMailer.attendee_broadcast(event_id: event.id, subject: subject, content: content,
        recipient: email, recipient_user_id: user_id).deliver_later
    end
  end
end
