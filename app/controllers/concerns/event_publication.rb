module EventPublication
  extend ActiveSupport::Concern

  InvalidBooking = Class.new(StandardError)

  private

  # Holds an event for review (status "pending") when someone who does not
  # manage the group publishes it and either the group or the chosen venue
  # asks for approval. "Publishes" is a new non-draft event or a draft being
  # published; for the venue rule it is also a published event being moved
  # into such a venue — the venue's approval is about using the venue.
  def apply_publication_review(event, requested_status = event.status)
    return unless event.group
    return if GroupPolicy.new(current_user, event.group).manage?

    # Edits to a pending submission must leave the approval decision to a manager.
    # Anything not currently published (draft, archived, closed, cancelled)
    # goes back through review before it is public again.
    previous_status = event.status_in_database
    if event.persisted? && previous_status == "pending"
      event.status = previous_status
      return
    end
    return if requested_status == "draft" || event.status == "draft"

    # On this line anything not currently published (draft, archived, closed)
    # going public is a submission, not only a draft being published.
    publishing = event.new_record? || previous_status != "published"
    moving_in = previous_status == "published" && event.will_save_change_to_venue_id?
    venue_asks = (publishing || moving_in) && event.venue_id.present? &&
      Venue.where(id: event.venue_id, require_approval: true).exists?

    event.status = "pending" if (publishing && event.group.require_event_approval) || venue_asks
  end

  # Call inside the booking transaction. The venue lock lasts through the write.
  # Validates that referenced venue/track belong to the event's group and, for a
  # venue, that the requested time is actually bookable. Returns an error string
  # or nil. Shared by create and update.
  def reference_error(event, venue: Venue.lock.find_by(id: event.venue_id), exclude_event_ids: event.id)
    changing_track = event.will_save_change_to_track_id?
    if event.track_id
      track = (changing_track ? Track.lock : Track.all).find_by(id: event.track_id)
      return "track not found" unless track
      return "track does not belong to this group" unless track.group_id == event.group_id
      event.track = track
    end

    if changing_track
      policy = EventPolicy.new(current_user, event)
      raise Pundit::NotAuthorizedError unless policy.private_track_access?
      if event.persisted? && !track&.requires_private_pass? &&
          Track.private_tracks.exists?(id: event.track_id_in_database) &&
          !GroupPolicy.new(current_user, event.group).manage?
        raise Pundit::NotAuthorizedError
      end
    end

    if event.venue_id
      return "venue not found" unless venue
      # An archived venue can't take a NEW booking, but an event already sitting
      # in one must stay editable — otherwise archiving a venue would freeze
      # every event booked there. venue_id_changed? is true on create and on a
      # real venue change, false when the caller is editing something else.
      return "venue not found" if venue.archived? && event.venue_id_changed?
      # Same for a venue that is on the floor plan but not for booking.
      return "venue cannot be booked" if !venue.bookable? && event.venue_id_changed?
      group = Group.find_by(id: event.group_id)
      return "venue does not belong to this group" unless group && group.venue_group_ids.include?(venue.group_id)
      if event.max_participant && venue.capacity && event.max_participant > venue.capacity
        return "event capacity exceeds the venue capacity"
      end
      ok, message = venue.check_availability(event.start_time, event.end_time, event.timezone,
        exclude_event_ids)
      return message unless ok
    end

    nil
  end
end
