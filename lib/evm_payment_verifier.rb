require "eth"

# Verifies an EVM on-chain payment against the receipt logs.
#
# Only PayHub payments are accepted: PayHub emits
# PaymentTrasnfered(from, to, token, amount, productId, itemId), and productId /
# itemId bind the transfer to one event and one order. A bare ERC-20
# Transfer(from, to, value) used to be accepted as a fallback, but it carries
# nothing that ties it to an order — any public transfer of the right token and
# amount to the organizer's wallet (including another buyer's PayHub payment,
# which emits one too) could be claimed for an attacker's pending order.
#
# productId / itemId are uint256 on chain while our ids are 13-char TSID
# strings, so ids are compared as integers via #uint_candidates (see there for
# the encodings accepted).
#
# Usage:
#   result = EvmPaymentVerifier.verify(
#     txhash:           "0xabc...",
#     chain:            "base",        # ethereum | op | arb | polygon | base
#     token_address:    "0x833...",
#     receiver_address: "0xA73...",
#     amount:           10_000_000,    # in smallest token units
#     product_id:       event.id,      # TSID string (or legacy numeric id)
#     item_id:          ticket_item.id # TSID string
#   )
#   result.success  # => true / false
#   result.error    # => nil or String
#
class EvmPaymentVerifier
  Result = Struct.new(:success, :error, keyword_init: true)

  CHAIN_RPC = begin
    key = ENV["ALCHEMY_API_KEY"]
    {
      "ethereum" => "https://eth-mainnet.g.alchemy.com/v2/#{key}",
      "optimism" => "https://opt-mainnet.g.alchemy.com/v2/#{key}",
      "arbitrum" => "https://arb-mainnet.g.alchemy.com/v2/#{key}",
      "polygon"  => "https://polygon-mainnet.g.alchemy.com/v2/#{key}",
      "base"     => "https://base-mainnet.g.alchemy.com/v2/#{key}",
      # legacy aliases stored in old ticket_item rows
      "op"       => "https://opt-mainnet.g.alchemy.com/v2/#{key}",
      "arb"      => "https://arb-mainnet.g.alchemy.com/v2/#{key}",
    }
  end.freeze

  # keccak256("PaymentTrasnfered(address,address,address,uint256,uint256,uint256)")
  # Note: "Trasnfered" is the spelling used in the deployed contract ABI.
  PAYHUB_TOPIC = ("0x" + Eth::Util.keccak256(
    "PaymentTrasnfered(address,address,address,uint256,uint256,uint256)"
  ).unpack1("H*")).freeze

  # The alphabet seastar-app's tsidToBigInt used before it was corrected. It is
  # not soon's TSID alphabet, and it silently skipped characters it didn't know
  # (i, l, o, u), so orders paid from a browser still running that build carry
  # this value on chain instead of the real one. Accepted alongside the correct
  # decoding so those payments still verify; drop it once that build is gone.
  LEGACY_FRONTEND_ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ".freeze

  def self.verify(txhash:, chain:, token_address:, receiver_address:, amount:, product_id:, item_id:)
    return Result.new(success: true, error: nil) if ENV["SKIP_TX_VERIFY"] == "true"

    rpc_url = CHAIN_RPC[chain.to_s]
    return Result.new(success: false, error: "unsupported chain: #{chain}") unless rpc_url

    client = build_client(rpc_url)
    raw    = client.eth_get_transaction_receipt(txhash)
    receipt = raw&.dig("result")

    return Result.new(success: false, error: "transaction not found") unless receipt
    return Result.new(success: false, error: "transaction reverted")  unless receipt["status"] == "0x1"

    logs = Array(receipt["logs"])

    if match_payhub_log?(logs, token_address, receiver_address, amount, product_id, item_id)
      return Result.new(success: true, error: nil)
    end

    Result.new(success: false, error: "no matching payment log found in tx #{txhash}")
  rescue => e
    Rails.logger.error("[EvmPaymentVerifier] #{e.class}: #{e.message}")
    Result.new(success: false, error: "rpc error: #{e.message}")
  end

  # ── private ──────────────────────────────────────────────────────────────

  def self.build_client(rpc_url)
    Eth::Client.create(rpc_url)
  end
  private_class_method :build_client

  def self.match_payhub_log?(logs, token_address, receiver_address, amount, product_id, item_id)
    logs.any? do |log|
      next unless log["topics"]&.first&.downcase == PAYHUB_TOPIC.downcase

      decoded = decode_payhub_data(log["data"])
      next unless decoded

      decoded[:to].downcase           == receiver_address.downcase &&
        decoded[:token].downcase      == token_address.downcase    &&
        decoded[:amount]              >= amount.to_i               &&
        uint_candidates(product_id).include?(decoded[:product_id]) &&
        uint_candidates(item_id).include?(decoded[:item_id])
    end
  end
  private_class_method :match_payhub_log?

  # The integers an id may appear as in a PayHub log: the real TSID value, the
  # legacy frontend encoding (LEGACY_FRONTEND_ALPHABET), and for ids migrated
  # from the old numeric scheme, the number itself.
  def self.uint_candidates(id)
    str = id.to_s
    candidates = []
    candidates << str.to_i if str.match?(/\A\d+\z/)
    begin
      candidates << tsid_decoder.decode(str)
    rescue ArgumentError
      # not a TSID
    end
    legacy = str.upcase.each_char.reduce(0) do |acc, ch|
      idx = LEGACY_FRONTEND_ALPHABET.index(ch)
      idx ? acc * 32 + idx : acc
    end
    candidates << legacy if legacy.positive?
    candidates.uniq
  end

  def self.tsid_decoder
    @tsid_decoder ||= Tsid::Generator.new(0)
  end
  private_class_method :tsid_decoder

  # Decodes the PayHub event data field.
  # All 6 params are non-indexed, packed as 6 × 32-byte ABI words:
  #   [from: address][to: address][token: address][amount: uint256][productId: uint256][itemId: uint256]
  def self.decode_payhub_data(hex_data)
    hex = hex_data.to_s.delete_prefix("0x")
    return nil if hex.length < 384  # 6 × 64 hex chars

    {
      from:       normalize_address_from_word(hex[0, 64]),
      to:         normalize_address_from_word(hex[64, 64]),
      token:      normalize_address_from_word(hex[128, 64]),
      amount:     hex[192, 64].to_i(16),
      product_id: hex[256, 64].to_i(16),
      item_id:    hex[320, 64].to_i(16),
    }
  end
  private_class_method :decode_payhub_data

  # Extracts the 20-byte address from a 32-byte ABI word (64 hex chars, left-padded).
  def self.normalize_address_from_word(word64)
    "0x" + word64.last(40)
  end
  private_class_method :normalize_address_from_word
end
