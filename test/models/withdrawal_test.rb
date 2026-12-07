require "test_helper"

class WithdrawalTest < ActiveSupport::TestCase
  include FactoryHelpers

  setup do
    @owner = create_user
    @group = create_group(owner: @owner)
    @event = create_event(group: @group, owner: @owner)
    @ticket = create_ticket(event: @event, quantity: 10)
    # Ended: an event's WeChat revenue is only withdrawable once it is over.
    @event.update_columns(start_time: 2.days.ago, end_time: 1.day.ago)
    @buyer = create_user
  end

  def build_item(status: "succeeded", amount: 10_000, **attrs)
    TicketItem.create!({
      ticket: @ticket, event: @event, user: @buyer, ticket_type: "event",
      status: status, amount: amount, currency: "cny", payment_provider: "wechat"
    }.merge(attrs))
  end

  def create_withdrawal(group:, user:, status: "pending", amount: 100, **attrs)
    Withdrawal.create!({
      group: group, user: user, amount: amount, currency: "cny", status: status,
      bank_name: "x", bank_account_number: "1", bank_account_name: "a"
    }.merge(attrs))
  end

  test "available_balance is 96% of gross wechat revenue for the group" do
    build_item(amount: 10_000)
    assert_equal 9_600, Withdrawal.available_balance(@group)
  end

  test "available_balance nets out succeeded refunds, not just full-refunded orders" do
    item = build_item(status: "partially_refunded", amount: 10_000)
    Refund.create!(ticket_item: item, requested_by: @owner, amount: 4_000, status: "succeeded")

    # net = 10_000 - 4_000 = 6_000; 96% of that = 5_760 — NOT 96% of the
    # original 10_000 (9_600), which would hand out money already refunded.
    assert_equal 5_760, Withdrawal.available_balance(@group)
  end

  # Was "does not reduce the balance yet". A pending refund has already been
  # sent to WeChat and leaves the merchant account within minutes, so in that
  # window a manager could refund an order and withdraw the same money. It is
  # held back while pending and released again if the refund fails.
  test "a pending refund is held back until it settles or fails" do
    item = build_item(status: "partially_refunded", amount: 10_000)
    refund = Refund.create!(ticket_item: item, requested_by: @owner, amount: 4_000, status: "pending")

    assert_equal 5_760, Withdrawal.available_balance(@group)

    refund.update_columns(status: "failed")
    assert_equal 9_600, Withdrawal.available_balance(@group)
  end

  test "fully refunded orders contribute nothing" do
    build_item(status: "refunded", amount: 10_000)
    assert_equal 0, Withdrawal.available_balance(@group)
  end

  test "non-wechat revenue is excluded" do
    build_item(payment_provider: "stripe", amount: 10_000)
    assert_equal 0, Withdrawal.available_balance(@group)
  end

  test "revenue from a different group is excluded" do
    build_item(amount: 10_000)
    other_group = create_group(owner: create_user)
    assert_equal 0, Withdrawal.available_balance(other_group)
  end

  test "already-requested (pending) withdrawals reduce the available balance" do
    build_item(amount: 10_000)
    create_withdrawal(group: @group, user: @owner, amount: 5_000, status: "pending")

    assert_equal 4_600, Withdrawal.available_balance(@group)
  end

  test "a rejected withdrawal frees the balance back up" do
    build_item(amount: 10_000)
    create_withdrawal(group: @group, user: @owner, amount: 9_600, status: "rejected")

    assert_equal 9_600, Withdrawal.available_balance(@group)
  end

  test "total_withdrawn only counts completed withdrawals" do
    create_withdrawal(group: @group, user: @owner, amount: 1_000, status: "pending")
    create_withdrawal(group: @group, user: @owner, amount: 2_000, status: "completed")
    create_withdrawal(group: @group, user: @owner, amount: 3_000, status: "rejected")

    assert_equal 2_000, Withdrawal.total_withdrawn(@group)
  end

  test "a group-ticket order (group_id set directly) is still counted once" do
    item = build_item(ticket_type: "group", group_id: @group.id)
    assert_equal 9_600, Withdrawal.available_balance(@group)
    assert_equal [ item.id ], Withdrawal.wechat_orders(@group, statuses: %w[succeeded]).pluck(:id)
  end

  test "the group's balance is shared across its managers — one manager's withdrawal reduces it for all" do
    manager = create_user
    create_membership(user: manager, group: @group, role: "manager")
    build_item(amount: 10_000)

    assert_equal 9_600, Withdrawal.available_balance(@group)
    create_withdrawal(group: @group, user: @owner, amount: Withdrawal.available_balance(@group))

    # The co-manager's view of the SAME group's balance reflects the
    # owner's withdrawal — balance is a property of the group, not of
    # whichever manager is asking.
    assert_equal 0, Withdrawal.available_balance(@group)
    assert Withdrawal.may_manage?(manager, @group)
  end

  test "may_manage? is false for a plain member" do
    member = create_user
    create_membership(user: member, group: @group, role: "member")
    assert_not Withdrawal.may_manage?(member, @group)
  end

  # ---------------------------------------------------------------- the hold

  test "revenue for an event that has not ended is held, not withdrawable" do
    build_item(amount: 10_000)
    upcoming = create_event(group: @group, owner: @owner)
    upcoming_ticket = create_ticket(event: upcoming, quantity: 10)
    TicketItem.create!(ticket: upcoming_ticket, event: upcoming, user: @buyer, ticket_type: "event",
      status: "succeeded", amount: 5_000, currency: "cny", payment_provider: "wechat")

    summary = Withdrawal.breakdown(@group)
    assert_equal 15_000, summary[:gross_amount]
    assert_equal 9_600, summary[:available_amount]
    assert_equal 4_800, summary[:held_amount]

    travel_to upcoming.end_time + 1.minute do
      summary = Withdrawal.breakdown(@group)
      assert_equal 14_400, summary[:available_amount]
      assert_equal 0, summary[:held_amount]
    end
  end

  test "an order with no event is held for a week after it was paid" do
    build_item(ticket_type: "group", event: nil, group_id: @group.id, paid_at: 2.days.ago)
    assert_equal 0, Withdrawal.available_balance(@group)
    assert_equal 9_600, Withdrawal.breakdown(@group)[:held_amount]

    travel 6.days do
      assert_equal 9_600, Withdrawal.available_balance(@group)
    end
  end

  # ------------------------------------------------------- fees on refunds

  test "organizer mode: the buyer is repaid in full and the group still owes the fee" do
    item = build_item(status: "refunded", amount: 10_000)
    Refund.create!(ticket_item: item, requested_by: @owner, amount: 10_000, status: "succeeded",
      fee_amount: 400, fee_bearer: "organizer")
    build_item(amount: 10_000)

    summary = Withdrawal.breakdown(@group)
    assert_equal 400, summary[:refund_fee_amount]
    assert_equal 9_200, summary[:available_amount], "9,600 from the kept order, less the 400 owed on the refunded one"
  end

  test "organizer mode with nothing else to take it from shows as overdrawn" do
    item = build_item(status: "refunded", amount: 10_000)
    Refund.create!(ticket_item: item, requested_by: @owner, amount: 10_000, status: "succeeded",
      fee_amount: 400, fee_bearer: "organizer")

    summary = Withdrawal.breakdown(@group)
    assert_equal 0, summary[:available_amount]
    assert_equal 400, summary[:overdrawn_amount]
    assert_equal(-400, Withdrawal.unclaimed_funds(@group))
  end

  test "buyer mode: the buyer is repaid less the fee and the group is left exactly even" do
    item = build_item(status: "refunded", amount: 10_000)
    refund = Refund.create!(ticket_item: item, requested_by: @owner, amount: 9_600, status: "succeeded",
      fee_amount: 400, fee_bearer: "buyer")
    assert_equal 10_000, refund.covered_amount

    summary = Withdrawal.breakdown(@group)
    assert_equal 0, summary[:available_amount]
    assert_equal 0, summary[:overdrawn_amount]
    assert_equal 0, Withdrawal.unclaimed_funds(@group)
  end

  test "buyer mode on a partial refund: the kept part is charged the usual fee, the withheld part is the platform's" do
    item = build_item(status: "partially_refunded", amount: 10_000)
    # Half the order refunded: buyer sent 4,800, 200 withheld.
    Refund.create!(ticket_item: item, requested_by: @owner, amount: 4_800, status: "succeeded",
      fee_amount: 200, fee_bearer: "buyer")

    summary = Withdrawal.breakdown(@group)
    assert_equal 4_800, summary[:available_amount], "96% of the 5,000 that was kept"
    assert_equal 400, summary[:fee_amount], "200 on the kept half + 200 withheld from the buyer"
    assert_equal summary[:gross_amount] - summary[:refunded_amount] - summary[:fee_amount] - summary[:refund_fee_amount],
      summary[:available_amount], "the rows a manager is shown add up"
  end

  test "a refund that kept no fee behaves exactly as before the modes existed" do
    item = build_item(status: "partially_refunded", amount: 10_000)
    Refund.create!(ticket_item: item, requested_by: @owner, amount: 4_000, status: "succeeded")
    assert_equal 5_760, Withdrawal.available_balance(@group)
  end
end
