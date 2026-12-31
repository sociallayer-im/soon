require "test_helper"

class Api::V1::EventDuplicateSubmissionTest < ActionDispatch::IntegrationTest
  include ContentSafetyTestGateway

  setup do
    @owner = create_user
    @group = create_group(owner: @owner, can_publish_event: "everyone")
    start = 1.day.from_now.change(hour: 18)
    @attrs = { title: "跨年小宴", group_id: @group.id, start_time: start.iso8601,
               end_time: (start + 2.hours).iso8601, status: "published" }
  end

  def submit(key, attrs = @attrs)
    post "/api/v1/events", params: { event: attrs, idempotency_key: key }, headers: auth_headers(@owner), as: :json
  end

  test "same key replays, fresh key conflicts after reopening, different slot is allowed" do
    submit("create_event_01")
    assert_response :created
    id = json_response.fetch("id")
    travel 151.seconds
    assert_no_difference("Event.count") do
      submit("create_event_01")
      assert_response :created
      assert_equal id, json_response["id"]
      submit("create_event_02")
      assert_response :conflict
      assert_equal id, json_response["existing_event_id"]
    end
    submit("create_event_03", @attrs.merge(end_time: 3.days.from_now.iso8601))
    assert_response :created
  end

  test "pending events also block publication of a second draft but not ordinary edits" do
    @group.update!(require_event_approval: true)
    @owner = create_user
    submit("create_event_04", @attrs.merge(status: "draft"))
    draft = json_response.fetch("id")
    submit("create_event_05")
    existing = json_response.fetch("id")
    assert_equal "pending", Event.find(existing).status
    patch "/api/v1/events/#{draft}", params: {event: {status: "published"}}, headers: auth_headers(@owner)
    assert_response :conflict
    assert_equal "draft", Event.find(draft).status
    patch "/api/v1/events/#{existing}", params: {event: {title: "新标题"}}, headers: auth_headers(@owner)
    assert_response :success
  end
end
