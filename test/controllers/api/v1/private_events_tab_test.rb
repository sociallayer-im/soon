require "test_helper"

# The group home's Private tab (managers only): GET /events with
# group_id + visibility=unlisted lists the group's unlisted events, upcoming
# first. Everyone else asking still gets unlisted events left out.
class Api::V1::PrivateEventsTabTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_user
    @manager = create_user
    @member = create_user
    @group = create_group(owner: @owner)
    create_membership(user: @manager, group: @group, role: "manager")
    create_membership(user: @member, group: @group, role: "member")
    @public = create_event(group: @group, owner: @owner)
    @later = create_event(group: @group, owner: @owner, visibility: "unlisted", start_time: 3.days.from_now, end_time: 3.days.from_now + 1.hour)
    @soon = create_event(group: @group, owner: @owner, visibility: "unlisted", start_time: 1.day.from_now, end_time: 1.day.from_now + 1.hour)
    @past = create_event(group: @group, owner: @owner, visibility: "unlisted", start_time: 3.days.ago, end_time: 3.days.ago + 1.hour)
  end

  def ids(user)
    get "/api/v1/events", params: {group_id: @group.id, visibility: "unlisted"}, headers: user ? auth_headers(user) : {}
    assert_response :success
    json_response.fetch("data").pluck("id")
  end

  test "managers and owners get only unlisted events, upcoming first then past" do
    assert_equal [@soon.id, @later.id, @past.id], ids(@manager)
    assert_equal [@soon.id, @later.id, @past.id], ids(@owner)
  end

  test "members and visitors asking for unlisted still get the ordinary listing" do
    [@member, nil].each do |user|
      listed = ids(user)
      assert_includes listed, @public.id
      assert_empty listed & [@later.id, @soon.id, @past.id]
    end
  end
end
