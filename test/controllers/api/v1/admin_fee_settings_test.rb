require "test_helper"
require Rails.root.join("db/migrate/20261231010000_snapshot_wechat_fees")

class Api::V1::AdminFeeSettingsTest < ActionDispatch::IntegrationTest
  setup do
    @admin = create_user(admin: true)
    @owner = create_user
    @group = create_group(owner: @owner)
    @event = create_event(group: @group, owner: @owner)
    @ticket = create_ticket(event: @event, quantity: 20)
    @url = "/api/v1/admin/fee_settings"
  end

  def order(amount = 10000)
    TicketItem.create!(ticket: @ticket, event: @event, user: create_user, ticket_type: "event",
      status: "succeeded", amount: amount, currency: "cny", payment_provider: "wechat")
  end

  def change_rule(scope, **attrs)
    get @url, params: {group_id: scope}, headers: auth_headers(@admin)
    assert_response :success
    patch @url, params: {group_id: scope, revision: json_response.fetch("revision"), **attrs}, headers: auth_headers(@admin), as: :json
    assert_response :success
  end

  test "platform default, immediate override, inheritance and old snapshots" do
    first = order
    assert_equal [100,300,100,300,9600], first.values_at(:wechat_fee_bps,:platform_fee_bps,:wechat_fee_cents,:platform_fee_cents,:organizer_net_cents)
    change_rule("global", wechat_bps: 60, platform_bps: 250)
    assert_equal 250, json_response["platform_bps"]
    second = order
    assert_equal 9690, second.organizer_net_cents
    assert_no_difference "WechatFeeRule.count" do
      patch @url, params: {group_id: @group.id, revision: json_response.fetch("revision"),
        wechat_bps: 60, platform_bps: 0, effective_at: 1.hour.from_now.iso8601}, headers: auth_headers(@admin), as: :json
      assert_response :unprocessable_entity
    end
    change_rule(@group.id, wechat_bps: 60, platform_bps: 0)
    assert_equal 9940, order.organizer_net_cents
    assert_equal 29230, Withdrawal.position(@group)[:net]
    assert_equal 400, Ticketing::RefundTerms.for(first.reload, covered: 10000).fee
    assert_equal 310, Ticketing::RefundTerms.for(second.reload, covered: 10000).fee
    change_rule(@group.id, inherit: true)
    assert json_response["inherited"]
    assert_equal 2, json_response["history"].size
    assert_equal 9690, order.organizer_net_cents
  end

  test "fully refunded organizer fee remains in group and event balances after a rate change" do
    item = order
    item.update_columns(status: "refunded")
    Refund.create!(ticket_item: item, requested_by: @owner, amount: 10000, fee_bearer: "organizer", fee_amount: 400, status: "succeeded")
    change_rule(@group.id, wechat_bps: 0, platform_bps: 0)
    assert_equal(-400, Withdrawal.position(@group)[:net])
    get "/api/v1/tickets/order_summary", params: {event_id: @event.id}, headers: auth_headers(@owner)
    assert_response :success
    assert_equal(-400, json_response.fetch("summary").first.fetch("withdrawable_amount"))
    order
    get "/api/v1/tickets/order_summary", params: {event_id: @event.id}, headers: auth_headers(@owner)
    row = json_response.fetch("summary").first
    assert_nil row["sola_fee_pct"]
    assert_equal 9600, row["withdrawable_amount"]
  end

  test "permissions, invalid changes and stale settings cannot rewrite a rule" do
    get @url + "/groups", params: {q: @group.name}, headers: auth_headers(@admin)
    assert_equal @group.id, json_response["groups"].first["id"]
    params = {group_id: "global", revision: "initial", wechat_bps: 100, platform_bps: 0}
    patch @url, params: params, headers: auth_headers(@owner), as: :json
    assert_response :forbidden
    patch @url, params: params.merge(platform_bps: 9999), headers: auth_headers(@admin), as: :json
    assert_response :unprocessable_entity
    change_rule("global", wechat_bps: 100, platform_bps: 0)
    patch @url, params: params, headers: auth_headers(@admin), as: :json
    assert_response :conflict
    assert_equal 1, WechatFeeRule.count
  end

  test "fractional cents are conserved across partial refunds and legacy pooled orders" do
    item = order(101)
    assert_equal 101, item.wechat_fee_cents + item.platform_fee_cents + item.organizer_net_cents
    terms = Ticketing::RefundTerms
    assert_equal 5, terms.for(item, covered: 50, remaining: 101).fee + terms.for(item, covered: 51, remaining: 51).fee
    ids = [item.id, order(101).id]
    TicketItem.where(id: ids).update_all(wechat_fee_bps: nil, platform_fee_bps: nil, wechat_fee_cents: nil,
      platform_fee_cents: nil, organizer_net_cents: nil)
    change_rule("global", wechat_bps: 0, platform_bps: 0)
    fresh = order(100)
    2.times { ActiveRecord::Migration.suppress_messages { SnapshotWechatFees.new.backfill } }
    assert_equal [100, 300, 2, 3, 96, true], item.reload.values_at(:wechat_fee_bps, :platform_fee_bps,
      :wechat_fee_cents, :platform_fee_cents, :organizer_net_cents, :legacy_fee_pool)
    assert_equal [0, 0, 100, false], fresh.reload.values_at(:wechat_fee_bps, :platform_fee_bps, :organizer_net_cents, :legacy_fee_pool)
    assert_equal 293, Withdrawal.position(@group)[:net]
  end
end
