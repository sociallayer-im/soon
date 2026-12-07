# The reconciliation loop payments actually trust — webhooks only make it
# faster (design/PAYMENTS_PLAN.md §3.7). Every 5 minutes (GoodJob cron):
# each pending order past reserved_until is checked against Stripe FIRST (a
# payment may have landed while a webhook was lost), then confirmed or
# expired; inventory release stays exactly-once via released_at.
class TicketingSweeperJob < ApplicationJob
  queue_as :stripe

  def perform(event_id: nil)
    if event_id
      event = Event.find_by(id: event_id, status: "cancelling")
      reconcile_cancellation(event) if event
      return
    end

    Event.where(status: "cancelling").find_each do |event|
      reconcile_cancellation(event)
    rescue => e
      Rails.error.report(e, handled: true, context: { event_id: event.id })
    end

    TicketItem.where(status: "pending").where("reserved_until < ?", Time.current)
              .where.not(event_id: Event.where(status: "cancelling").select(:id)).find_each do |item|
      item.with_lock do
        next unless item.status == "pending" && item.reserved_until && item.reserved_until < Time.current
        next if item.event&.cancellation_started?

        sweep(item)
      end
    rescue => e
      Rails.error.report(e, handled: true, context: { ticket_item_id: item.id })
    end
  end

  private

  def reconcile_cancellation(event)
    event.ticket_items.where(status: "pending").find_each do |item|
      item.with_lock do
        next unless item.status == "pending" && item.event.cancellation_started?

        result = Ticketing::PaymentClosure.check(item)
        item.record_activity!("event_cancellation_payment_check", source: "sweeper", outcome: result.to_s)
        item.cancel(source: "sweeper", provider_closed: true) if result == :closed
      end
    end
    event.finish_cancellation!
  end

  def sweep(item)
    if %w[stripe wechat].include?(item.payment_provider) && PrivateTrackPaymentClosureJob.close_if_ineligible(item)
      return
    end

    return sweep_wechat(item) if item.payment_provider == "wechat"

    if item.payment_provider == "stripe" && item.provider_ref.present?
      setting = StripeSetting.find_by(id: item.stripe_setting_id)
      session = setting && StripeGateway.retrieve_checkout_session(setting, item.provider_ref)
      # Couldn't ASK Stripe (outage, invalid key) is not the same as "not
      # paid" — expiring here could kill an order whose money already landed.
      # Leave it for the next sweep and log; a permanently unreachable order
      # surfaces through these warnings rather than through a silent expiry.
      if session.nil?
        Rails.logger.warn("[ticketing_sweeper] cannot retrieve session #{item.provider_ref} for ticket_item #{item.id} (setting #{item.stripe_setting_id}) — skipping")
        return
      end
      if session.payment_status == "paid"
        item.confirm_payment!(txhash: session.payment_intent, source: "sweeper")
        return
      end
      # Still-open session (clock skew, extended session): give it one more
      # sweep interval rather than expiring a page someone may be paying on.
      if session.status != "expired"
        item.update!(reserved_until: 10.minutes.from_now)
        return
      end
    end

    # A crypto order whose transaction the buyer's browser reported is checked
    # on chain first, like Stripe and WeChat are with their provider: expiring
    # it while the transaction is still being mined left the organizer holding
    # money for an order that no longer existed, and the payment (bound to this
    # order's id) could never be claimed by a new one.
    if item.payment_provider == "evm" && item.provider_ref.present?
      case Ticketing::CryptoPaymentCheck.call(item)
      when :paid then return
      when :pending
        item.update!(reserved_until: 10.minutes.from_now)
        return
      end
    end

    # Free-with-reservation edge cases and crypto orders with nothing in
    # flight share the same expiry. Legacy pending rows with no reserved_until
    # are skipped by the query and left alone.
    item.timeout
  end

  # WeChat needs one step Stripe does not: the order has to be CLOSED. A
  # Checkout Session expires on its own, but a WeChat order stays payable
  # indefinitely — expiring ours without closing theirs is how you release the
  # seat and then receive the money for it anyway.
  def sweep_wechat(item)
    setting = WechatPaySetting.find_by(id: item.wechat_pay_setting_id)
    order = setting && WechatPayGateway.query_order(setting, item.id)

    # nil means we could not ask, which is not evidence of non-payment. Leave
    # it for the next sweep; a permanently unreachable order surfaces as a
    # repeated warning rather than as a silent expiry.
    if order.nil?
      Rails.logger.warn("[ticketing_sweeper] cannot query wechat order #{item.id} (merchant #{item.wechat_pay_setting_id}) — skipping")
      return
    end

    case order["trade_state"]
    when "SUCCESS"
      item.confirm_payment!(txhash: order["transaction_id"], source: "sweeper")
    when "USERPAYING"
      # The buyer is mid-payment (WeChat is awaiting their PIN). Expiring here
      # would release a seat that is about to be paid for.
      item.update!(reserved_until: 10.minutes.from_now)
    else
      # NOTPAY / CLOSED / REVOKED / PAYERROR — close first so it cannot be
      # paid after the seat goes back, THEN expire. Order matters: the reverse
      # leaves a window where the order is free and still payable.
      item.timeout if order["order_missing"] || order["trade_state"] == "CLOSED" ||
        WechatPayGateway.close_order(setting, item.id)
    end
  end
end
