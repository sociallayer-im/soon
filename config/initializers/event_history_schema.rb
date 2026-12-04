require "active_record/connection_adapters/postgresql_adapter"
# PostgreSQL trigger functions are omitted by Rails' Ruby schema dumper.
module EventHistorySchema
  private

  def tables(stream)
    super
    if @connection.data_source_exists?("event_activities")
      stream.puts '  execute Rails.root.join("db/audit/event_history_v1.sql").read'
      if @connection.data_source_exists?("ticket_waitlist_entries") &&
         @connection.column_exists?("ticket_waitlist_entries", "notification_sent_at")
        stream.puts '  execute Rails.root.join("db/audit/ticket_waitlist_history.sql").read'
      end
    end
  end
end
ActiveRecord::ConnectionAdapters::PostgreSQL::SchemaDumper.prepend(EventHistorySchema)
