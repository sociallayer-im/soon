class AddInventoryReservedToTicketItems < ActiveRecord::Migration[8.1]
  def change
    add_column :ticket_items, :inventory_reserved, :boolean, default: true, null: false, if_not_exists: true
  end
end
