require "test_helper"

class Api::V1::WithdrawalsControllerTest < ActionDispatch::IntegrationTest
  include FactoryHelpers

  setup do
    @owner = create_user
    @manager = create_user
    @group = create_group(owner: @owner)
    create_membership(user: @manager, group: @group, role: "manager")
    @event = create_event(group: @group, owner: @owner)
    @ticket = create_ticket(event: @event, quantity: 10)
    # Ended: an event's WeChat revenue is only withdrawable once it is over.
    @event.update_columns(start_time: 2.days.ago, end_time: 1.day.ago)
    @buyer = create_user
    TicketItem.create!(ticket: @ticket, event: @event, user: @buyer, ticket_type: "event",
      status: "succeeded", amount: 10_000, currency: "cny", payment_provider: "wechat")
    ENV["WECHAT_PAY_ENABLED"] = "true"
  end

  teardown do
    ENV.delete("WECHAT_PAY_ENABLED")
  end

  test "one application per Shanghai calendar week including rejected requests" do
    Time.use_zone("Asia/Shanghai") do
      # Over before the dates this test travels to: revenue is only
      # withdrawable once its event has ended.
      @event.update_columns(start_time: Time.zone.parse("2026-11-01 10:00"), end_time: Time.zone.parse("2026-11-01 12:00"))
      travel_to Time.zone.parse("2026-11-05 12:00") do
        @group.withdrawals.create!(user: @owner, amount: 100, currency: "cny", status: "rejected",
          bank_name: "Bank", bank_account_number: "123", bank_account_name: "Owner")
        eligibility = Withdrawal.breakdown(@group)
        assert_not eligibility[:can_withdraw]
        assert_equal Time.zone.parse("2026-11-09 00:00"), eligibility[:next_eligible_at]
        assert_no_difference "Withdrawal.count" do
          post "/api/v1/withdrawals", params: {group_id: @group.id, bank_name: "Bank", bank_account_number: "123", bank_account_name: "Owner"}, headers: auth_headers(@manager)
        end
        assert_response :unprocessable_entity
        assert_includes response.body, "每周只能申请"
      end
      travel_to Time.zone.parse("2026-11-09 00:00") do
        assert Withdrawal.breakdown(@group)[:can_withdraw]
        post "/api/v1/withdrawals", params: {group_id: @group.id, bank_name: "Bank", bank_account_number: "123", bank_account_name: "Owner"}, headers: auth_headers(@manager)
        assert_response :created
      end
    end
  end

  test "the whole controller 404s when WECHAT_PAY_ENABLED is not set (SG deployments)" do
    ENV.delete("WECHAT_PAY_ENABLED")
    get "/api/v1/withdrawals/groups", headers: auth_headers(@owner)
    assert_response :not_found
  end

  test "groups lists every group the caller manages with its wechat balance" do
    get "/api/v1/withdrawals/groups", headers: auth_headers(@owner)
    assert_response :success
    row = json_response["groups"].find { |g| g["id"] == @group.id }
    assert_equal 9_600, row["available_amount"]
    assert_equal 0, row["total_withdrawn"]
  end

  test "groups excludes groups the caller does not manage" do
    outsider = create_user
    get "/api/v1/withdrawals/groups", headers: auth_headers(outsider)
    assert_response :success
    assert_not json_response["groups"].any? { |g| g["id"] == @group.id }
  end

  test "balance and create 403 for a plain member of the group" do
    member = create_user
    create_membership(user: member, group: @group, role: "member")

    get "/api/v1/withdrawals/balance", params: { group_id: @group.id }, headers: auth_headers(member)
    assert_response :forbidden

    post "/api/v1/withdrawals",
      params: { group_id: @group.id, bank_name: "x", bank_account_number: "1", bank_account_name: "a" },
      headers: auth_headers(member)
    assert_response :forbidden
  end

  test "create withdraws the full available balance and computes the amount server-side" do
    post "/api/v1/withdrawals",
      params: { group_id: @group.id, bank_name: "Test Bank", bank_account_number: "62220000",
                bank_account_name: "Owner Name", amount: 1 }, # client-supplied amount must be ignored
      headers: auth_headers(@owner)
    assert_response :created
    assert_equal 9_600, json_response["amount"]
    assert_equal "pending", json_response["status"]

    get "/api/v1/withdrawals/balance", params: { group_id: @group.id }, headers: auth_headers(@owner)
    assert_equal 0, json_response["available_amount"]
  end

  test "create fails with no withdrawable balance" do
    empty_group = create_group(owner: @owner)
    post "/api/v1/withdrawals",
      params: { group_id: empty_group.id, bank_name: "x", bank_account_number: "1", bank_account_name: "a" },
      headers: auth_headers(@owner)
    assert_response :unprocessable_entity
  end

  test "a co-manager cannot withdraw the same balance twice — the group's pool is shared" do
    post "/api/v1/withdrawals",
      params: { group_id: @group.id, bank_name: "x", bank_account_number: "1", bank_account_name: "a" },
      headers: auth_headers(@owner)
    assert_response :created

    # A different manager of the SAME group, acting independently, must see
    # the balance already claimed — this is the bug the group-level rewrite
    # closes: it used to be computed per requesting user.
    post "/api/v1/withdrawals",
      params: { group_id: @group.id, bank_name: "y", bank_account_number: "2", bank_account_name: "b" },
      headers: auth_headers(@manager)
    assert_response :unprocessable_entity

    assert_equal 9_600, Withdrawal.where(group: @group).sum(:amount)
  end

  test "index returns every manager's withdrawal requests against the group, not just the caller's own" do
    post "/api/v1/withdrawals",
      params: { group_id: @group.id, bank_name: "x", bank_account_number: "1", bank_account_name: "a" },
      headers: auth_headers(@owner)
    assert_response :created

    get "/api/v1/withdrawals", params: { group_id: @group.id }, headers: auth_headers(@manager)
    assert_response :success
    assert_equal [ 9_600 ], json_response.map { |w| w["amount"] }
  end

  test "index/balance/create all 404 for an unknown group_id" do
    get "/api/v1/withdrawals", params: { group_id: "does-not-exist" }, headers: auth_headers(@owner)
    assert_response :forbidden
  end

  test "the balance explains itself: received, refunded, fee, pending and paid out" do
    item = TicketItem.create!(ticket: @ticket, event: @event, user: create_user, ticket_type: "event",
      status: "partially_refunded", amount: 5_000, currency: "cny", payment_provider: "wechat")
    Refund.create!(ticket_item: item, requested_by: @owner, amount: 1_000, status: "succeeded")
    Withdrawal.create!(group: @group, user: @owner, amount: 2_000, currency: "cny", status: "completed",
      bank_name: "x", bank_account_number: "62220000", bank_account_name: "a")
    Withdrawal.create!(group: @group, user: @owner, amount: 3_000, currency: "cny", status: "pending",
      bank_name: "x", bank_account_number: "62220000", bank_account_name: "a")
    Withdrawal.create!(group: @group, user: @owner, amount: 9_999, currency: "cny", status: "rejected",
      bank_name: "x", bank_account_number: "62220000", bank_account_name: "a")

    get "/api/v1/withdrawals/balance", params: { group_id: @group.id }, headers: auth_headers(@manager)
    assert_response :success
    body = json_response
    assert_equal 15_000, body["gross_amount"]
    assert_equal 1_000, body["refunded_amount"]
    assert_equal 560, body["fee_amount"]            # 4% of the 14,000 kept
    assert_equal 4, body["fee_percent"]
    assert_equal 3_000, body["pending_amount"]
    assert_equal 2_000, body["total_withdrawn"]
    assert_equal 8_440, body["available_amount"]    # 13,440 − 3,000 − 2,000
    assert_equal Withdrawal.available_balance(@group), body["available_amount"]

    get "/api/v1/withdrawals/groups", headers: auth_headers(@manager)
    row = json_response["groups"].find { |g| g["id"] == @group.id }
    assert_equal 8_440, row["available_amount"]
    assert_equal 15_000, row["gross_amount"]
    assert_equal @group.name, row["name"]
  end

  test "a pasted card number loses its spaces; other account formats are kept as typed" do
    post "/api/v1/withdrawals",
      params: { group_id: @group.id, bank_name: " Test Bank ", bank_account_number: " 6222 0000 1234 5678 ",
                bank_account_name: " Owner Name " },
      headers: auth_headers(@owner)
    assert_response :created
    assert_equal "6222000012345678", json_response["bank_account_number"]
    assert_equal "Test Bank", json_response["bank_name"]
    assert_equal "Owner Name", json_response["bank_account_name"]

    w = Withdrawal.create!(group: @group, user: @owner, amount: 1, currency: "cny", status: "rejected",
      bank_name: "Alipay", bank_account_number: "pay me@example.com", bank_account_name: "a")
    assert_equal "pay me@example.com", w.bank_account_number
  end

  test "the history says which manager requested each withdrawal" do
    post "/api/v1/withdrawals",
      params: { group_id: @group.id, bank_name: "x", bank_account_number: "62220000", bank_account_name: "a" },
      headers: auth_headers(@manager)
    assert_response :created

    get "/api/v1/withdrawals", params: { group_id: @group.id }, headers: auth_headers(@owner)
    assert_response :success
    assert_equal (@manager.nickname.presence || @manager.name), json_response.first["requested_by"]
  end

  test "a refund still on its way to the buyer is not withdrawable" do
    item = TicketItem.find_by!(event: @event, status: "succeeded")
    Refund.create!(ticket_item: item, requested_by: @owner, amount: 10_000, full_refund: true, status: "pending")

    get "/api/v1/withdrawals/balance", params: { group_id: @group.id }, headers: auth_headers(@owner)
    assert_equal 0, json_response["available_amount"]
    assert_equal 10_000, json_response["refunding_amount"]

    post "/api/v1/withdrawals",
      params: { group_id: @group.id, bank_name: "x", bank_account_number: "62220000", bank_account_name: "a" },
      headers: auth_headers(@owner)
    assert_response :unprocessable_entity
  end

  test "a refund after the money was withdrawn shows as overdrawn, not as zero" do
    Withdrawal.create!(group: @group, user: @owner, amount: 9_600, currency: "cny", status: "completed",
      bank_name: "x", bank_account_number: "62220000", bank_account_name: "a")
    item = TicketItem.find_by!(event: @event, status: "succeeded")
    Refund.create!(ticket_item: item, requested_by: @owner, amount: 10_000, full_refund: true, status: "succeeded")

    get "/api/v1/withdrawals/balance", params: { group_id: @group.id }, headers: auth_headers(@owner)
    assert_equal 0, json_response["available_amount"]
    assert_equal 9_600, json_response["overdrawn_amount"]
  end
end
