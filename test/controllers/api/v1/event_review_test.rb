require "test_helper"

# Events held for review: what holds them (the group's rule, the venue's
# rule), who is told, and what approving or rejecting does.
class Api::V1::EventReviewTest < ActionDispatch::IntegrationTest
  include ContentSafetyTestGateway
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
    assert_equal 2, Activity.where(item: event, action: "surf/review_requested").count,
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

  test "the group rule and the venue rule are both reported" do
    @group.update!(require_event_approval: true)
    submit(@member, venue_id: @guarded_venue.id)
    assert_equal %w[group venue], json_response["review_reasons"]
  end

  test "rejecting cancels the event and tells the submitter why" do
    event = submit(@member, venue_id: @guarded_venue.id)

    post "/api/v1/events/#{event.id}/reject", params: { reason: "场地当天已被占用" }, headers: auth_headers(@owner)
    assert_response :success
    assert_equal "cancelled", event.reload.status

    notice = Activity.find_by(item: event, action: "surf/event_rejected", receiver: @member)
    assert_includes notice.payload["body"], "场地当天已被占用"
    receipt = ReviewNotifications.receipts(event).find_by(receiver: @member)
    assert_equal "rejected", receipt.payload.dig("review", "status")
    assert_equal "场地当天已被占用", receipt.payload.dig("review", "reason")
  end

  test "a speaker's edit that carries a role list leaves the roles alone" do
    event = create_event(group: @group, owner: @owner)
    speaker = create_user
    create_event_role(event: event, item: speaker, role: "speaker")

    patch "/api/v1/events/#{event.id}", params: { event: { title: "Retitled" },
      event_roles: [{ item_id: speaker.id, item_type: "User", role: "co_host" }] }, headers: auth_headers(speaker)
    assert_response :success
    assert_equal "Retitled", event.reload.title
    assert_equal ["speaker"], event.event_roles.pluck(:role)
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
