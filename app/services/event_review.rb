# The review an event waits in before it is published (status "pending").
#
# Two settings hold an event for review, and only for someone who does not
# manage the group: the group's "require approval for events", and the chosen
# venue's "require approval" (EventPublication). On this line the people
# involved are told by ReviewNotifications / SiteNotifications — the applicant
# gets a receipt, the group's owners and managers a "waiting for review"
# message, and an approval its own message — so this adds only what those do
# not cover: why an event is held, and a rejection with its reason.
class EventReview
  # Why this event is (or would be) held: "group", "venue", or both.
  def self.reasons(event)
    reasons = []
    reasons << "group" if event.group&.require_event_approval
    reasons << "venue" if event.venue&.require_approval
    reasons
  end

  # A rejected event is cancelled outright, not sent back. The applicant's
  # receipt is closed as rejected first — with the reason — so the status
  # change that follows does not record it as withdrawn.
  def self.reject!(event, reviewer:, reason: nil)
    reason = reason.to_s.strip.presence
    ReviewNotifications.finish(event, "rejected", actor: reviewer, reason:)
    event.cancel_by!(reviewer)
    SiteNotifications.emit(receiver: event.owner, item: event, actor: reviewer, action: "event_rejected",
      title: "活动未通过发布审核", body: "「#{event.title}」未通过审核，活动已取消。#{reason ? "原因：#{reason}" : ''}",
      key: "event-rejected:#{event.id}",
      payload: { review_receipt_id: ReviewNotifications.receipt_id(event, event.owner), reason: }.compact)
    event
  end
end
