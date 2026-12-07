class PaymentMethod < ApplicationRecord
  SUPPORTED_CHAINS = %w[ethereum optimism arbitrum polygon base stripe wechat].freeze

  # The rails whose `price` is an integer of a fiat minor unit (cents, 分)
  # rather than a token amount scaled by the token's decimals. Every place
  # that has to tell "is this money or is this a token" keys off this set —
  # most importantly Coupon's fixed-amount scaling, which multiplies by 10000
  # for token amounts and would otherwise turn a ¥1 coupon into ¥10,000.
  FIAT_CHAINS = %w[stripe wechat].freeze

  CURRENCIES = %w[usd cny].freeze

  # Each fiat rail settles in exactly one currency: Stripe here is the SG
  # deployment (USD); WeChat Pay, when it lands, is domestic CNY only.
  #
  # The currency is nonetheless a stored column rather than something derived
  # on read, because ticket_items and refunds have to remember what was
  # actually charged — an order taken in USD stays a USD order even if the
  # rail's default later changes — and because relaxing this map (Stripe
  # presentment in CNY, say) then costs a data change instead of a migration.
  RAIL_CURRENCY = { "stripe" => "usd", "wechat" => "cny" }.freeze

  # Product floor for card payments (cents). Stripe's own hard minimum is 50¢;
  # $4 is deliberate — smaller charges are mostly eaten by the $0.30 + 2.9% fee.
  # The same constant gates ticket creation (here) and the after-coupon amount
  # at checkout (TicketsController) — see design/PAYMENTS_PLAN.md decision #8/#9.
  STRIPE_MIN_CENTS = 400

  # Per-rail floor, in that rail's minor unit. It is a map rather than one
  # constant because the reason for the $4 card floor is Stripe's fixed $0.30
  # per charge — a rail without a fixed fee has no such reason, and copying
  # 400 across would silently ban every small ticket on it.
  # WeChat Pay charges ≈0.6% and no fixed fee, and accepts amounts down to 1分,
  # so it gets the real floor rather than an inherited $4 that would ban every
  # ticket under ¥4 for a reason that does not apply to it
  # (design/WECHAT_INTEGRATION.md §2.5).
  MIN_PRICE = { "stripe" => STRIPE_MIN_CENTS, "wechat" => 1 }.freeze

  # The stablecoin contracts buyers pay with, per chain — the same table
  # seastar-app's src/utils/payment_setting.ts offers organizers. The ticket
  # form only ever sent a token NAME, so a method saved from it had no token
  # address at all and could not be paid; the address is resolved from here.
  # "op"/"arb" are legacy chain names still on old rows.
  TOKEN_ADDRESSES = {
    "ethereum" => { "USDT" => "0xdAC17F958D2ee523a2206206994597C13D831ec7", "USDC" => "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48" },
    "polygon"  => { "USDT" => "0xc2132D05D31c914a87C6611C10748AEb04B58e8F", "USDC" => "0x2791Bca1f2de4661ED88A30C99A7a9449Aa84174" },
    "optimism" => { "USDT" => "0x94b008aa00579c1307b0ef2c499ad98a8ce58e58", "USDC" => "0x0b2C639c533813f4Aa9D7837CAf62653d097Ff85" },
    # USDC here is Circle's native token, not the bridged USDC.e.
    "arbitrum" => { "USDT" => "0xFd086bC7CD5C481DCC9C85ebE478A1C0b69FCbb9", "USDC" => "0xaf88d065e77c8cC2239327C5EDb3A432268e5831" },
    "base"     => { "USDC" => "0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913" }
  }.tap { |t| t["op"] = t["optimism"]; t["arb"] = t["arbitrum"] }.freeze

  EVM_ADDRESS = /\A0x\h{40}\z/

  belongs_to :item, polymorphic: true, optional: true
  # Which of the event owner's Stripe keys this method charges to (nil for
  # crypto methods and for stripe methods created before stripe_settings).
  belongs_to :stripe_setting, optional: true
  # Which merchant collects this method's WeChat payments. Not organizer-chosen
  # — there is one platform merchant — but stored per method so an order's
  # snapshot is a fact about the order, not a lookup of current config.
  belongs_to :wechat_pay_setting, optional: true

  before_validation :assign_currency
  before_validation :assign_wechat_pay_setting

  validates :item_type, inclusion: { in: %w(Ticket User) }
  validates :chain, inclusion: { in: SUPPORTED_CHAINS }, allow_blank: true
  validate :chains_must_be_supported
  validates :currency, inclusion: { in: CURRENCIES }, allow_blank: true
  validate :currency_matches_rail
  # Guarded so pre-existing rows saved for unrelated reasons don't suddenly
  # fail validation — only new methods and price changes are held to the floor.
  validate :price_meets_rail_minimum, if: -> { new_record? || will_save_change_to_price? }
  # A card method with no key cannot be charged at all — the buyer would only
  # find out at checkout, which PAYMENTS_PLAN decision #5 rules out. Applies
  # to every save, including edits of keyless sails-era rows: those were
  # never chargeable (Stripe was non-functional before this work), so the
  # organizer picking a key is the repair, not a regression.
  validate :stripe_method_has_a_key
  validate :wechat_method_has_a_setting
  # Crypto checks the frontend used to be the only one making. Held to new
  # methods and to the fields being changed, so a legacy row is not locked
  # out of an unrelated edit.
  validate :crypto_receiver_is_an_address, if: -> { crypto_method? && (new_record? || will_save_change_to_receiver_address?) }
  validate :crypto_chains_are_payable,
    if: -> { crypto_method? && (new_record? || will_save_change_to_chain? || will_save_change_to_chains? || will_save_change_to_token_name?) }

  enum :kind, { crypto: "crypto", fiat: "fiat", credit: "credit" }

  # The token contract a buyer pays on `chain_name`. An explicit per-chain
  # address wins; a single-chain method's own token_address next (legacy rows
  # set it for their one chain); then the standard contract for token_name.
  # A multi-chain method's token_address belongs to one chain only, so it is
  # the last resort there rather than the first.
  def token_address_for_chain(chain_name)
    chain = chain_name.to_s
    chain_token_addresses&.dig(chain).presence ||
      (token_address.presence if effective_chains.size <= 1) ||
      TOKEN_ADDRESSES.dig(chain, token_name.to_s.upcase) ||
      token_address.presence
  end

  # token_address_for_chain for every chain the method lists — what the buyer's
  # wallet needs, sent so it never has to guess.
  def resolved_chain_token_addresses
    return chain_token_addresses unless crypto_method?

    effective_chains.index_with { |c| token_address_for_chain(c) }.compact
  end

  def crypto_method? = !fiat? && kind != "credit"

  def effective_chains
    chains.present? ? chains : [chain].compact
  end

  # The fiat rail this method charges on, or nil for a crypto method. Single
  # value by construction: a fiat chain is always its own payment method
  # (a card price in cents can't share a row with a token price), so the
  # multi-chain `chains` array only ever holds crypto entries.
  def fiat_chain
    (effective_chains & FIAT_CHAINS).first
  end

  def fiat? = fiat_chain.present?

  private

  def crypto_receiver_is_an_address
    return if receiver_address.to_s.strip.match?(EVM_ADDRESS)

    errors.add(:receiver_address, "must be a 0x wallet address")
  end

  def crypto_chains_are_payable
    if effective_chains.empty?
      errors.add(:chains, "must include at least one chain")
      return
    end
    missing = effective_chains.reject { |c| token_address_for_chain(c).present? }
    return if missing.empty?

    errors.add(:token_name, "#{token_name.presence || '(none)'} is not available on #{missing.join(', ')}")
  end

  # Fills the rail's only currency so callers never have to send it, while
  # still allowing an explicit value that #currency_matches_rail then checks.
  # Also repairs rows created before the column was used.
  def assign_currency
    rail = fiat_chain
    self.currency = RAIL_CURRENCY[rail] if rail && currency.blank?
  end

  # Unlike Stripe, nothing asks the organizer which merchant collects: CN has
  # exactly one. Resolving it here (rather than in the controller) means every
  # creation path gets it, including the group-ticket and recurring ones.
  def assign_wechat_pay_setting
    return unless fiat_chain == "wechat"
    return if wechat_pay_setting_id.present?

    self.wechat_pay_setting_id = WechatPaySetting.platform_default&.id
  end

  def chains_must_be_supported
    invalid = Array(chains) - SUPPORTED_CHAINS
    errors.add(:chains, "contains unsupported chains: #{invalid.join(', ')}") if invalid.any?
  end

  def currency_matches_rail
    rail = fiat_chain
    if rail.nil?
      # A crypto price is denominated in its token, whose name lives in
      # token_name; a fiat currency here would describe the amount wrongly and
      # would make Coupon's scaling look settled when it isn't.
      errors.add(:currency, "does not apply to crypto payment methods") if currency.present?
      return
    end

    expected = RAIL_CURRENCY[rail]
    return if currency == expected

    errors.add(:currency, "must be #{expected.upcase} for #{rail} payments")
  end

  def stripe_method_has_a_key
    return unless effective_chains.include?("stripe")
    return if stripe_setting_id.present?

    errors.add(:stripe_setting_id, "is required for card payments — pick which Stripe key collects the money")
  end

  # Same reasoning as the Stripe key check: an uncollectable method must fail
  # for the organizer at creation, not for a buyer at checkout. Reached only
  # when no merchant is installed at all — assign_wechat_pay_setting fills it
  # otherwise.
  def wechat_method_has_a_setting
    return unless effective_chains.include?("wechat")
    return if wechat_pay_setting_id.present?

    errors.add(:wechat_pay_setting_id,
      "is required for WeChat payments — no WeChat Pay merchant is configured on this deployment")
  end

  def price_meets_rail_minimum
    rail = fiat_chain
    unless rail
      # A crypto price of 0 sells the ticket for nothing while it is shown as
      # paid; a free ticket is one with no payment method.
      errors.add(:price, "must be greater than 0") if crypto_method? && price.to_i <= 0
      return
    end
    minimum = MIN_PRICE.fetch(rail)
    return if price.to_i >= minimum

    errors.add(:price, minimum_error_message(rail, minimum))
  end

  def minimum_error_message(rail, minimum)
    if rail == "stripe"
      "must be at least $#{minimum / 100} (#{minimum} cents) for card payments — use a crypto payment method for smaller amounts"
    else
      "must be at least #{minimum} (minor units) for #{rail} payments"
    end
  end
end
