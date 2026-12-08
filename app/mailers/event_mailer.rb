class EventMailer < ApplicationMailer
  def ticket_waitlist_offer(entry_id:, notified_at:)
    entry = TicketWaitlistEntry.find_by(id: entry_id)
    return unless entry&.status == "offered" && entry.updated_at.iso8601(6) == notified_at

    @event = entry.event
    recipient = entry.user.email
    policy = EventPolicy.new(entry.user, @event)
    return if recipient.blank? || !@event.ticket_registration_open? || !policy.show? || !policy.join?
    return if @event.participant_capacity_error || entry.ticket.quantity == 0
    return if Ticketing::Waitlist.sale_error(entry.ticket) ||
      Ticketing::Waitlist.eligibility_error(entry.ticket, entry.user)

    @ticket = entry.ticket
    @checkout_url = "#{WEB_URL}/event/detail/#{@event.id}?tab=tickets"
    mail(to: recipient, subject: "A ticket is available — #{@event.title}")
  end

  # A pending applicant was approved — they're now attending. Includes the .ics
  # so they can add the event to their calendar.
  def participant_approved(participant_id:)
    return unless (recipient = participant_recipient(participant_id))

    # Approved but not yet paid: Surf's approve-before-pay lifecycle parks the
    # row in awaiting_payment; Sola's form-without-approval flow leaves it
    # attending with a pending order. Either way there is nothing to attend yet.
    @payment_pending = @participant.status == "awaiting_payment" || @participant.payment_status == "pending"
    attach_invite(recipient, method: "REQUEST") unless @payment_pending
    subject = @payment_pending ? "Application approved — #{@event.title}" : "You're in! — #{@event.title}"
    mail(to: recipient, subject: subject)
  end

  # A ticket purchase (paid or free, via TicketsController#rsvp) just succeeded —
  # confirms to the buyer, distinct from participant_approved's "your
  # application was approved" copy, which doesn't fit a direct ticket purchase.
  def ticket_purchased(participant_id:)
    return unless (recipient = participant_recipient(participant_id))

    attach_invite(recipient, method: "REQUEST") unless @participant&.status == "awaiting_payment"
    mail(to: recipient, subject: "You're confirmed — #{@event.title}")
  end

  # A pending applicant was declined.
  def participant_rejected(participant_id:)
    return unless (recipient = participant_recipient(participant_id))

    mail(to: recipient, subject: "Update on your application — #{@event.title}")
  end

  # A member (not an owner/manager) created an event in a group — tells that
  # group's admins it happened. Fanned out by EventSubmittedMailJob to the
  # owner/manager rows that still have admin_notification set.
  #
  # No .ics: the recipient isn't attending, they're being asked to look at it.
  def submitted(event_id:, recipient:)
    @event = Event.find(event_id)
    @group = @event.group
    return if recipient.blank?

    action = @event.status == "pending" ? "Review needed" : "New event"
    mail(to: recipient, subject: "#{action} — #{@event.title}")
  end

  # Tells whoever submitted an event what the group's reviewer decided.
  def reviewed(event_id:, approved:, recipient:, reason: nil)
    @event = Event.find(event_id)
    @group = @event.group
    @approved = approved
    @reason = reason
    return if recipient.blank?

    subject = approved ? "Approved — #{@event.title}" : "Not approved — #{@event.title}"
    mail(to: recipient, subject:)
  end

  # An event was cancelled — the .ics carries STATUS:CANCELLED so calendars drop it.
  def cancelled(event_id:, recipient:, recipient_user_id: nil)
    @event = Event.find(event_id)
    return if recipient.blank?

    unless recipient_can_view_track?(recipient, recipient_user_id)
      attach_invite(recipient, method: "CANCEL", redact_details: true)
      return mail(to: recipient, subject: "Private event cancelled", template_name: "private_track_cancelled")
    end

    attach_invite(recipient, method: "CANCEL")
    mail(to: recipient, subject: "Cancelled — #{@event.title}")
  end

  # An event's details changed — re-send the invite with a bumped SEQUENCE so the
  # recipient's calendar updates the entry in place (same UID).
  def updated(event_id:, recipient:, recipient_user_id: nil)
    @event = Event.find(event_id)
    return if recipient.blank? || !recipient_can_view_track?(recipient, recipient_user_id)

    attach_invite(recipient, method: "REQUEST") unless @participant&.status == "awaiting_payment"
    mail(to: recipient, subject: "Updated — #{@event.title}")
  end

  # The organizer writing to the event's registrants (EventBroadcastMailJob,
  # or a test send to the organizer). Plain text: the template escapes it.
  def attendee_broadcast(event_id:, subject:, content:, recipient:, recipient_user_id: nil)
    @event = Event.find(event_id)
    @group = @event.group
    @content = content
    return if recipient.blank?
    # Someone who has since lost access to a private track gets nothing,
    # rather than a message about an event they can't open.
    return if recipient_user_id && !recipient_can_view_track?(recipient, recipient_user_id)

    mail(to: recipient, subject: subject)
  end

  def self_service_cancellation(ticket_item_id:, participant_id:, cancelled_at:, refund_id: nil)
    order = TicketItem.find(ticket_item_id)
    @event = order.event
    recipient = @event.owner.email
    return if recipient.blank?

    @participant = Participant.find(participant_id)
    @cancelled_at = Time.iso8601(cancelled_at).in_time_zone(@event.event_timezone)
    @refund = order.refunds.find(refund_id) if refund_id
    @payment_provider = order.payment_provider == "wechat" ? "WeChat Pay" : "Stripe"
    mail(to: recipient, subject: "Registration cancelled — #{@event.title}")
  end

  private

  # Loads @participant and @event; returns the participant's address, or nil
  # when they have none or may no longer see the event's private track.
  def participant_recipient(participant_id)
    @participant = Participant.find(participant_id)
    @event = @participant.event
    recipient = @participant.user&.email
    recipient if recipient.present? && EventPolicy.new(@participant.user, @event).private_track_access?
  end

  def recipient_can_view_track?(email, user_id)
    return true unless @event.track&.requires_private_pass?

    user = User.where("LOWER(email) = ?", email.downcase).find_by(id: user_id) if user_id
    EventPolicy.new(user, @event).private_track_access?
  end

  # iTIP requires text/calendar with the METHOD as a MIME parameter for a client
  # to treat the part as an invite/update/cancel (not just a file to open).
  def attach_invite(recipient, method:, redact_details: false)
    attachments["invite.ics"] = {
      mime_type: %(text/calendar; method=#{method}; charset=UTF-8),
      content: EventCalendar.for_event(@event, method: method, attendee: recipient, redact_details: redact_details)
    }
  end
end
