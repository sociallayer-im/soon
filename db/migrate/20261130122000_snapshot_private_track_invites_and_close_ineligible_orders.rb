class SnapshotPrivateTrackInvitesAndCloseIneligibleOrders < ActiveRecord::Migration[8.1]
  def change
    add_column :group_invites, :private_track_ids, :string, array: true, default: [], null: false, if_not_exists: true
    add_column :ticket_items, :private_track_payment_blocked_at, :datetime, if_not_exists: true
  end
end
