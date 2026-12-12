class PlaceBlueprint < Blueprinter::Base
  identifier :id

  fields :name, :address, :latitude, :longitude, :description, :data, :created_at,
         :country_code, :amap_poi_id, :google_place_id
end
