class PreserveLegacyPrivateTracks < ActiveRecord::Migration[8.1]
  def up
    add_column :tracks, :group_pass_access_required, :boolean, default: false, null: false
    change_column_default :tracks, :group_pass_access_required, from: false, to: true
  end

  def down
    remove_column :tracks, :group_pass_access_required
  end
end
