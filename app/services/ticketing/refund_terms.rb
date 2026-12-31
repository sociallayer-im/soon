module Ticketing
  # What a refund of part (or all) of an order pays the buyer, and what
  # service fee it keeps — by the group's WeChat refund-fee rule.
  #
  # Only WeChat Pay orders have one: that money is collected by the platform
  # and the fee is the platform's. A card or crypto payment never passes
  # through the platform, so there is no fee here to keep.
  #
  #   none       buyer gets the whole amount; the fee on it is waived
  #   organizer  buyer gets the whole amount; the group still owes the fee
  #   buyer      buyer gets the amount less the fee
  #
  # One override: when the ORGANIZER has cancelled the event, a "buyer" group
  # is treated as "organizer". The buyer did not choose to leave, so they are
  # made whole and the group carries the fee.
  class RefundTerms
    Terms = Struct.new(:payout, :fee, :bearer, :mode, keyword_init: true)

    def self.group_for(item)
      item.event&.group || item.group
    end

    def self.mode_for(item)
      return "none" unless item.payment_provider == "wechat"

      mode = group_for(item)&.wechat_refund_fee_mode.presence || "none"
      mode = "organizer" if mode == "buyer" && item.event&.cancellation_started?
      mode
    end

    # `covered` is the part of the order being refunded, in minor units.
    def self.for(item, covered:, remaining: item.amount.to_i)
      mode = mode_for(item)
      fee = mode == "none" ? 0 : covered - net_reduction(item, remaining, covered)
      Terms.new(payout: mode == "buyer" ? covered - fee : covered,
                fee: fee, bearer: fee.zero? ? nil : mode, mode: mode)
    end

    # Differences telescope, so splitting a refund cannot charge extra cents.
    def self.net_reduction(item, remaining, covered)
      rates = item.fee_rates
      return rates.net(covered) if item.legacy_fee_pool? || item.wechat_fee_bps.nil?
      rates.net(remaining) - rates.net(remaining - covered)
    end
  end
end
