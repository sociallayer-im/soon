# The review an event waits in before it is published (status "pending").
#
# Two settings hold an event for review, and only for someone who does not
# manage the group: the group's "require approval for events", and the chosen
# venue's "require approval". Either way the reviewers are the same people —
# the group's owners and managers. EventPublication decides *whether* an event
# is held; this is who hears about it and what a decision does.
class EventReview
  # Why this event is (or would be) held: "group", "venue", or both.
  def self.reasons(event)
    reasons = []
    reasons << "group" if event.group&.require_event_approval
    reasons << "venue" if event.venue&.require_approval
    reasons
  end

  # The event just became pending. Every reviewer gets a notice in their
  # inbox — that part is not optional, it is the only way a queue gets seen —
  # and, unless they turned it off, the "review needed" email.
  def self.requested!(event, actor:, mail: true)
    return unless event.status == "pending" && event.group

    reviewers(event.group).each do |user|
      next if user.id == actor.id
      Activity.create!(item: event, initiator: actor, receiver: user, action: "event/review_requested",
                       payload: payload(event))
    end
    EventSubmittedMailJob.perform_later(event_id: event.id) if mail
  end

  def self.approve!(event, reviewer:)
    event.update!(status: "published")
    decided(event, reviewer:, action: "event/approved", approved: true)
    event
  end

  # A rejected event is cancelled outright, not sent back: the reason, if the
  # reviewer gave one, is all the submitter gets to act on.
  def self.reject!(event, reviewer:, reason: nil)
    reason = reason.to_s.strip.presence
    event.cancel_by!(reviewer)
    decided(event, reviewer:, action: "event/rejected", approved: false, reason:)
    event
  end

  def self.reviewers(group)
    User.where(active: true, id: group.memberships.where(active: true, role: %w[owner manager]).select(:user_id))
  end

  def self.payload(event)
    { "event_id" => event.id, "title" => event.title, "group_name" => event.group.name,
      "group_display_name" => event.group.display_name, "reasons" => reasons(event) }
  end

  def self.decided(event, reviewer:, action:, approved:, reason: nil)
    owner = event.owner
    return if owner.nil? || owner.id == reviewer.id

    Activity.create!(item: event, initiator: reviewer, receiver: owner, action:,
                     payload: payload(event).merge("reason" => reason).compact)
    return if owner.email.blank?

    EventMailer.reviewed(event_id: event.id, approved:, reason:, recipient: owner.email).deliver_later
  end
  private_class_method :payload, :decided
end
