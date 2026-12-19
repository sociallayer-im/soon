require "test_helper"

# surf-mini#6: in the same date range "all cities" (browse_all) dropped the
# events whose registration had closed, which the city list still showed.
class Api::V1::BrowseAllClosedEventsTest < ActionDispatch::IntegrationTest
  test "all cities and one city list the same public events, closed ones included" do
    owner = create_user
    group = create_group(owner: owner, city: "深圳")
    group.update_columns(active: true, review_status: "approved")
    listed = [create_event(group: group, owner: owner), create_event(group: group, owner: owner, status: "closed")]
    create_event(group: group, owner: owner, status: "draft")
    create_event(group: group, owner: owner, status: "cancelled")
    create_event(group: group, owner: owner, visibility: "unlisted")

    range = {start_date: Date.current.to_s, end_date: 7.days.from_now.to_date.to_s, timezone: "Asia/Shanghai", limit: 400}
    get "/api/v1/events", params: range.merge(city: "深圳")
    assert_response :success
    city_ids = json_response.fetch("data").pluck("id").sort
    get "/api/v1/events", params: range.merge(browse_all: true)
    assert_response :success
    all_ids = json_response.fetch("data").pluck("id").sort

    assert_equal listed.map(&:id).sort, city_ids
    assert_equal city_ids, all_ids
  end
end
