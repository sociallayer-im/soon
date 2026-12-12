class AddPlaceMapFields < ActiveRecord::Migration[8.1]
  def up
    # Which map app a place opens in first (CN → Amap, else Google), and the
    # ids those apps know it by. latitude/longitude stay WGS-84.
    add_column :places, :country_code, :string, if_not_exists: true
    add_column :places, :amap_poi_id, :string, if_not_exists: true
    add_column :places, :google_place_id, :string, if_not_exists: true
    add_index :places, :amap_poi_id, if_not_exists: true
    add_index :places, :google_place_id, if_not_exists: true
    execute <<~SQL
      UPDATE places SET google_place_id = data->>'place_id'
      WHERE google_place_id IS NULL AND coalesce(data->>'place_id', '') <> ''
    SQL
  end

  def down
    remove_column :places, :google_place_id, if_exists: true
    remove_column :places, :amap_poi_id, if_exists: true
    remove_column :places, :country_code, if_exists: true
  end
end
