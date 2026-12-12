class Api::V1::PlacesController < Api::BaseController
  include IdempotentCreation
  before_action :set_place, only: :show

  def index
    render_collection Place.all, blueprint: PlaceBlueprint
  end

  def show
    render json: PlaceBlueprint.render(@place)
  end

  # POST /api/v1/places — find-or-create. Every location-bearing write
  # in the frontend (events, venues, markers) resolves its location to a
  # place_id through here first, so creating an existing place returns the
  # existing record (200) instead of erroring; a new one creates it (201).
  # A map id (Amap POI, Google place) is matched before the name, and fills
  # in what the stored record is missing — never overwrites it.
  def create
    attrs = place_params.to_h
    existing = (attrs["amap_poi_id"].present? && Place.find_by(amap_poi_id: attrs["amap_poi_id"])) ||
               (attrs["google_place_id"].present? && Place.find_by(google_place_id: attrs["google_place_id"])) ||
               Place.order(:created_at).find_by(attrs.slice("name", "address", "latitude", "longitude").compact)
    if existing
      existing.fill_blanks!(place_params)
      render json: PlaceBlueprint.render(existing)
    else
      place = Place.create!(place_params)
      render json: PlaceBlueprint.render(place), status: :created
    end
  rescue ActiveRecord::RecordInvalid => e
    render_error(e.record.errors.full_messages.join(", "))
  end

  # GET /api/v1/places/search?query= — typeahead over name/address.
  def search
    q = params[:query].to_s.strip
    return render json: [] if q.blank?

    places = Place.where("name ILIKE :q OR address ILIKE :q", q: "%#{Place.sanitize_sql_like(q)}%")
                  .order(:name).limit(20)
    render json: PlaceBlueprint.render(places)
  end

  # GET /api/v1/places/lookup?query=&region= — places on Amap (mainland
  # China) for the location picker: an Amap share link resolves to its
  # place, anything else is a keyword search near `region` (a city).
  # Results are not saved; POST /places with the one picked.
  def lookup
    query = params[:query].to_s.strip
    return render json: [] if query.blank?
    return render_error("map search is not available", status: :service_unavailable) unless Amap.configured?

    url = query[%r{https?://\S+}]
    places = url ? [ Amap.resolve_url(url) ].compact : Amap.search(query, region: params[:region])
    render json: places
  rescue Amap::Error => e
    Rails.logger.warn("[places#lookup] #{e.message}")
    render_error("map search failed", status: :bad_gateway)
  end

  private

  def set_place
    @place = Place.find(params[:id])
  end

  def place_params
    params.require(:place).permit(:name, :address, :latitude, :longitude, :description,
                                  :country_code, :amap_poi_id, :google_place_id, data: {})
  end
end
