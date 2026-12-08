require "test_helper"

# A group manager routes one member-run event's WeChat revenue to its
# organizer, who withdraws it personally (Event#wechat_payee_id,
# TicketItem#payee_id, Withdrawal#payee_id). The group's shared pool and its
# managers' withdrawals must not see that money, and it must only ever be
# set up by a manager.
class Api::V1::WechatPayeeTest < ActionDispatch::IntegrationTest
  include FactoryHelpers

  setup do
    ENV["WECHAT_PAY_ENABLED"] = "true"
    @merchant = create_wechat_pay_setting
    @group_owner = create_user
    @manager = create_user
    @group = create_group(owner: @group_owner)
    create_membership(user: @manager, group: @group, role: "manager")
    @organizer = create_user
    create_membership(user: @organizer, group: @group, role: "member")
    @event = create_event(group: @group, owner: @organizer)
  end

  teardown { ENV.delete("WECHAT_PAY_ENABLED") }

  def set_payee(user, payee)
    post "/api/v1/events/#{@event.id}/wechat_payee", params: { payee: payee }, headers: auth_headers(user)
  end

  def create_wechat_ticket(user, price: 1000)
    post "/api/v1/events/#{@event.id}/tickets",
      params: { ticket: { title: "微信票", ticket_type: "event", quantity: 5,
                          payment_methods_attributes: [ { chain: "wechat", kind: "fiat", price: price } ] } },
      headers: auth_headers(user)
  end

  def paid_order(payee: nil, amount: 10_000)
    ticket = @event.tickets.first || create_ticket(event: @event, quantity: 10)
    buyer = create_user
    TicketItem.create!(ticket: ticket, event: @event, user: buyer, ticket_type: "event",
      participant: create_participant(event: @event, user: buyer),
      status: "succeeded", amount: amount, currency: "cny", payment_provider: "wechat", chain: "wechat",
      wechat_pay_setting_id: @merchant.id, txhash: "4200#{SecureRandom.hex(3)}", paid_at: 1.hour.ago,
      payee_id: payee&.id)
  end

  def end_event = @event.update_columns(start_time: 2.days.ago, end_time: 1.day.ago)

  test "only a group owner or manager decides where the revenue goes, and only to the organizer" do
    [ @organizer, create_user ].each do |user|
      set_payee(user, "owner")
      assert_response :forbidden
    end
    assert_nil @event.reload.wechat_payee_id

    set_payee(@manager, "someone")
    assert_response :unprocessable_entity

    set_payee(@manager, "owner")
    assert_response :success
    assert_equal @organizer.id, @event.reload.wechat_payee_id

    get "/api/v1/events/#{@event.id}", headers: auth_headers(@organizer)
    assert_equal "owner", json_response["wechat_payee"]

    set_payee(@group_owner, "group")
    assert_nil @event.reload.wechat_payee_id
  end

  test "a manager can set up a WeChat ticket on a member's event only once its revenue is routed to the member" do
    create_wechat_ticket(@manager)
    assert_response :unprocessable_entity
    assert_match(/event owner must be a group manager/, json_response["error"])

    set_payee(@manager, "owner")
    create_wechat_ticket(@manager)
    assert_response :success

    # The organizer still cannot set one up or reprice it themselves.
    create_wechat_ticket(@organizer)
    assert_response :unprocessable_entity
    ticket = @event.tickets.sole
    patch "/api/v1/events/#{@event.id}/tickets/#{ticket.id}",
      params: { ticket: { payment_methods_attributes: [ { id: ticket.payment_methods.sole.id, price: 1 } ] } },
      headers: auth_headers(@organizer)
    assert_response :unprocessable_entity
    assert_equal 1000, ticket.payment_methods.sole.reload.price

    # Editing a non-WeChat field of that ticket is a WeChat ticket edit too.
    patch "/api/v1/events/#{@event.id}/tickets/#{ticket.id}",
      params: { ticket: { title: "renamed" } }, headers: auth_headers(@organizer)
    assert_response :unprocessable_entity
  end

  test "an order snapshots the payee when placed; re-pointing the event later moves nothing" do
    set_payee(@manager, "owner")
    create_wechat_ticket(@manager)
    ticket = @event.tickets.sole
    buyer = create_user(wechat_openid: "o_payee_#{SecureRandom.hex(4)}")

    post "/api/v1/events/#{@event.id}/tickets/#{ticket.id}/rsvp",
      params: { payment_method_id: ticket.payment_methods.sole.id, chain: "wechat" }, headers: auth_headers(buyer)
    assert_response :success
    order = TicketItem.find(json_response["ticket_item"]["id"])
    assert_equal @organizer.id, order.payee_id

    set_payee(@manager, "group")
    assert_equal @organizer.id, order.reload.payee_id
  end

  test "the organizer's pool and the group's pool are separate" do
    paid_order(payee: @organizer, amount: 10_000)
    paid_order(payee: nil, amount: 5_000)
    end_event

    get "/api/v1/withdrawals/groups", headers: auth_headers(@manager)
    assert_equal 4_800, json_response["groups"].find { |g| g["id"] == @group.id }["available_amount"]
    assert_empty json_response["personal"]

    get "/api/v1/withdrawals/groups", headers: auth_headers(@organizer)
    assert_empty json_response["groups"]
    mine = json_response["personal"].sole
    assert_equal [ @group.id, 9_600, true ], mine.values_at("id", "available_amount", "personal")

    # The organizer withdraws their own pool…
    post "/api/v1/withdrawals",
      params: { group_id: @group.id, personal: true, bank_name: "ICBC", bank_account_number: "6222 0000", bank_account_name: "Org" },
      headers: auth_headers(@organizer)
    assert_response :created
    assert_equal 9_600, json_response["amount"]
    assert json_response["personal"]
    assert_equal @organizer.id, Withdrawal.last.payee_id

    # …which leaves the group's untouched, and the manager can't reach theirs.
    get "/api/v1/withdrawals/balance", params: { group_id: @group.id }, headers: auth_headers(@manager)
    assert_equal 4_800, json_response["available_amount"]
    get "/api/v1/withdrawals", params: { group_id: @group.id }, headers: auth_headers(@manager)
    assert_empty json_response
    get "/api/v1/withdrawals/balance", params: { group_id: @group.id, personal: true }, headers: auth_headers(@manager)
    assert_response :forbidden

    # And the organizer can't reach the group's.
    get "/api/v1/withdrawals/balance", params: { group_id: @group.id }, headers: auth_headers(@organizer)
    assert_response :forbidden
    get "/api/v1/withdrawals", params: { group_id: @group.id, personal: true }, headers: auth_headers(@organizer)
    assert_equal 1, json_response.size
  end

  test "a refund on a routed order is checked against the organizer's pool, not the group's" do
    set_payee(@manager, "owner")
    order = paid_order(payee: @organizer, amount: 10_000)
    paid_order(payee: nil, amount: 50_000)
    end_event
    Withdrawal.create!(group: @group, user: @organizer, payee: @organizer, amount: 9_600, status: "completed",
      bank_name: "b", bank_account_number: "1", bank_account_name: "n")

    # The group still holds 48,000 of its own, but the organizer's pool is
    # empty: refunding their buyer must not be paid with the group's money.
    sent = nil
    WechatPayGateway.stub :create_refund, ->(_s, _i, r) { sent = r.amount; { "refund_id" => "5000_#{r.id}" } } do
      post "/api/v1/tickets/#{order.id}/refund", headers: auth_headers(@manager)
    end
    assert_nil sent, "nothing may be sent to WeChat"
    assert_response :unprocessable_entity
    assert_equal "INSUFFICIENT_GROUP_BALANCE", json_response["code"]

    # A group order's refund is still paid from the group's pool.
    group_order = TicketItem.where(payee_id: nil).sole
    WechatPayGateway.stub :create_refund, ->(_s, _i, r) { sent = r.amount; { "refund_id" => "5000_#{r.id}" } } do
      post "/api/v1/tickets/#{group_order.id}/refund", headers: auth_headers(@manager)
    end
    assert_response :success
    assert_equal 50_000, sent
  end

  test "settling a personal request checks the organizer's pool, even when the group's has money" do
    order = paid_order(payee: @organizer, amount: 10_000)
    paid_order(payee: nil, amount: 50_000)
    end_event
    w = Withdrawal.create!(group: @group, user: @organizer, payee: @organizer, amount: 9_600, status: "pending",
      bank_name: "b", bank_account_number: "1", bank_account_name: "n")
    # The organizer's buyer was refunded after the request: their pool can no
    # longer cover it, whatever the group's holds.
    Refund.create!(ticket_item: order, requested_by: @manager, amount: 10_000, status: "succeeded", currency: "cny")
    order.update_columns(status: "refunded")
    admin = create_user(admin: true)

    patch "/api/v1/admin/withdrawals/#{w.id}", params: { status: "completed" }, headers: auth_headers(admin)
    assert_response :unprocessable_entity
    assert_equal "pending", w.reload.status

    get "/api/v1/admin/withdrawals", headers: auth_headers(admin)
    row = json_response.is_a?(Array) ? json_response.find { |r| r["id"] == w.id } : json_response["data"].find { |r| r["id"] == w.id }
    assert_equal @organizer.id, row["payee_id"]
  end
end
