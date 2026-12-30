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

  test "calendar pages keep cross-month events and order tied times for each filter" do
    owner = create_user
    guest = create_user
    group = create_group(owner: owner, city: "上海")
    start = Time.utc(2030, 1, 31, 15, 30)
    events = 5.times.map do
      create_event(group: group, owner: owner, start_time: start, end_time: start + 2.hours)
    end
    events.each { |event| create_participant(event: event, user: guest) }
    create_event(group: group, owner: owner, start_time: start - 2.hours, end_time: start)
    range = { start_date: "2030-02-01", end_date: "2030-02-28", timezone: "Asia/Shanghai", overlap: 1, limit: 2 }
    [{ city: "上海" }, { browse_all: true }, { owner_id: owner.id }, { attendee_id: guest.id }].each do |filter|
      seen = []
      3.times do |page|
        get "/api/v1/events", params: range.merge(filter, page: page + 1), headers: auth_headers(guest)
        assert_response :success
        meta = json_response.fetch("meta")
        assert_equal 5, meta["total"]
        page == 2 ? assert_nil(meta["next_page"]) : assert_equal(page + 2, meta["next_page"])
        seen.concat(json_response.fetch("data").pluck("id"))
      end
      assert_equal events.map(&:id).sort, seen
    end
  end
end
