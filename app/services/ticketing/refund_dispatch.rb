module Ticketing
  class RefundDispatch
    # Stripe retains idempotency keys for at least 24 hours. Leave a margin
    # and query indefinitely, but never blindly resend after the safe window.
    RESEND_WINDOW = 20.hours

    attr_reader :refund, :item, :setting

    def self.setting_for(item)
      if item.payment_provider == "wechat"
        WechatPaySetting.find_by(id: item.wechat_pay_setting_id)
      else
        StripeSetting.find_by(id: item.stripe_setting_id)
      end
    end

    def initialize(refund)
      @refund = refund
      @item = refund.ticket_item
      @setting = self.class.setting_for(item)
    end

    def send_request
      return unless setting

      first_attempt = item.with_lock do
        refund.reload
        next unless refund.status == "pending" && refund.provider_ref.blank?
        if refund.dispatch_started_at
          next false if @recovering && refund.dispatch_started_at > RESEND_WINDOW.ago

          next
        end

        refund.update!(dispatch_started_at: Time.current)
        true
      end
      return if first_attempt.nil?

      stripe_result = nil
      reference = if item.payment_provider == "wechat"
        WechatPayGateway.create_refund(setting, item, refund)["refund_id"]
      else
        stripe_result = StripeGateway.create_refund(setting, payment_intent: item.txhash, amount: refund.amount,
          idempotency_key: "refund-#{refund.id}", metadata: { ticket_refund_id: refund.id })
        stripe_result.id
      end
      return :uncertain if reference.blank?

      item.with_lock do
        refund.reload
        refund.update!(provider_ref: reference) if refund.status == "pending" && refund.provider_ref.blank?
      end
      if stripe_result
        refund.apply_stripe_result!(stripe_result, source: "api")
        return :failed if refund.reload.status == "failed"
      end
      :submitted
    rescue Stripe::StripeError, WechatPayGateway::Error => e
      if ambiguous?(e)
        Rails.logger.warn("[ticket_refund] awaiting confirmation for #{refund.id}: #{e.class}")
        return :uncertain
      end

      # A reconciliation resend can follow an earlier ambiguous attempt.
      # If this call cannot confirm success, keep that attempt reserved.
      raise unless first_attempt

      refund.mark_provider_failure!(e.message, source: "api")
      :failed
    end

    def recover
      return unless setting && refund.reload.status == "pending"

      @recovering = true
      result = item.payment_provider == "wechat" ? recover_wechat : recover_stripe
      send_request if result == :missing
    end

    private

    def ambiguous?(error)
      error.is_a?(Stripe::APIConnectionError) || error.is_a?(Stripe::APIError) ||
        error.is_a?(Stripe::IdempotencyError) || error.is_a?(WechatPayGateway::Unreachable) ||
        (error.is_a?(WechatPayGateway::Error) && error.status.to_i >= 500)
    end

    def recover_stripe
      refunds = StripeGateway.list_refunds(setting, payment_intent: item.txhash)
      refunds.auto_paging_each do |result|
        next unless result["id"] == refund.provider_ref ||
          result["metadata"]&.[]("ticket_refund_id") == refund.id

        refund.apply_stripe_result!(result, source: "reconciliation")
        return :found
      end
      :missing
    end

    def recover_wechat
      result = WechatPayGateway.query_refund(setting, refund.id)
      return :missing if result["missing"]

      return :found unless result["out_refund_no"] == refund.id &&
        result.dig("amount", "refund").to_i == refund.amount

      case result["status"]
      when "SUCCESS"
        item.apply_refund_success!(refund, source: "reconciliation")
      when "CLOSED"
        refund.mark_provider_failure!("WeChat closed the refund", source: "reconciliation")
      end
      :found
    end
  end
end
