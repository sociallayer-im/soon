class CreateTicketWaitlistEntries < ActiveRecord::Migration[8.1]
  def change
    unless table_exists?(:ticket_waitlist_entries)
      create_table :ticket_waitlist_entries, id: :string do |t|
        t.references :event, type: :string, null: false, foreign_key: { on_delete: :cascade }, index: false
        t.references :ticket, type: :string, null: false, foreign_key: { on_delete: :cascade }, index: false
        t.references :user, type: :string, null: false, foreign_key: { on_delete: :cascade }, index: false
        t.references :ticket_item, type: :string, foreign_key: { on_delete: :nullify }
        t.string :status, null: false, default: "waiting"
        t.timestamps
      end
    end
    add_index :ticket_waitlist_entries, :event_id,
      where: "status = 'claimed'", name: "idx_ticket_waitlist_claimed", if_not_exists: true
    add_index :ticket_waitlist_entries, [:event_id, :user_id], unique: true,
      where: "status IN ('waiting', 'offered')", name: "idx_ticket_waitlist_active_user", if_not_exists: true
    add_index :ticket_waitlist_entries, [:event_id, :created_at, :id],
      where: "status IN ('waiting', 'offered')", name: "idx_ticket_waitlist_active_queue", if_not_exists: true
  end
end
