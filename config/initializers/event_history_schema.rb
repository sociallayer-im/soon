require "active_record/connection_adapters/postgresql_adapter"
# PostgreSQL trigger functions are omitted by Rails' Ruby schema dumper.
module EventHistorySchema
  private

  def tables(stream)
    super
    if @connection.data_source_exists?("event_activities")
      stream.puts '  execute Rails.root.join("db/audit/event_history_v1.sql").read'
    end
  end
end
ActiveRecord::ConnectionAdapters::PostgreSQL::SchemaDumper.prepend(EventHistorySchema)
