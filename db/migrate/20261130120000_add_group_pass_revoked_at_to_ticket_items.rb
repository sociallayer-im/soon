class AddGroupPassRevokedAtToTicketItems < ActiveRecord::Migration[8.1]
  def change
    add_column :ticket_items, :group_pass_revoked_at, :datetime, if_not_exists: true
  end
end
