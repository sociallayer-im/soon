require "test_helper"

class TicketCancellationConcurrencyTest < ActionDispatch::IntegrationTest
  self.use_transactional_tests = false

  test "a concurrent RSVP can reserve inventory while a cancellation waits for the event" do
    owner = create_user
    buyer = create_user
    next_buyer = create_user
    group = create_group(owner: owner, self_service_ticket_refunds: true)
    event = create_event(group: group, owner: owner, start_time: 4.days.from_now, end_time: 5.days.from_now)
    ticket = create_ticket(event: event, quantity: 2)
    rsvp = "/api/v1/events/#{event.id}/tickets/#{ticket.id}/rsvp"
    post rsvp, headers: auth_headers(buyer)
    assert_response :success
    order_id = json_response.fetch("ticket_item").fetch("id")

    cancel_headers = auth_headers(buyer)
    backend_pid = Queue.new
    cancellation = nil
    event.with_lock do
      cancellation = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          backend_pid << connection.select_value("SELECT pg_backend_pid()").to_i
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.post("/api/v1/tickets/#{order_id}/self_service_cancel", headers: cancel_headers)
          session.response.status
        end
      end
      pid = Timeout.timeout(5) { backend_pid.pop }
      connection = ActiveRecord::Base.connection
      ActiveRecord::Base.uncached do
        Timeout.timeout(5) do
          sleep 0.01 until connection.select_value("SELECT cardinality(pg_blocking_pids(#{pid}))").positive?
        end
      end
      connection.execute("SET LOCAL lock_timeout = '3s'")

      post rsvp, headers: auth_headers(next_buyer)
      assert_response :success
    end

    assert_equal 200, Timeout.timeout(5) { cancellation.value }
    assert_equal 1, ticket.reload.quantity
    assert_equal 1, event.reload.participant_count
    assert_equal "cancelled", event.participants.find_by!(user: buyer).status
    assert_equal "attending", event.participants.find_by!(user: next_buyer).status
  ensure
    cancellation&.join(5)
    if event
      Ticketing::Activity.where(subject_type: "TicketItem", subject_id: event.ticket_items.select(:id)).delete_all
      Activity.where(item_type: "Participant", item_id: event.participants.select(:id)).delete_all
      event.ticket_items.destroy_all
      event.destroy!
      event.place&.destroy!
    end
    group&.destroy!
    [buyer, next_buyer, owner].compact.each(&:destroy!)
  end
end
