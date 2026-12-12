require "test_helper"

class AmapTest < ActiveSupport::TestCase
  C2 = { "id" => "B0FFIFDNAF", "name" => "华侨城创意文化园北区C2展厅", "location" => "113.992219,22.540690",
         "pname" => "广东省", "cityname" => "深圳市", "adname" => "南山区", "address" => "华侨城创意文化园南山特色文化街区北区" }.freeze

  setup { ENV["AMAP_WEB_SERVICE_KEY"] = "k" }
  teardown { ENV.delete("AMAP_WEB_SERVICE_KEY") }

  # Answers each GET by the first route whose pattern is in the URL; returns the URLs and params seen.
  def with_amap(routes)
    seen = []
    session = Object.new
    session.define_singleton_method(:get) do |url, params: {}|
      seen << [ url, params ]
      body, headers = routes.find { |pattern, _| url.include?(pattern) }&.last
      Struct.new(:status, :body, :headers).new(200, body.to_s, headers || {})
    end
    HTTPX.stub(:with, ->(**) { session }) { yield }
    seen
  end

  test "keyword search returns WGS-84 places with the full address" do
    places = nil
    seen = with_amap("/v5/place/text" => [ { status: "1", pois: [ C2 ] }.to_json ]) do
      places = Amap.search("C2展厅", region: "深圳")
    end
    place = places.first
    assert_equal "B0FFIFDNAF", place[:amap_poi_id]
    assert_equal "CN", place[:country_code]
    assert_equal "广东省深圳市南山区华侨城创意文化园南山特色文化街区北区", place[:address]
    # GCJ-02 22.540690,113.992219 is about 300 m from its WGS-84 point
    assert_in_delta 22.5437, place[:latitude], 0.001
    assert_in_delta 113.9872, place[:longitude], 0.001
    assert_equal({ keywords: "C2展厅", region: "深圳", page_size: "10", show_fields: "business", key: "k" }, seen.first.last)
  end

  test "a share short link resolves through its POI" do
    place = nil
    target = "https://wb.amap.com/?p=B0FFIFDNAF%2C22.54069%2C113.992219%2CC2%2Caddr&commonBizInfo=x"
    with_amap("surl.amap.com" => [ "", { "location" => target } ],
              "/v5/place/detail" => [ { status: "1", pois: [ C2 ] }.to_json ]) do
      place = Amap.resolve_url("https://surl.amap.com/abcDEF")
    end
    assert_equal "华侨城创意文化园北区C2展厅", place[:name]
  end

  test "a marker link without a POI keeps its pin; other links are not Amap's" do
    place = Amap.resolve_url("https://uri.amap.com/marker?position=113.992219,22.540690&name=C2")
    assert_equal "C2", place[:name]
    assert_equal "CN", place[:country_code]
    assert_nil Amap.resolve_url("https://evil.example/marker?position=1,2")
  end

  test "an Amap error is raised, not returned as places" do
    with_amap("/v5/place/text" => [ { status: "0", info: "INVALID_USER_KEY" }.to_json ]) do
      assert_raises(Amap::Error) { Amap.search("x") }
    end
  end

  test "GCJ-02 round-trips to WGS-84 within a metre; outside China nothing moves" do
    lat, lng = GeoCoord.gcj02_to_wgs84(22.540690, 113.992219)
    glat, glng = GeoCoord.wgs84_to_gcj02(lat, lng)
    assert_in_delta 22.540690, glat, 0.00001
    assert_in_delta 113.992219, glng, 0.00001
    assert_equal [ 51.5, -0.12 ], GeoCoord.wgs84_to_gcj02(51.5, -0.12)
  end
end
