module Ticketing
  # What the chain says about a crypto order, for the paths that have to decide
  # without the buyer present: the sweeper (before expiring an order) and event
  # cancellation (before closing one).
  #
  # Stripe and WeChat have a provider to ask; a crypto order only has the
  # transaction the buyer's browser reported when it was broadcast
  # (TicketsController#report_crypto_tx, kept in provider_ref). Without one, no
  # payment is in flight that we know of.
  #
  #   :paid     the reported transaction verifies; the order is confirmed
  #   :pending  it exists but is not mined yet, or the node could not be asked
  #   :none     nothing reported, or the transaction is gone / does not match
  class CryptoPaymentCheck
    # How long after ordering an unmined transaction keeps the seat. A stuck
    # transaction is the buyer's to speed up or cancel; this bounds how long it
    # can hold inventory.
    MAX_WAIT = 2.hours

    def self.call(item, record_payment: true)
      new(item).call(record_payment: record_payment)
    end

    def initialize(item)
      @item = item
    end

    def call(record_payment:)
      txhash = @item.provider_ref
      return :none if txhash.blank?

      method = @item.payment_method
      return :none unless method

      result = EvmPaymentVerifier.verify(
        txhash: txhash, chain: @item.chain,
        token_address: method.token_address_for_chain(@item.chain),
        receiver_address: method.receiver_address, amount: @item.amount,
        product_id: @item.event_id, item_id: @item.id
      )
      if result.success
        # One transaction pays for one order (the same guard verify_payment has).
        return :none if TicketItem.where(txhash: txhash).where.not(id: @item.id).exists?

        confirm!(txhash) if record_payment
        return :paid
      end

      case result.error
      when EvmPaymentVerifier::NOT_FOUND
        # Unmined, or never existed. nil = the node could not be asked.
        return :none if EvmPaymentVerifier.known_transaction?(txhash: txhash, chain: @item.chain) == false
      when /\Arpc error/
        # Could not ask is not evidence of non-payment.
      else
        return :none # reverted, or does not pay this order
      end

      within_wait? ? :pending : :none
    end

    private

    def within_wait?
      @item.created_at > MAX_WAIT.ago
    end

    # provider_ref held the hash while it was unconfirmed; txhash is the column
    # every paid crypto order carries, and its unique index is what stops one
    # transaction from paying for two orders.
    def confirm!(txhash)
      @item.update!(provider_ref: nil)
      @item.confirm_payment!(txhash: txhash, source: "sweeper")
    end
  end
end
