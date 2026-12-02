require "test_helper"

class SelfServiceTicketCancellationTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    @owner = create_user
    @buyer = create_user
    @group = create_group(owner: @owner)
    @event = create_event(group: @group, owner: @owner, timezone: "Asia/Shanghai",
      start_time: Time.iso8601("2026-12-12T10:00:00+08:00"),
      end_time: Time.iso8601("2026-12-12T12:00:00+08:00"))
    @ticket = create_ticket(event: @event, ticket_type: "event", quantity: 0)
    @participant = create_participant(event: @event, user: @buyer)
    @cutoff = Time.iso8601("2026-12-11T00:00:00+08:00")
    @rail_flags = ENV.to_h.slice("STRIPE_ENABLED", "WECHAT_PAY_ENABLED")
    ENV.update("STRIPE_ENABLED" => "true", "WECHAT_PAY_ENABLED" => "true")
  end

  teardown do
    %w[STRIPE_ENABLED WECHAT_PAY_ENABLED].each { |key| ENV.delete(key) }
    ENV.update(@rail_flags)
  end

  def create_order(**attrs)
    TicketItem.create!({ ticket: @ticket, event: @event, user: @buyer, participant: @participant,
      ticket_type: "event", amount: 0, status: "succeeded" }.merge(attrs))
  end

  def cancel(item, actor: @buyer, **params)
    post "/api/v1/tickets/#{item.id}/self_service_cancel", headers: auth_headers(actor), params: params
  end

  def stripe_result(setting, item, refund, status:, webhook_id:)
    StripeWebhookJob.perform_now(StripeEvent.create!(id: webhook_id, stripe_setting: setting,
      event_type: "refund.updated", payload: { data: { object: {
        id: refund.provider_ref, payment_intent: item.txhash, amount: refund.amount, currency: refund.currency,
        metadata: { ticket_refund_id: refund.id }, status: status
      } } }).id)
  end

  test "buyers can only cancel their own event tickets, with opt-in and a strict local cutoff" do
    item = create_order
    travel_to(@cutoff - 1.second) do
      assert_not @group.self_service_ticket_refunds?
      cancel(item)
      assert_response :unprocessable_entity

      @group.update!(self_service_ticket_refunds: true)
      cancel(item, actor: @owner)
      assert_response :not_found
      cancel(create_order(ticket_type: "group"))
      assert_response :unprocessable_entity
    end

    travel_to(@cutoff) do
      get "/api/v1/tickets/list", params: { profile_handle: @buyer.name, event_id: @event.id },
        headers: auth_headers(@buyer)
      assert_response :success
      eligibility = json_response.find { |row| row["id"] == item.id }.fetch("self_service_cancellation")
      assert_equal "deadline_passed", eligibility["status"]
      assert_equal @cutoff, Time.iso8601(eligibility["deadline"])

      cancel(item)
      assert_response :unprocessable_entity
      assert_equal "deadline_passed", json_response["code"]

      delete "/api/v1/events/#{@event.id}/participants/#{@participant.id}", headers: auth_headers(@buyer)
      assert_response :unprocessable_entity
      patch "/api/v1/events/#{@event.id}/participants/#{@participant.id}",
        params: { participant: { status: "maybe" } }, headers: auth_headers(@buyer)
      assert_response :unprocessable_entity
      assert_equal "attending", @participant.reload.status
    end
  end

  test "group managers can enable self-service refunds and members cannot" do
    manager = create_user
    create_membership(user: manager, group: @group, role: "manager")
    create_membership(user: @buyer, group: @group)
    path = "/api/v1/groups/#{@group.id}"
    patch path, params: { group: { self_service_ticket_refunds: true } }, headers: auth_headers(@buyer)
    assert_response :forbidden
    patch path, params: { group: { self_service_ticket_refunds: true } }, headers: auth_headers(manager)
    assert_response :success
    assert @group.reload.self_service_ticket_refunds?
  end

  test "free ticket releases inventory and emails the event owner when registration is cancelled" do
    @group.update!(self_service_ticket_refunds: true)
    item = create_order

    travel_to(@cutoff - 1.second) do
      assert_emails 1 do
        cancel(item)
        assert_response :success
      end
      assert_no_enqueued_emails { cancel(item) }
    end
    assert_equal "cancelled", item.reload.status
    assert_equal "cancelled", @participant.reload.status
    assert_equal 1, @ticket.reload.quantity
    email = ActionMailer::Base.deliveries.last
    assert_equal [@owner.email], email.to
    assert_includes email.text_part.body.decoded, @buyer.name
  end

  test "a Stripe refund confirmed at submission settles immediately" do
    @group.update!(self_service_ticket_refunds: true)
    setting = default_stripe_setting_for(@ticket)
    item = create_order(amount: 400, currency: "usd", txhash: "pi_test", payment_provider: "stripe",
      stripe_setting_id: setting.id)
    result = OpenStruct.new(id: "re_immediate", status: "succeeded", amount: 400, currency: "usd")

    travel_to(@cutoff - 1.second) do
      StripeGateway.stub(:create_refund, result) { cancel(item) }
      assert_response :success
      assert_equal "succeeded", json_response["status"]
    end

    assert_equal "refunded", item.reload.status
    assert_equal "cancelled", @participant.reload.status
    assert_equal "re_immediate", item.refunds.sole.provider_ref
  end

  test "Stripe failure preserves the seat and a retry can settle after the cutoff exactly once" do
    @group.update!(self_service_ticket_refunds: true)
    setting = default_stripe_setting_for(@ticket)
    item = create_order(amount: 1200, currency: "usd", txhash: "pi_test", payment_provider: "stripe",
      stripe_setting_id: setting.id)
    travel_to(@cutoff - 1.second) do
      fake = ->(account, payment_intent:, amount:, idempotency_key:, metadata:) do
        assert_equal setting, account
        assert_equal "pi_test", payment_intent
        assert_equal 1200, amount
        assert_equal "refund-#{metadata[:ticket_refund_id]}", idempotency_key
        OpenStruct.new(id: "re_test")
      end
      assert_no_enqueued_emails do
        StripeGateway.stub(:create_refund, fake) { cancel(item, amount: 1) }
        assert_response :success
        cancel(item)
        assert_response :unprocessable_entity
        assert_equal "pending", json_response["code"]
        stripe_result(setting, item, item.refunds.sole, status: "failed", webhook_id: "evt_failed")
      end
      assert_equal "attending", @participant.reload.status
      assert_equal "failed", item.refunds.sole.status
      StripeGateway.stub(:create_refund, OpenStruct.new(id: "re_retry")) { cancel(item) }
      assert_response :success
    end

    refund = item.refunds.find_by!(status: "pending")
    travel_to(@cutoff + 1.hour) do
      assert_emails 1 do
        stripe_result(setting, item, refund, status: "succeeded", webhook_id: "evt_success")
        stripe_result(setting, item, refund, status: "succeeded", webhook_id: "evt_replayed")
      end
    end
    assert_equal "refunded", item.reload.status
    assert_equal "cancelled", @participant.reload.status
    assert_equal 1, @ticket.reload.quantity
    assert_includes ActionMailer::Base.deliveries.last.text_part.body.decoded, "12.00 USD via Stripe"
  end

  test "WeChat refund settles the order without cancelling a registration with another active ticket" do
    @group.update!(self_service_ticket_refunds: true)
    setting = create_wechat_pay_setting
    item = create_order(amount: 100, currency: "cny", txhash: "wx_test", payment_provider: "wechat",
      wechat_pay_setting_id: setting.id)
    other_order = create_order
    travel_to(@cutoff - 1.second) do
      WechatPayGateway.stub(:create_refund, { "refund_id" => "wx_refund" }) { cancel(item) }
      assert_response :success
      assert_equal "attending", @participant.reload.status

      refund = item.refunds.sole
      response = WechatPayEvent.create!(id: "wechat-refunded", wechat_pay_setting: setting, event_type: "REFUND.SUCCESS",
        payload: { resource: { out_trade_no: item.id, out_refund_no: refund.id, refund_id: "wx_refund",
          refund_status: "SUCCESS", amount: { refund: 100, total: 100 } } })
      assert_no_enqueued_emails { WechatPayWebhookJob.perform_now(response.id) }
      assert_equal "refunded", item.reload.status
      assert_equal "attending", @participant.reload.status
      assert_emails(1) { cancel(other_order) }
      assert_response :success
    end
    assert_equal "cancelled", @participant.reload.status
  end

  test "WeChat callback cancels a paid registration and emails the event owner once" do
    @group.update!(self_service_ticket_refunds: true)
    setting = create_wechat_pay_setting
    item = create_order(amount: 2500, currency: "cny", txhash: "wx_paid", payment_provider: "wechat",
      wechat_pay_setting_id: setting.id)
    travel_to(@cutoff - 1.second) do
      gateway = ->(account, order, refund) do
        assert_equal setting, account
        assert_equal item, order
        assert_equal 2500, refund.amount
        { "refund_id" => "wx_paid_refund" }
      end
      WechatPayGateway.stub(:create_refund, gateway) { cancel(item) }
      assert_response :success
      assert_equal "attending", @participant.reload.status
    end

    refund = item.refunds.sole
    travel_to(@cutoff + 1.second) do
      assert_emails 1 do
        %w[wx_success wx_repeat].each do |id|
          event = WechatPayEvent.create!(id: id, wechat_pay_setting: setting, event_type: "REFUND.SUCCESS",
            payload: { resource: { out_trade_no: item.id, out_refund_no: refund.id, refund_id: "wx_paid_refund",
              refund_status: "SUCCESS", amount: { refund: 2500, total: 2500 } } })
          WechatPayWebhookJob.perform_now(event.id)
        end
      end
    end
    assert_equal "refunded", item.reload.status
    assert_equal "cancelled", @participant.reload.status
    assert_equal [@owner.email], ActionMailer::Base.deliveries.last.to
    assert_includes ActionMailer::Base.deliveries.last.text_part.body.decoded, "25.00 CNY via WeChat Pay"
  end

  test "the previous local midnight uses its own UTC offset across daylight saving changes" do
    item = create_order
    @event.update!(timezone: "America/New_York",
      start_time: Time.iso8601("2026-03-09T10:00:00-04:00"), end_time: Time.iso8601("2026-03-09T11:00:00-04:00"))
    assert_equal Time.iso8601("2026-03-08T00:00:00-05:00"), item.self_service_deadline
  end
end
