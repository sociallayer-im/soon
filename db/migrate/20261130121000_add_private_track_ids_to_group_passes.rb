class AddPrivateTrackIdsToGroupPasses < ActiveRecord::Migration[8.1]
  def change
    add_column :tickets, :private_track_ids, :string, array: true, default: [], null: false
    add_column :ticket_items, :private_track_ids, :string, array: true, default: [], null: false
    add_column :ticket_items, :private_track_scope_ids, :string, array: true, default: [], null: false
  end
end
