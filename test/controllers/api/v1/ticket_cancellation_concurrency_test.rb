require "test_helper"

class TicketCancellationConcurrencyTest < ActionDispatch::IntegrationTest
  self.use_transactional_tests = false

  test "checkout waiting on a price edit records the committed free revision" do
    owner = create_user
    buyer = create_user
    group = create_group(owner: owner)
    event = create_event(group: group, owner: owner, status: "published")
    ticket = create_ticket(event: event)
    method = create_payment_method(item: ticket)
    headers = auth_headers(buyer)
    backend_pid = Queue.new
    checkout = nil
    event.with_lock do
      method.destroy!
      checkout = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |db|
          backend_pid << db.select_value("SELECT pg_backend_pid()").to_i
          session = ActionDispatch::Integration::Session.new(Rails.application)
          session.post("/api/v1/events/#{event.id}/tickets/#{ticket.id}/rsvp", headers: headers)
          session.response.status
        end
      end
      pid = Timeout.timeout(5) { backend_pid.pop }
      ActiveRecord::Base.uncached do
        Timeout.timeout(5) do
          sleep 0.01 until ActiveRecord::Base.connection.select_value("SELECT cardinality(pg_blocking_pids(#{pid}))").positive?
        end
      end
    end
    assert_equal 200, Timeout.timeout(5) { checkout.value }
    order = event.ticket_items.sole
    change = EventActivity.find_by!(event_id: event.id, action: "payment_methods.delete")
    assert_equal [0, "no_payment_method", change.after_values.fetch("pricing_version")],
      [order.amount, order.pricing_reason, order.pricing_version]
  ensure
    checkout&.join(5)
    if event
      Ticketing::Activity.where(subject_type: "TicketItem", subject_id: event.ticket_items.select(:id)).delete_all
      Activity.where(item_type: "Participant", item_id: event.participants.select(:id)).delete_all
      event.ticket_items.destroy_all
      event.destroy!
      event.place&.destroy!
    end
    group&.destroy!
    [buyer, owner].compact.each(&:destroy!)
  end

  test "Stripe key rotation rechecks pending orders after a concurrent RSVP commits" do
    previous_flag = ENV["STRIPE_ENABLED"]
    ENV["STRIPE_ENABLED"] = "true"
    owner = create_user
    buyer = create_user
    group = create_group(owner: owner)
    event = create_event(group: group, owner: owner, status: "published")
    ticket = create_ticket(event: event)
    method = create_payment_method(item: ticket)
    setting = method.stripe_setting
    version = setting.credential_version
    owner_headers = auth_headers(owner)
    buyer_headers = auth_headers(buyer)
    backend_pid = Queue.new
    rotation = nil

    reject_gateway_call = ->(*) { flunk "blocked rotation must not contact Stripe" }
    StripeGateway.stub :delete_webhook_endpoint, reject_gateway_call do
      StripeGateway.stub :validate_key, reject_gateway_call do
        ActiveRecord::Base.transaction do
          StripeSetting.lock("FOR SHARE").find(setting.id)
          rotation = Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do |db|
              backend_pid << db.select_value("SELECT pg_backend_pid()").to_i
              session = ActionDispatch::Integration::Session.new(Rails.application)
              session.patch("/api/v1/stripe_settings/#{setting.id}", headers: owner_headers,
                params: { stripe_setting: { secret_key: "sk_test_replacement" } })
              session.response.status
            end
          end
          pid = Timeout.timeout(5) { backend_pid.pop }
          ActiveRecord::Base.uncached do
            Timeout.timeout(5) do
              sleep 0.01 until ActiveRecord::Base.connection.select_value("SELECT cardinality(pg_blocking_pids(#{pid}))").positive?
            end
          end

          post "/api/v1/events/#{event.id}/tickets/#{ticket.id}/rsvp",
            headers: buyer_headers, params: { payment_method_id: method.id }
          assert_response :success
        end
        assert_equal 422, Timeout.timeout(5) { rotation.value }
      end
    end

    order = event.ticket_items.sole
    assert_equal "pending", order.status
    assert_equal version, order.credential_version
    assert_equal version, setting.reload.credential_version
  ensure
    rotation&.join(5)
    if event
      Ticketing::Activity.where(subject_type: "TicketItem", subject_id: event.ticket_items.select(:id)).delete_all
      event.ticket_items.destroy_all
      event.destroy!
      event.place&.destroy!
    end
    group&.destroy!
    setting&.destroy!
    [buyer, owner].compact.each(&:destroy!)
    ENV["STRIPE_ENABLED"] = previous_flag
  end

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
