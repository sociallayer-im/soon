require "test_helper"

class TicketRefundRecoveryJobTest < ActiveSupport::TestCase
  setup do
    @owner = create_user
    @buyer = create_user
    group = create_group(owner: @owner)
    @event = create_event(group: group, owner: @owner)
    @ticket = create_ticket(event: @event, quantity: 0)
  end

  def paid_item(**attrs)
    participant = create_participant(event: @event, user: @buyer)
    TicketItem.create!({ ticket: @ticket, event: @event, participant: participant, user: @buyer,
      ticket_type: "event", status: "succeeded", amount: 1000, paid_at: 90.days.ago }.merge(attrs))
  end

  def empty_stripe_list
    Class.new { def auto_paging_each; end }.new
  end

  test "an unsent Stripe request is recovered on its original key even on an old payment" do
    setting = default_stripe_setting_for(@ticket)
    item = paid_item(payment_provider: "stripe", currency: "usd", txhash: "pi_old", stripe_setting_id: setting.id)
    refund = item.refunds.create!(requested_by: @buyer, amount: 1000, self_service: true,
      dispatch_recoverable: true, created_at: 2.days.ago)
    create = ->(account, payment_intent:, amount:, idempotency_key:, metadata:) do
      assert_equal setting, account
      assert_equal item.txhash, payment_intent
      assert_equal 1000, amount
      assert_equal "refund-#{refund.id}", idempotency_key
      assert_equal({ ticket_refund_id: refund.id }, metadata)
      OpenStruct.new(id: "re_recovered")
    end

    StripeGateway.stub(:list_refunds, empty_stripe_list) do
      StripeGateway.stub(:create_refund, create) { TicketRefundRecoveryJob.perform_now }
    end
    assert_equal "re_recovered", refund.reload.provider_ref
    assert_equal "pending", refund.status

    confirmed = [{ "id" => "re_recovered", "amount" => 1000, "currency" => "usd", "status" => "succeeded" }]
    confirmed.define_singleton_method(:auto_paging_each) { |&block| each(&block) }
    StripeGateway.stub(:list_refunds, confirmed) { TicketRefundRecoveryJob.perform_now }
    assert_equal "refunded", item.reload.status
    assert_equal "cancelled", item.participant.reload.status
  end

  test "Stripe recovery does not resend a request after the safe key reuse window" do
    setting = default_stripe_setting_for(@ticket)
    item = paid_item(payment_provider: "stripe", currency: "usd", txhash: "pi_old", stripe_setting_id: setting.id)
    refund = item.refunds.create!(requested_by: @owner, amount: 1000, dispatch_recoverable: true, created_at: 21.hours.ago, dispatch_started_at: 21.hours.ago)
    StripeGateway.stub(:list_refunds, empty_stripe_list) do
      StripeGateway.stub(:create_refund, ->(*) { flunk "unsafe repeat submission" }) { TicketRefundRecoveryJob.perform_now }
    end
    assert_equal "pending", refund.reload.status
  end

  test "an uncertain WeChat 5xx reserves the refund until a query confirms the original request" do
    setting = create_wechat_pay_setting
    item = paid_item(payment_provider: "wechat", currency: "cny", txhash: "wx_paid", wechat_pay_setting_id: setting.id)
    refund = item.refunds.create!(requested_by: @buyer, currency: "cny", amount: 1000, self_service: true,
      dispatch_recoverable: true, created_at: 6.minutes.ago)
    failure = ->(*) { raise WechatPayGateway::Error.new("server error", status: 500) }
    WechatPayGateway.stub(:create_refund, failure) do
      assert_equal :uncertain, Ticketing::RefundDispatch.new(refund).send_request
    end
    assert_equal "pending", refund.reload.status
    assert_equal "attending", item.participant.reload.status

    query = ->(account, id) do
      assert_equal setting, account
      assert_equal refund.id, id
      { "status" => "SUCCESS", "out_refund_no" => id, "amount" => { "refund" => 1000 } }
    end
    WechatPayGateway.stub(:query_refund, query) do
      WechatPayGateway.stub(:create_refund, ->(*) { flunk "already submitted" }) { TicketRefundRecoveryJob.perform_now }
    end
    assert_equal "succeeded", refund.reload.status
    assert_equal "refunded", item.reload.status
    assert_equal "cancelled", item.participant.reload.status
  end
end
