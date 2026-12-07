require "test_helper"

# Global search ranking, paging, typeahead and the anonymous search log
# (design/SEARCH_PLAN.md). The legacy response shape is covered in DiscoverTest.
class SearchTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_user
    @group = create_group(owner: @owner)
  end

  def event(title, starts_in: 1.day, **attrs)
    create_event(group: @group, owner: @owner, title: title,
      start_time: starts_in.from_now, end_time: starts_in.from_now + 2.hours, **attrs)
  end

  def search(keyword, **params)
    get "/api/v1/search", params: { keyword: keyword, **params }
    assert_response :success
    json_response
  end

  test "a short Latin keyword matches whole words only" do
    workshop = event("AI Workshop")
    event("Chiang Mai Night Market")
    event("OpenAI hackday")

    assert_equal [ workshop.id ], search("ai", type: "event")["events"].map { |e| e["id"] }
  end

  test "a longer or non-Latin keyword still matches inside words" do
    hit = event("Robotics club")
    cn = event("深圳科技周")

    assert_equal [ hit.id ], search("robot", type: "event")["events"].map { |e| e["id"] }
    assert_equal [ cn.id ], search("科技", type: "event")["events"].map { |e| e["id"] }
  end

  test "events search the title only, never the description" do
    event("Tea tasting", content: "We will talk about zeppelins")

    assert_empty search("zeppelin", type: "event")["events"]
  end

  test "ended events come after every upcoming one, each group nearest first" do
    later = event("Quokka later", starts_in: 10.days)
    sooner = event("Quokka sooner", starts_in: 2.days)
    old = event("Quokka old", starts_in: -30.days)
    recent = event("Quokka recent", starts_in: -3.days)

    body = search("quokka", type: "event")
    assert_equal [ sooner.id, later.id, recent.id, old.id ], body["events"].map { |e| e["id"] }
    assert_equal [ 2, 2 ], body["meta"].values_at("upcoming", "ended")
  end

  test "an exact title outranks a prefix, which outranks a substring" do
    inside = event("Big Wombat Fest", starts_in: 1.day)
    prefix = event("Wombat Fest", starts_in: 2.days)
    exact = event("Wombat", starts_in: 3.days)

    assert_equal [ exact.id, prefix.id, inside.id ], search("wombat", type: "event")["events"].map { |e| e["id"] }
  end

  test "a recurring series shows once, as its next occurrence, with its size" do
    event("Kayak weekly", starts_in: -7.days, recurring_id: "series-1")
    next_one = event("Kayak weekly", starts_in: 1.day, recurring_id: "series-1")
    event("Kayak weekly", starts_in: 8.days, recurring_id: "series-1")

    body = search("kayak", type: "event")
    assert_equal [ next_one.id ], body["events"].map { |e| e["id"] }
    assert_equal 3, body["events"].first["recurring_count"]
    assert_equal 1, body["meta"]["total"]
  end

  test "unpublished and private events stay out" do
    event("Narwhal draft", status: "draft")
    event("Narwhal unlisted", visibility: "unlisted")

    body = search("narwhal", type: "all")
    assert_empty body["events"]
    assert_equal 0, body["counts"]["events"]
  end

  test "an exact handle ranks first among users" do
    create_user(name: "pangolin-fan", nickname: "Pangolin Fan")
    exact = create_user(name: "pangolin", nickname: "P")
    create_user(name: "the-pangolin")

    assert_equal exact.id, search("pangolin", type: "user")["users"].first["id"]
  end

  test "groups rank exact, then prefix, then by members" do
    small = create_group(name: "ocelot-small")
    big = create_group(name: "ocelot-big")
    3.times { create_membership(user: create_user, group: big) }
    exact = create_group(name: "ocelot")
    inside = create_group(name: "the-ocelot")

    assert_equal [ exact.id, big.id, small.id, inside.id ],
      search("ocelot", type: "group")["groups"].map { |g| g["id"] }
  end

  test "one type pages with meta" do
    3.times { |i| event("Lemur #{i}", starts_in: (i + 1).days) }

    first = search("lemur", type: "event", limit: 2)
    assert_equal 2, first["events"].size
    assert_equal({ "page" => 1, "limit" => 2, "total" => 3, "next_page" => 2, "upcoming" => 3, "ended" => 0 }, first["meta"])

    second = search("lemur", type: "event", limit: 2, page: 2)
    assert_equal 1, second["events"].size
    assert_nil second["meta"]["next_page"]
    assert_equal 3, search("lemur", type: "event", limit: 2, page: 5)["meta"]["total"]
    assert_empty first["events"].map { |e| e["id"] } & second["events"].map { |e| e["id"] }
  end

  test "the all tab returns the top of each type and capped counts" do
    6.times { |i| event("Ibex #{i}") }
    create_group(name: "ibex-club")

    body = search("ibex", type: "all")
    assert_equal 5, body["events"].size
    assert_equal({ "events" => 6, "groups" => 1, "users" => 0 }, body["counts"])
    assert_not body.key?("badge_classes")
  end

  test "counts stop at the cap" do
    stub_const(SiteSearch, :COUNT_CAP, 2) do
      3.times { |i| event("Tapir #{i}") }
      assert_equal 2, search("tapir", type: "all")["counts"]["events"]
    end
  end

  test "the legacy shape keeps badge classes and ten of each" do
    11.times { |i| event("Gecko #{i}") }

    body = search("gecko")
    assert_equal 10, body["events"].size
    assert body.key?("badge_classes")
    assert_not body.key?("counts")
  end

  test "an unknown type is a bad request" do
    get "/api/v1/search", params: { keyword: "gecko", type: "badge" }
    assert_response :bad_request
  end

  test "a search is logged without identifying the searcher, and the click attaches to it" do
    event("Axolotl meetup")
    viewer = create_user

    get "/api/v1/search", params: { keyword: "  Axolotl ", type: "all", tab: "event" }, headers: auth_headers(viewer)
    log = SearchLog.find(json_response["search_id"])
    assert_equal "axolotl", log.keyword
    assert_equal "event", log.tab
    assert_equal 1, log.result_counts["events"]
    assert_not SearchLog.column_names.intersect?(%w[user_id ip user_agent])

    post "/api/v1/search/click", params: { search_id: log.id, type: "event", position: 0 }
    assert_response :no_content
    post "/api/v1/search/click", params: { search_id: log.id, type: "user", position: 3 }
    assert_equal [ "event", 0 ], log.reload.values_at(:clicked_type, :clicked_position)
  end

  test "only the all request is logged" do
    event("Okapi trail")
    assert_no_difference -> { SearchLog.count } do
      search("okapi", type: "event")
      search("okapi")
      get "/api/v1/search/suggest", params: { keyword: "okapi" }
    end
  end

  test "a click needs a known type and a position" do
    post "/api/v1/search/click", params: { search_id: "x", type: "badge", position: 0 }
    assert_response :bad_request
  end

  test "old log rows are cleaned up" do
    old = SearchLog.create!(keyword: "old", tab: "all", created_at: 91.days.ago)
    fresh = SearchLog.create!(keyword: "new", tab: "all")

    SearchLogCleanupJob.perform_now
    assert_not SearchLog.exists?(old.id)
    assert SearchLog.exists?(fresh.id)
  end

  test "suggest returns a few minimal rows of each type" do
    hit = event("Capybara social", recurring_id: "cap-1")
    create_group(name: "capybara-club")
    create_user(name: "capybara")

    get "/api/v1/search/suggest", params: { keyword: "capy" }
    assert_response :success
    assert_equal hit.id, json_response["events"].first["id"]
    assert_equal 1, json_response["events"].first["recurring_count"]
    assert_equal %w[end_time id image_url recurring_count start_time timezone title],
      json_response["events"].first.keys.sort
    assert_equal "capybara-club", json_response["groups"].first["name"]
    assert_equal "capybara", json_response["users"].first["name"]
  end

  test "a one-character keyword finds nothing" do
    event("X marks")
    assert_empty search("x", type: "all")["events"]
    get "/api/v1/search/suggest", params: { keyword: "x" }
    assert_empty json_response["events"]
  end

  private

  def stub_const(klass, name, value)
    old = klass.const_get(name)
    klass.send(:remove_const, name)
    klass.const_set(name, value)
    yield
  ensure
    klass.send(:remove_const, name)
    klass.const_set(name, old)
  end
end
