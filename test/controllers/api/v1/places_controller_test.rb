require "test_helper"

class Api::V1::PlacesControllerTest < ActionDispatch::IntegrationTest
  test "index lists places" do
    user = create_user
    place = create_place

    get "/api/v1/places", headers: auth_headers(user)
    assert_response :success
    ids = json_response["data"].map { |p| p["id"] }
    assert_includes ids, place.id
  end

  test "index requires authentication" do
    get "/api/v1/places"
    assert_response :unauthorized
  end

  test "show returns a place" do
    user = create_user
    place = create_place(address: "123 Main St")

    get "/api/v1/places/#{place.id}", headers: auth_headers(user)
    assert_response :success
    assert_equal place.id, json_response["id"]
    assert_equal "123 Main St", json_response["address"]
  end

  test "show 404s for an unknown id" do
    user = create_user
    get "/api/v1/places/does-not-exist", headers: auth_headers(user)
    assert_response :not_found
  end

  test "name is not required to be unique — two different real places can share a name" do
    first = create_place(name: "Duplicate Place", address: "1 First St")
    second = Place.create!(name: "Duplicate Place", address: "2 Second Ave")
    assert_not_equal first.id, second.id
  end

  test "create reuses identical locations but preserves different addresses" do
    owner = create_user
    post "/api/v1/places", params: { place: { name: "Shared Spot", address: "1 First St" } },
      headers: auth_headers(owner)
    assert_response :created
    first_id = json_response["id"]

    post "/api/v1/places", params: { place: { name: "Shared Spot", address: "1 First St" } },
      headers: auth_headers(owner)
    assert_response :success
    assert_equal first_id, json_response["id"]
    post "/api/v1/places", params: {place: {name: "Shared Spot",address: "2 Second St"}},headers: auth_headers(owner)
    assert_response :created
    assert_not_equal first_id,json_response["id"]
    assert_equal "2 Second St",json_response["address"]
  end

  test "latitude is bounded to +/-90 and longitude to +/-180" do
    place = Place.new(name: "Bad Coords", latitude: 200, longitude: -200)
    assert_not place.valid?
    assert_includes place.errors[:latitude], "must be less than or equal to 90"
    assert_includes place.errors[:longitude], "must be greater than or equal to -180"
  end

  test "latitude and longitude are optional" do
    place = Place.new(name: "No Coords")
    assert place.valid?
  end

  test "lookup searches Amap or resolves a pasted Amap link" do
    user = create_user
    hit = { name: "C2展厅", address: "广东省深圳市南山区", latitude: 22.54, longitude: 113.99, amap_poi_id: "B0FFIFDNAF", country_code: "CN" }
    ENV["AMAP_WEB_SERVICE_KEY"] = "k"
    Amap.stub(:search, ->(q, region:) { q == "C2" && region == "深圳" ? [ hit ] : [] }) do
      get "/api/v1/places/lookup", params: { query: "C2", region: "深圳" }, headers: auth_headers(user)
    end
    assert_response :success
    assert_equal "B0FFIFDNAF", json_response.first["amap_poi_id"]

    Amap.stub(:resolve_url, ->(url) { url == "https://surl.amap.com/x1" ? hit : nil }) do
      get "/api/v1/places/lookup", params: { query: "高德地图 https://surl.amap.com/x1 打开" }, headers: auth_headers(user)
    end
    assert_equal "C2展厅", json_response.first["name"]

    get "/api/v1/places/lookup", params: { query: "C2" }
    assert_response :unauthorized
  ensure
    ENV.delete("AMAP_WEB_SERVICE_KEY")
  end

  test "lookup says so when Amap is not configured" do
    get "/api/v1/places/lookup", params: { query: "C2" }, headers: auth_headers(create_user)
    assert_response :service_unavailable
  end

  test "create matches a map id first and only fills what the stored place lacks" do
    user = create_user
    hub = create_place(name: "muShenzhen Hub", description: "keep")
    # soda matches name, address and coordinates exactly (only those given).
    post "/api/v1/places", params: { place: { name: "muShenzhen Hub", amap_poi_id: "B0FFIFDNAF", country_code: "cn" } }, headers: auth_headers(user)
    assert_response :success
    assert_equal hub.id, json_response["id"]
    hub.update!(address: "C2展厅")
    hub.reload
    assert_equal [ "C2展厅", "B0FFIFDNAF", "CN", "keep" ], [ hub.address, hub.amap_poi_id, hub.country_code, hub.description ]

    post "/api/v1/places", params: { place: { name: "Another name", address: "elsewhere", amap_poi_id: "B0FFIFDNAF" } }, headers: auth_headers(user)
    assert_equal hub.id, json_response["id"]
    assert_equal "C2展厅", hub.reload.address
  end

  test "an event's map_place is its own place, else its venue's" do
    owner = create_user
    group = create_group(owner: owner)
    hub = create_place(name: "Hub", address: "C2展厅", latitude: 22.54, longitude: 113.99, country_code: "CN", amap_poi_id: "B0FFIFDNAF")
    venue = create_venue(group: group, owner: owner, place: hub)
    event = create_event(group: group, owner: owner, venue: venue)
    event.update!(place: nil)

    get "/api/v1/events/#{event.id}", headers: auth_headers(owner)
    assert_equal({ "id" => hub.id, "name" => "Hub", "address" => "C2展厅", "latitude" => 22.54, "longitude" => 113.99,
                   "country_code" => "CN", "amap_poi_id" => "B0FFIFDNAF", "google_place_id" => nil }, json_response["map_place"])

    get "/api/v1/events", params: { group_id: group.id, view: "schedule", start_date: event.start_time.to_date.to_s,
                                    end_date: event.end_time.to_date.to_s, timezone: "UTC" }, headers: auth_headers(owner)
    assert_equal "C2展厅", json_response["data"].find { _1["id"] == event.id }.dig("map_place", "address")

    own = create_place(name: "Factory", address: "宝安区")
    event.update!(place: own)
    get "/api/v1/events/#{event.id}", headers: auth_headers(owner)
    assert_equal "Factory", json_response.dig("map_place", "name")
  end

end
