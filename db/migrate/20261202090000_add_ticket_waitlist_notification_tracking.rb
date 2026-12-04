class AddTicketWaitlistNotificationTracking < ActiveRecord::Migration[8.1]
  def up
    add_column :ticket_waitlist_entries, :notification_sent_at, :datetime, if_not_exists: true
    execute Rails.root.join("db/audit/ticket_waitlist_history.sql").read
  end

  def down
    execute "DROP TRIGGER IF EXISTS event_history ON ticket_waitlist_entries"
    remove_column :ticket_waitlist_entries, :notification_sent_at
  end
end
