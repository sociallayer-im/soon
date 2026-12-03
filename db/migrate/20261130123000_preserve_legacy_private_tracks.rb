class PreserveLegacyPrivateTracks < ActiveRecord::Migration[8.1]
  def up
    # Skip entirely if the column already exists: re-running would only
    # re-flip the default, which an existing schema already has.
    return if column_exists?(:tracks, :group_pass_access_required)
    add_column :tracks, :group_pass_access_required, :boolean, default: false, null: false, if_not_exists: true
    change_column_default :tracks, :group_pass_access_required, from: false, to: true
  end

  def down
    remove_column :tracks, :group_pass_access_required
  end
end
