class CreateGroupPassInvitationDeliveries < ActiveRecord::Migration[8.1]
  def change
    create_table :group_pass_invitation_deliveries, id: false do |t|
      t.string :delivery_key, primary_key: true
      t.datetime :created_at, null: false
    end
  end
end
