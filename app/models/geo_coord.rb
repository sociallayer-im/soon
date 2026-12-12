# Coordinate systems. Places store WGS-84 (GPS, Google outside China);
# Amap and WeChat's map take GCJ-02, mainland China's mandated offset. The
# offset is a fixed formula; going back is a few rounds of fixed-point
# iteration, well under a metre.
module GeoCoord
  A = 6_378_245.0
  EE = 0.006693421622965943

  module_function

  # Roughly mainland China, where GCJ-02 applies (Hong Kong, Macau and
  # Taiwan use WGS-84 on Amap too, but the box is what Amap's own SDKs use).
  def in_china?(lat, lng)
    lat = lat.to_f
    lng = lng.to_f
    lng.between?(72.004, 137.8347) && lat.between?(0.8293, 55.8271)
  end

  def wgs84_to_gcj02(lat, lng)
    lat = lat.to_f
    lng = lng.to_f
    return [ lat, lng ] unless in_china?(lat, lng)

    dlat, dlng = offset(lat, lng)
    [ lat + dlat, lng + dlng ]
  end

  def gcj02_to_wgs84(lat, lng)
    lat = lat.to_f
    lng = lng.to_f
    return [ lat, lng ] unless in_china?(lat, lng)

    wlat, wlng = lat, lng
    5.times do
      glat, glng = wgs84_to_gcj02(wlat, wlng)
      wlat += lat - glat
      wlng += lng - glng
    end
    [ wlat.round(6), wlng.round(6) ]
  end

  def offset(lat, lng)
    x = lng - 105.0
    y = lat - 35.0
    dlat = -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * Math.sqrt(x.abs) +
           (20.0 * Math.sin(6.0 * x * Math::PI) + 20.0 * Math.sin(2.0 * x * Math::PI)) * 2.0 / 3.0 +
           (20.0 * Math.sin(y * Math::PI) + 40.0 * Math.sin(y / 3.0 * Math::PI)) * 2.0 / 3.0 +
           (160.0 * Math.sin(y / 12.0 * Math::PI) + 320 * Math.sin(y * Math::PI / 30.0)) * 2.0 / 3.0
    dlng = 300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * Math.sqrt(x.abs) +
           (20.0 * Math.sin(6.0 * x * Math::PI) + 20.0 * Math.sin(2.0 * x * Math::PI)) * 2.0 / 3.0 +
           (20.0 * Math.sin(x * Math::PI) + 40.0 * Math.sin(x / 3.0 * Math::PI)) * 2.0 / 3.0 +
           (150.0 * Math.sin(x / 12.0 * Math::PI) + 300.0 * Math.sin(x / 30.0 * Math::PI)) * 2.0 / 3.0
    radlat = lat / 180.0 * Math::PI
    magic = 1 - EE * Math.sin(radlat)**2
    sqrtmagic = Math.sqrt(magic)
    dlat = (dlat * 180.0) / ((A * (1 - EE)) / (magic * sqrtmagic) * Math::PI)
    dlng = (dlng * 180.0) / (A / sqrtmagic * Math.cos(radlat) * Math::PI)
    [ dlat, dlng ]
  end
end
