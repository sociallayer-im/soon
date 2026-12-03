class AddSelfServiceTicketRefunds < ActiveRecord::Migration[8.1]
  def change
    add_column :groups, :self_service_ticket_refunds, :boolean, default: false, null: false, if_not_exists: true
    add_column :refunds, :self_service, :boolean, default: false, null: false, if_not_exists: true
  end
end
