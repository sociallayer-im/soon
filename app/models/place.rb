class Place < ApplicationRecord
  has_many :events, dependent: :nullify
  has_many :markers, dependent: :destroy

  validates :name, presence: true
  validates :country_code, format: { with: /\A[A-Z]{2}\z/ }, allow_nil: true
  validates :amap_poi_id, format: { with: /\A[A-Z0-9]{10}\z/ }, allow_nil: true

  before_validation do
    self.country_code = country_code.to_s.strip.upcase.presence
    self.amap_poi_id = amap_poi_id.to_s.strip.presence
    self.google_place_id = google_place_id.to_s.strip.presence || (data.is_a?(Hash) ? data["place_id"].presence : nil)
  end

  # The stored place for these attributes: same Amap POI, same Google place,
  # else same name.
  def self.matching(attrs)
    attrs = attrs.to_h.with_indifferent_access
    google_id = attrs[:google_place_id].presence || attrs.dig(:data, :place_id).presence
    (attrs[:amap_poi_id].present? && find_by(amap_poi_id: attrs[:amap_poi_id])) ||
      (google_id && find_by(google_place_id: google_id)) ||
      find_by(name: attrs[:name])
  end

  # What a page needs to show the address and open it in a map app.
  def map_ref
    { id: id, name: name, address: address, latitude: latitude&.to_f, longitude: longitude&.to_f,
      country_code: country_code, amap_poi_id: amap_poi_id, google_place_id: google_place_id }
  end

  # Takes from `attrs` only what this record lacks.
  def fill_blanks!(attrs)
    attrs = attrs.to_h.with_indifferent_access
    %i[address country_code amap_poi_id google_place_id].each do |key|
      self[key] = attrs[key] if self[key].blank? && attrs[key].present?
    end
    if latitude.nil? && longitude.nil? && attrs[:latitude].present? && attrs[:longitude].present?
      self.latitude = attrs[:latitude]
      self.longitude = attrs[:longitude]
    end
    save! if changed?
  end
  validates :latitude, numericality: { greater_than_or_equal_to: -90, less_than_or_equal_to: 90 }, allow_nil: true
  # Longitude spans ±180 (latitude's ±90 bound previously applied to both,
  # rejecting any place east of 90°E — e.g. Tokyo at 139°E).
  validates :longitude, numericality: { greater_than_or_equal_to: -180, less_than_or_equal_to: 180 }, allow_nil: true

  # Name is intentionally NOT unique at the model/DB level: two genuinely
  # different real-world locations can share the same text name (a hotel
  # chain's "Patio" in two different cities, two venues both called
  # "Community Room"), and forcing a merge would corrupt data. Reuse on the
  # write path (PlacesController#create finding an exact existing name
  # before creating) is a soft, best-effort convenience, not an invariant.
end
