require "test_helper"

# 2026-12-08: 706 (city 上海), muShenzhen and Herstory showed under "all
# cities" but not under their own city, because the filter read the derived
# groups.browse_city, which sola.day's API and plain SQL never maintain. The
# filter now matches on groups.city itself.
class Api::V1::DiscoveryCityFilterTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_user
    @shanghai = create_group(owner: @owner, city: "上海")
    @shenzhen = create_group(owner: @owner, city: "深圳")
    @dali = create_group(owner: @owner, city: "大理")
    [@shanghai, @shenzhen, @dali].each { |g| g.update_columns(active: true, review_status: "approved") }
    @previous_ids = ENV["SURF_GROUP_IDS"]
  end

  teardown do
    @previous_ids ? ENV["SURF_GROUP_IDS"] = @previous_ids : ENV.delete("SURF_GROUP_IDS")
  end

  def community_group_ids(city)
    get "/api/v1/discovery/community", params: {city: city, scope: "discover"}
    assert_response :success
    json_response.fetch("groups").pluck("id")
  end

  def home(city)
    get "/api/v1/discovery/home", params: {city: city}
    assert_response :success
    json_response
  end

  # What a write from sola.day's API, an import or SQL leaves behind.
  def write_city_without_callbacks(group, city)
    group.update_columns(city: city, browse_city: nil)
  end

  test "groups whose browse_city was never derived are still found by their city" do
    [@shanghai, @shenzhen, @dali].each { |g| g.update_columns(browse_city: nil) }

    assert_equal [@shanghai.id], community_group_ids("上海")
    assert_equal [@shenzhen.id], community_group_ids("深圳")
    assert_equal [@dali.id], community_group_ids("大理")
    assert_equal [@dali.id, @shanghai.id, @shenzhen.id].sort, community_group_ids("__all__").sort
    assert_equal [@shanghai.id], home("上海").fetch("groups").pluck("id")
  end

  test "spellings of a city match the same groups" do
    write_city_without_callbacks(@shanghai, " 上海市 ")
    write_city_without_callbacks(@shenzhen, "Shenzhen")
    assert_equal [@shanghai.id], community_group_ids("Shanghai")
    assert_equal [@shenzhen.id], community_group_ids("深圳市")
  end

  test "changing a group's city moves it, through the API or behind its back" do
    patch "/api/v1/groups/#{@shanghai.id}", params: {group: {city: "深圳"}}, headers: auth_headers(@owner)
    assert_response :success
    assert_equal "深圳", @shanghai.reload.browse_city
    assert_equal [], community_group_ids("上海")
    assert_equal [@shanghai.id, @shenzhen.id].sort, community_group_ids("深圳").sort

    write_city_without_callbacks(@shanghai, "大理")
    assert_equal [@shenzhen.id], community_group_ids("深圳")
    assert_equal [@dali.id, @shanghai.id].sort, community_group_ids("大理").sort
  end

  test "a city with nothing in it stays empty rather than borrowing other cities" do
    @shanghai.destroy!
    assert_equal [], community_group_ids("上海")
    body = home("上海")
    assert_equal [], body.fetch("groups")
    assert_equal [], body.fetch("events")
  end

  test "home and community share the filter: draft and unreviewed content stays out" do
    now = Time.current
    published = create_event(group: @shanghai, owner: @owner, status: "published", visibility: "normal",
      start_time: now + 1.day, end_time: now + 1.day + 1.hour)
    create_event(group: @shanghai, owner: @owner, status: "draft", visibility: "normal",
      start_time: now + 2.days, end_time: now + 2.days + 1.hour)
    pending = create_group(owner: @owner, city: "上海")
    pending.update_columns(active: false, review_status: "pending")
    create_event(group: pending, owner: @owner, status: "published", visibility: "normal",
      start_time: now + 1.day, end_time: now + 1.day + 1.hour)

    body = home("上海")
    assert_equal [published.id], body.fetch("events").pluck("id")
    assert_equal [@shanghai.id], body.fetch("groups").pluck("id")
    assert_equal [@shanghai.id], community_group_ids("上海")
  end

  test "on Surf, a group outside the allowlist stays invisible in its city and in all cities" do
    outsider = create_group(owner: @owner, city: "上海")
    outsider.update_columns(active: true, review_status: "approved", browse_city: nil)
    ENV["SURF_GROUP_IDS"] = [@shanghai.id, @shenzhen.id, @dali.id].join(",")
    host! "surf.soda.fan"

    assert_equal [@shanghai.id], community_group_ids("上海")
    assert_not_includes community_group_ids("__all__"), outsider.id
    assert_equal [@dali.id, @shanghai.id, @shenzhen.id].sort, community_group_ids("__all__").sort
  end

  test "campaigns filtered by city follow the group's city too" do
    write_city_without_callbacks(@shanghai, "上海")
    reviewer = create_user(admin: true)
    campaign = Campaign.create!(group: @shanghai, owner: @owner, title: "专题", introduction: "说明",
      status: "published", review_status: "approved", reviewed_by_id: reviewer.id)
    event = create_event(group: @shanghai, owner: @owner, status: "published", visibility: "normal")
    CampaignEvent.create!(campaign: campaign, event: event)

    get "/api/v1/campaigns", params: {city: "上海"}
    assert_response :success
    assert_equal [campaign.id], json_response.fetch("data").pluck("id")
    get "/api/v1/campaigns", params: {city: "深圳"}
    assert_equal [], json_response.fetch("data").pluck("id")
  end

  test "backfill previews, applies, and is a no-op the second time" do
    write_city_without_callbacks(@shanghai, "上海市")
    @dali.update_columns(browse_city: "stale")

    preview = DiscoveryCity.backfill_browse_city!
    assert_equal [[@shanghai.id, nil, "上海"], [@dali.id, "stale", "大理"]].sort,
                 preview.map { |id, _, _, from, to| [id, from, to] }.sort
    assert_nil @shanghai.reload.browse_city, "a preview writes nothing"

    before = @shanghai.updated_at
    assert_equal 2, DiscoveryCity.backfill_browse_city!(apply: true).size
    assert_equal "上海", @shanghai.reload.browse_city
    assert_equal "大理", @dali.reload.browse_city
    assert_equal before, @shanghai.updated_at
    assert_empty DiscoveryCity.backfill_browse_city!(apply: true)
  end

  test "the event list's city filter agrees with the discovery screens" do
    now = Time.current
    mk = ->(group, **attrs) { create_event(group: group, owner: @owner, status: "published", visibility: "normal",
                                            start_time: now + 1.day, end_time: now + 1.day + 1.hour, **attrs) }
    in_shanghai = mk.(@shanghai)
    own_city = mk.(@dali, city: "上海市")
    create_event(group: @shanghai, owner: @owner, status: "draft", visibility: "normal",
                 start_time: now + 1.day, end_time: now + 1.day + 1.hour)
    in_shenzhen = mk.(@shenzhen)
    write_city_without_callbacks(@shanghai, "Shanghai")

    ids = ->(city) { get "/api/v1/events", params: {city: city, limit: 100}; assert_response :success; json_response.fetch("data").pluck("id").sort }
    assert_equal [in_shanghai.id, own_city.id].sort, ids.("上海")
    assert_equal [in_shanghai.id, own_city.id].sort, ids.("上海市")
    assert_equal [in_shenzhen.id], ids.("深圳")
  end
end
