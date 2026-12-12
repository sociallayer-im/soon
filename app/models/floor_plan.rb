# A group's floor plan, stored in groups.floor_plan and drawn as SVG by the
# frontend: the line art (one path), labels, plain shapes, and the zones a
# venue can be tied to (Venue#floor_plan_zone). It is data, not an SVG file,
# so nothing an organizer uploads ever reaches a page as markup.
#
#   { "version": 1, "width": 1280, "height": 896,
#     "art": "M0 0L10 0Z…",                           # filled, even-odd
#     "texts": [{ "text", "x", "y", "size", "rotate", "length", "outline", "cjk" }],
#     "quads": [[[x, y] × 4]], "circles": [{ "cx", "cy", "r", "dashed" }],
#     "zones": [{ "id", "name", "points": [[x, y], …] }] }
module FloorPlan
  Invalid = Class.new(StandardError)

  PATH = /\A[MLHVCSQTAZmlhvcsqtaz0-9eE.,\s-]*\z/
  ZONE_ID = /\A[A-Za-z0-9_-]{1,32}\z/
  LIMITS = { art: 300_000, texts: 500, quads: 2_000, circles: 200, zones: 200, points: 200 }.freeze

  module_function

  # The plan with only the known keys, or raises Invalid naming what is wrong.
  def normalize(raw)
    raw = raw.to_unsafe_h if raw.respond_to?(:to_unsafe_h)
    raise Invalid, "floor_plan must be an object" unless raw.is_a?(Hash)
    raw = raw.deep_stringify_keys
    width = num(raw["width"], "width", min: 1, max: 10_000)
    height = num(raw["height"], "height", min: 1, max: 10_000)
    art = raw["art"].to_s
    raise Invalid, "art must be path data" unless art.size <= LIMITS[:art] && art.match?(PATH)

    zones = list(raw["zones"], :zones).map do |z|
      id = z.is_a?(Hash) && z["id"].to_s
      raise Invalid, "zone id must be 1-32 letters, digits, - or _" unless id&.match?(ZONE_ID)
      { "id" => id, "name" => str(z["name"], "zone name", 120), "points" => points(z["points"], 3, LIMITS[:points]) }
    end
    raise Invalid, "zone ids must be unique" unless zones.map { _1["id"] }.uniq.size == zones.size

    {
      "version" => 1, "width" => width, "height" => height, "art" => art,
      "texts" => list(raw["texts"], :texts).map { |t|
        raise Invalid, "texts must be objects" unless t.is_a?(Hash)
        { "text" => str(t["text"], "text", 80), "x" => num(t["x"], "text x"), "y" => num(t["y"], "text y"),
          "size" => num(t["size"], "text size", min: 1, max: 500), "rotate" => num(t["rotate"] || 0, "text rotate", min: -360, max: 360),
          "length" => t["length"].nil? ? nil : num(t["length"], "text length", min: 0),
          "outline" => t["outline"] == true, "cjk" => t["cjk"] == true }.compact
      },
      "quads" => list(raw["quads"], :quads).map { |q| points(q, 4, 4) },
      "circles" => list(raw["circles"], :circles).map { |c|
        raise Invalid, "circles must be objects" unless c.is_a?(Hash)
        { "cx" => num(c["cx"], "circle cx"), "cy" => num(c["cy"], "circle cy"),
          "r" => num(c["r"], "circle r", min: 0), "dashed" => c["dashed"] == true }
      },
      "zones" => zones,
    }
  end

  def zone_ids(plan)
    Array(plan && plan["zones"]).map { _1["id"] }
  end

  def list(value, key)
    return [] if value.nil?
    raise Invalid, "#{key} must be a list of at most #{LIMITS[key]}" unless value.is_a?(Array) && value.size <= LIMITS[key]
    value
  end

  def points(value, min, max)
    unless value.is_a?(Array) && value.size.between?(min, max) && value.all? { _1.is_a?(Array) && _1.size == 2 }
      raise Invalid, "points must be #{min}-#{max} [x, y] pairs"
    end
    value.map { |x, y| [ num(x, "point"), num(y, "point") ] }
  end

  def num(value, name, min: -100_000, max: 100_000)
    raise Invalid, "#{name} must be a number" unless value.is_a?(Numeric) && value.finite? && value.between?(min, max)
    value.round(2)
  end

  def str(value, name, max)
    raise Invalid, "#{name} must be text of at most #{max} characters" unless value.is_a?(String) && value.size.between?(1, max)
    value
  end
end
