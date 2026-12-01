class EventActivity < ApplicationRecord
  # A checkout may call a payment provider outside a SQL transaction. Bind
  # request identity to its leased connection without extending transaction lifetimes.
  def self.with_actor(source:, operation_id: nil, actor: nil)
    connection_pool.with_connection do |db|
      previous = db.select_value("SELECT current_setting('sola.event_actor', true)")
      parent = previous.present? ? JSON.parse(previous) : {}
      context = { source: source, operation_id: operation_id || parent["operation_id"] || SecureRandom.uuid,
        actor_id: actor&.id }.compact
      db.execute("SELECT set_config('sola.event_actor', #{db.quote(context.to_json)}, false)")
      begin
        yield
      ensure
        db.execute("SELECT set_config('sola.event_actor', #{db.quote(previous.to_s)}, false)") unless db.raw_connection.transaction_status == PG::PQTRANS_INERROR
      end
    end
  end
end
