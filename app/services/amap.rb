# Amap (高德) Web Service API: finding places in mainland China and reading
# Amap share links. Results are place attributes ready for Place, with
# coordinates converted from Amap's GCJ-02 to WGS-84 (see GeoCoord).
#
# Needs AMAP_WEB_SERVICE_KEY (a「Web服务」key); AMAP_WEB_SERVICE_SECRET
# only when the key has digital signatures on.
module Amap
  Error = Class.new(StandardError)

  BASE = "https://restapi.amap.com"
  TIMEOUT = 6
  SHARE_HOSTS = %w[surl.amap.com wb.amap.com amap.com www.amap.com ditu.amap.com uri.amap.com m.amap.com].freeze
  REGIONS = { "香港特别行政区" => "HK", "澳门特别行政区" => "MO", "台湾省" => "TW" }.freeze

  module_function

  def configured?
    ENV["AMAP_WEB_SERVICE_KEY"].present?
  end

  # Up to `limit` places matching `keywords`, nearest `region` (a city name) first.
  def search(keywords, region: nil, limit: 10)
    data = get("/v5/place/text", keywords: keywords.to_s.strip.first(80), region: region.presence,
               page_size: limit.clamp(1, 25), show_fields: "business")
    Array(data["pois"]).filter_map { place_from_poi(_1) }
  end

  def detail(poi_id)
    return nil unless poi_id.to_s.match?(/\A[A-Z0-9]{10}\z/)

    place_from_poi(Array(get("/v5/place/detail", id: poi_id)["pois"]).first)
  end

  # The place an Amap link points at, or nil for anything else. Handles
  # share short links (surl.amap.com), wb.amap.com/?p=…, amap.com/place/<id>
  # and uri.amap.com/marker?position=lng,lat&name=….
  def resolve_url(url)
    uri = URI.parse(url.to_s.strip)
    return nil unless uri.is_a?(URI::HTTP) && SHARE_HOSTS.include?(uri.host)

    uri = URI.parse(redirect_target(uri)) if uri.host == "surl.amap.com"
    params = URI.decode_www_form(uri.query.to_s).to_h
    if (p = params["p"]).present?
      id, lat, lng, name, address = p.split(",", 5)
      detail(id) || pinned(name, address, lat, lng)
    elsif (id = uri.path[%r{/place/([A-Z0-9]{10})}, 1])
      detail(id)
    elsif (position = params["position"]).present?
      lng, lat = position.split(",")
      pinned(params["name"].presence || "Pinned location", nil, lat, lng)
    end
  rescue URI::InvalidURIError
    nil
  end

  def place_from_poi(poi)
    return nil unless poi.is_a?(Hash) && poi["location"].to_s.include?(",")

    lng, lat = poi["location"].split(",").map(&:to_f)
    wlat, wlng = GeoCoord.gcj02_to_wgs84(lat, lng)
    province = poi["pname"].to_s
    city = poi["cityname"].to_s
    area = [ province, (city unless city == province), poi["adname"], poi["address"].presence ].compact.join
    { name: poi["name"], address: area.presence, latitude: wlat, longitude: wlng,
      amap_poi_id: poi["id"].presence, country_code: REGIONS.fetch(province, "CN"), city: city.presence }
  end

  def pinned(name, address, lat, lng)
    return nil unless lat.to_s.match?(/\A-?\d+(\.\d+)?\z/) && lng.to_s.match?(/\A-?\d+(\.\d+)?\z/)

    wlat, wlng = GeoCoord.gcj02_to_wgs84(lat, lng)
    { name: name.presence || "Pinned location", address: address.presence, latitude: wlat, longitude: wlng,
      amap_poi_id: nil, country_code: GeoCoord.in_china?(lat, lng) ? "CN" : nil, city: nil }
  end

  def redirect_target(uri)
    response = HTTPX.with(timeout: { connect_timeout: TIMEOUT, request_timeout: TIMEOUT }).get(uri.to_s)
    raise Error, "amap link unreachable" if response.is_a?(HTTPX::ErrorResponse)
    location = response.headers["location"]
    raise Error, "amap link did not redirect" if location.blank?
    location
  end

  def get(path, **params)
    key = ENV["AMAP_WEB_SERVICE_KEY"]
    raise Error, "amap is not configured" if key.blank?

    params = params.compact.transform_values(&:to_s).merge(key: key)
    if (secret = ENV["AMAP_WEB_SERVICE_SECRET"]).present?
      params[:sig] = Digest::MD5.hexdigest(params.sort.map { |k, v| "#{k}=#{v}" }.join("&") + secret)
    end
    response = HTTPX.with(timeout: { connect_timeout: TIMEOUT, request_timeout: TIMEOUT }).get(BASE + path, params: params)
    raise Error, "amap unreachable" if response.is_a?(HTTPX::ErrorResponse)
    data = JSON.parse(response.body.to_s)
    raise Error, "amap: #{data['info']}" unless data["status"].to_s == "1"
    data
  rescue JSON::ParserError
    raise Error, "amap: bad response"
  end
end
