require "test_helper"

# Events held for review: what holds them (the group's rule, the venue's
# rule), who is told, and what approving or rejecting does.
class Api::V1::EventReviewTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  def setup
    @owner = create_user
    @manager = create_user
    @member = create_user
    @group = create_group(owner: @owner)
    create_membership(user: @manager, group: @group, role: "manager")
    create_membership(user: @member, group: @group, role: "member")
    @open_venue = create_venue(group: @group, owner: @owner)
    @guarded_venue = create_venue(group: @group, owner: @owner, require_approval: true)
  end

  def submit(user, **attrs)
    post "/api/v1/events", params: { event: {
      title: "Meetup", start_time: 2.days.from_now, end_time: 2.days.from_now + 1.hour,
      group_id: @group.id, status: "published" }.merge(attrs) }, headers: auth_headers(user)
    assert_response :created
    Event.find(json_response["id"])
  end

  test "a venue that asks for approval holds a member's event, though the group does not" do
    event = submit(@member, venue_id: @guarded_venue.id)
    assert_equal "pending", event.status
    assert_equal ["venue"], json_response["review_reasons"]

    assert_equal "published", submit(@member, venue_id: @open_venue.id).status
    assert_equal "published", submit(@member).status
  end

  test "a manager books an approval venue without review" do
    assert_equal "published", submit(@manager, venue_id: @guarded_venue.id).status
  end

  test "a draft is not held until it is published" do
    event = submit(@member, venue_id: @guarded_venue.id, status: "draft")
    assert_equal "draft", event.status

    patch "/api/v1/events/#{event.id}", params: { event: { status: "published" } }, headers: auth_headers(@member)
    assert_response :success
    assert_equal "pending", event.reload.status
    assert_equal 2, Activity.where(item: event, action: "event/review_requested").count,
      "submitting a draft tells the reviewers too"
  end

  test "moving a published event into an approval venue sends it back for review" do
    event = submit(@member, venue_id: @open_venue.id)

    patch "/api/v1/events/#{event.id}", params: { event: { title: "Renamed" } }, headers: auth_headers(@member)
    assert_equal "published", event.reload.status

    patch "/api/v1/events/#{event.id}", params: { event: { venue_id: @guarded_venue.id } }, headers: auth_headers(@member)
    assert_response :success
    assert_equal "pending", event.reload.status
  end

  test "every owner and manager gets an inbox notice, and the mail unless they turned it off" do
    @group.memberships.find_by(user: @manager).update!(admin_notification: false)

    event = nil
    perform_enqueued_jobs { event = submit(@member, venue_id: @guarded_venue.id) }

    notices = Activity.where(item: event, action: "event/review_requested")
    assert_equal [@owner.id, @manager.id].sort, notices.pluck(:receiver_id).sort
    assert_equal ["venue"], notices.first.payload["reasons"]

    mails = ActionMailer::Base.deliveries.select { |m| m.subject.include?("Review needed") }
    assert_equal [@owner.email], mails.flat_map(&:to)
    assert_includes mails.first.text_part.body.to_s, "/my-events/pending-requests?group=#{@group.name}"
  end

  test "the group rule and the venue rule are both reported" do
    @group.update!(require_event_approval: true)
    submit(@member, venue_id: @guarded_venue.id)
    assert_equal %w[group venue], json_response["review_reasons"]
  end

  test "approving publishes the event and tells the submitter" do
    event = submit(@member, venue_id: @guarded_venue.id)

    perform_enqueued_jobs do
      post "/api/v1/events/#{event.id}/approve", headers: auth_headers(@manager)
    end
    assert_response :success
    assert_equal "published", event.reload.status
    assert Activity.exists?(item: event, action: "event/approved", receiver: @member, initiator: @manager)
    assert(ActionMailer::Base.deliveries.any? { |m| m.to == [@member.email] && m.subject.start_with?("Approved") })
  end

  test "rejecting cancels the event and tells the submitter why" do
    event = submit(@member, venue_id: @guarded_venue.id)

    perform_enqueued_jobs do
      post "/api/v1/events/#{event.id}/reject", params: { reason: "The room is taken that day" },
        headers: auth_headers(@owner)
    end
    assert_response :success
    assert_equal "cancelled", event.reload.status
    notice = Activity.find_by(item: event, action: "event/rejected", receiver: @member)
    assert_equal "The room is taken that day", notice.payload["reason"]
    mail = ActionMailer::Base.deliveries.find { |m| m.to == [@member.email] && m.subject.start_with?("Not approved") }
    assert_includes mail.text_part.body.to_s, "The room is taken that day"
  end

  test "only a group admin may reject, and only a pending event" do
    event = submit(@member, venue_id: @guarded_venue.id)

    post "/api/v1/events/#{event.id}/reject", headers: auth_headers(@member)
    assert_response :forbidden
    assert_equal "pending", event.reload.status

    published = submit(@member)
    post "/api/v1/events/#{published.id}/reject", headers: auth_headers(@owner)
    assert_response :unprocessable_entity
    assert_equal "published", published.reload.status
  end

  test "the review inbox leaves out events that ended while they waited" do
    waiting = submit(@member, venue_id: @guarded_venue.id)
    expired = create_event(group: @group, owner: @member, status: "pending",
      start_time: 3.days.ago, end_time: 3.days.ago + 1.hour)

    get "/api/v1/events/pending_approval", headers: auth_headers(@owner)
    ids = json_response["data"].map { |e| e["id"] }
    assert_includes ids, waiting.id
    assert_not_includes ids, expired.id
  end
end
