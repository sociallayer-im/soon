require "test_helper"

# Who bears the platform's service fee when a WeChat Pay order is refunded
# (Group#wechat_refund_fee_mode), and the rule that a refund may not be paid
# with money the group has already withdrawn.
class Api::V1::WechatRefundFeeTest < ActionDispatch::IntegrationTest
  include FactoryHelpers

  setup do
    ENV["WECHAT_PAY_ENABLED"] = "true"
    @admin = create_user(admin: true)
    @owner = create_user
    @group = create_group(owner: @owner)
    @event = create_event(group: @group, owner: @owner)
    @ticket = create_ticket(event: @event, quantity: 5)
    @merchant = create_wechat_pay_setting
    @buyer = create_user
    @item = TicketItem.create!(ticket: @ticket, event: @event, user: @buyer, ticket_type: "event",
      participant: create_participant(event: @event, user: @buyer),
      status: "succeeded", amount: 10_000, currency: "cny", payment_provider: "wechat", chain: "wechat",
      wechat_pay_setting_id: @merchant.id, txhash: "4200001", paid_at: 1.hour.ago)
  end

  teardown { ENV.delete("WECHAT_PAY_ENABLED") }

  def refund(item = @item, actor: @owner, **params)
    sent = nil
    WechatPayGateway.stub :create_refund, ->(_s, _i, r) { sent = r.amount; { "refund_id" => "5000_#{r.id}" } } do
      post "/api/v1/tickets/#{item.id}/refund", params: params, headers: auth_headers(actor)
    end
    sent
  end

  test "a new group's rule is: the organizer bears the fee" do
    assert_equal "organizer", @group.wechat_refund_fee_mode
    assert_equal 10_000, refund, "the buyer is sent the whole amount"
    assert_response :success

    row = @item.refunds.sole
    assert_equal [ 10_000, 400, "organizer" ], [ row.amount, row.fee_amount, row.fee_bearer ]
    assert row.full_refund
    assert_equal 400, json_response["fee_amount"]
  end

  test "none: nothing is kept, exactly as before the rule existed" do
    @group.update!(wechat_refund_fee_mode: "none")
    assert_equal 10_000, refund
    row = @item.refunds.sole
    assert_equal [ 10_000, 0, nil ], [ row.amount, row.fee_amount, row.fee_bearer ]
  end

  test "buyer: the buyer is sent the amount less the fee, and the order is still fully refunded" do
    @group.update!(wechat_refund_fee_mode: "buyer")
    assert_equal 9_600, refund
    assert_response :success

    row = @item.refunds.sole
    assert_equal [ 9_600, 400, "buyer" ], [ row.amount, row.fee_amount, row.fee_bearer ]
    assert row.full_refund, "refunding the whole order is a full refund even though less than its price is sent"

    @item.apply_refund_success!(row)
    assert_equal "refunded", @item.reload.status

    # Nothing is left to refund: the withheld fee is not a refundable remainder.
    refund
    assert_response :unprocessable_entity
  end

  test "buyer: a partial refund withholds the fee on that part only" do
    @group.update!(wechat_refund_fee_mode: "buyer")
    assert_equal 4_800, refund(amount: 5_000)
    row = @item.refunds.sole
    assert_equal [ 4_800, 200, "buyer" ], [ row.amount, row.fee_amount, row.fee_bearer ]
    assert_not row.full_refund
    @item.apply_refund_success!(row)

    # The other half is what remains — not 5,200.
    assert_equal 4_800, refund
    assert @item.refunds.order(:created_at).last.full_refund
  end

  test "buyer: when the organizer cancelled the event the buyer is made whole and the group bears the fee" do
    @group.update!(wechat_refund_fee_mode: "buyer")
    @event.update_columns(status: "cancelling")

    assert_equal 10_000, refund
    row = @item.refunds.sole
    assert_equal [ 10_000, 400, "organizer" ], [ row.amount, row.fee_amount, row.fee_bearer ]
  end

  test "a card order is never charged this fee" do
    setting = StripeSetting.create!(user: @owner, name: "k", secret_key: "sk_live_abcd1234")
    assert_equal "none", Ticketing::RefundTerms.mode_for(TicketItem.new(payment_provider: "stripe",
      event: @event, stripe_setting_id: setting.id))
  end

  test "a refund the group's remaining balance cannot cover is refused" do
    # The event is over and the group has withdrawn everything it earned.
    @event.update_columns(start_time: 2.days.ago, end_time: 1.day.ago)
    Withdrawal.create!(group: @group, user: @owner, amount: 9_600, currency: "cny", status: "completed",
      bank_name: "x", bank_account_number: "62220000", bank_account_name: "a")

    assert_nil refund, "nothing may be sent to WeChat"
    assert_response :unprocessable_entity
    assert_equal "INSUFFICIENT_GROUP_BALANCE", json_response["code"]
    assert_empty @item.refunds

    # New sales put money back in the pool, and the refund goes through.
    TicketItem.create!(ticket: @ticket, event: @event, user: create_user, ticket_type: "event",
      status: "succeeded", amount: 10_000, currency: "cny", payment_provider: "wechat")
    assert_equal 10_000, refund
    assert_response :success
  end

  test "before the event ends the money cannot have been withdrawn, so its refund is always covered" do
    post "/api/v1/withdrawals",
      params: { group_id: @group.id, bank_name: "x", bank_account_number: "62220000", bank_account_name: "a" },
      headers: auth_headers(@owner)
    assert_response :unprocessable_entity, "nothing is withdrawable while the event is still to come"

    assert_equal 10_000, refund
    assert_response :success
  end

  test "the fee the group owes is not a reason to refuse its last refund" do
    # One order, refunded in full: the pool holds 9,600 for it and the refund
    # takes 9,600 + the 400 fee. Only the 9,600 is cash the platform pays out.
    assert_equal 10_000, refund
    assert_response :success

    @item.apply_refund_success!(@item.refunds.sole)
    assert_equal 400, Withdrawal.breakdown(@group)[:overdrawn_amount], "owed, and recovered from the next sales"
  end

  test "the buyer is told what a self-service cancellation will return" do
    @group.update!(wechat_refund_fee_mode: "buyer", self_service_ticket_refunds: true)
    @event.update_columns(start_time: 5.days.from_now, end_time: 5.days.from_now + 2.hours)
    get "/api/v1/tickets/list", params: { profile_handle: @buyer.name, event_id: @event.id }, headers: auth_headers(@buyer)
    assert_response :success
    eligibility = json_response.find { |row| row["id"] == @item.id }.fetch("self_service_cancellation")
    assert_equal "available", eligibility["status"]
    assert_equal 9_600, eligibility["amount"], "what the buyer will actually receive"
    assert_equal 400, eligibility["fee_amount"]
    assert_equal 4, eligibility["fee_percent"]

    @group.update!(wechat_refund_fee_mode: "organizer")
    get "/api/v1/tickets/list", params: { profile_handle: @buyer.name, event_id: @event.id }, headers: auth_headers(@buyer)
    eligibility = json_response.find { |row| row["id"] == @item.id }.fetch("self_service_cancellation")
    assert_equal [ 10_000, 0 ], [ eligibility["amount"], eligibility["fee_amount"] ]
  end

  # ------------------------------------------------------------ the setting

  test "only a platform admin can see or change a group's rule" do
    get "/api/v1/admin/refund_fees", headers: auth_headers(@owner)
    assert_response :forbidden
    patch "/api/v1/admin/refund_fees/#{@group.id}", params: { mode: "none" }, headers: auth_headers(@owner)
    assert_response :forbidden
    assert_equal "organizer", @group.reload.wechat_refund_fee_mode

    # Nor through the group's own settings.
    patch "/api/v1/groups/#{@group.id}", params: { group: { wechat_refund_fee_mode: "none" } }, headers: auth_headers(@owner)
    assert_equal "organizer", @group.reload.wechat_refund_fee_mode
  end

  test "an admin lists the groups that take WeChat Pay and sets a rule" do
    get "/api/v1/admin/refund_fees", headers: auth_headers(@admin)
    assert_response :success
    row = json_response["data"].find { |g| g["id"] == @group.id }
    assert_equal "organizer", row["wechat_refund_fee_mode"]
    assert_equal 4, row["wechat_refund_fee_percent"]

    patch "/api/v1/admin/refund_fees/#{@group.id}", params: { mode: "buyer" }, headers: auth_headers(@admin)
    assert_response :success
    assert_equal "buyer", @group.reload.wechat_refund_fee_mode

    patch "/api/v1/admin/refund_fees/#{@group.id}", params: { mode: "free" }, headers: auth_headers(@admin)
    assert_response :unprocessable_entity
    assert_equal "buyer", @group.reload.wechat_refund_fee_mode

    other = create_group(owner: @owner)
    get "/api/v1/admin/refund_fees", params: { q: other.name }, headers: auth_headers(@admin)
    assert_equal [ other.id ], json_response["data"].map { |g| g["id"] }
  end

  test "changing the rule does not rewrite refunds already made" do
    assert_equal 5_000, refund(amount: 5_000)
    first = @item.refunds.sole
    assert_equal "organizer", first.fee_bearer

    patch "/api/v1/admin/refund_fees/#{@group.id}", params: { mode: "none" }, headers: auth_headers(@admin)
    assert_equal [ 200, "organizer" ], [ first.reload.fee_amount, first.fee_bearer ]
  end

  test "the rule travels with the group on an event, for the buyer and the organizer to read" do
    get "/api/v1/events/#{@event.id}"
    assert_response :success
    assert_equal "organizer", json_response.dig("group", "wechat_refund_fee_mode")
  end
end
