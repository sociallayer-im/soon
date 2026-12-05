require "test_helper"

# Only the RPC client is stubbed; receipts are built the way PayHub emits them.
class EvmPaymentVerifierTest < ActiveSupport::TestCase
  TOKEN    = "0x833589fcd6edb6e08f4c7c32d4f71b54bda02913".freeze
  RECEIVER = "0xa73000000000000000000000000000000000000a".freeze
  PAYER    = "0x1111111111111111111111111111111111111111".freeze
  EVENT_ID = "3n3pxh2exo3x2".freeze
  ITEM_ID  = "3n3q2a7ulb4i5".freeze

  def word(value) = value.to_s(16).rjust(64, "0")
  def addr_word(address) = address.delete_prefix("0x").rjust(64, "0")
  def tsid_int(id) = Tsid::Generator.new(0).decode(id)

  def legacy_int(id)
    id.upcase.each_char.reduce(0) do |acc, ch|
      idx = EvmPaymentVerifier::LEGACY_FRONTEND_ALPHABET.index(ch)
      idx ? acc * 32 + idx : acc
    end
  end

  PAYHUB = "0xA73405D59e136f574a2FD690079B240f6fbff0a8".freeze

  def payhub_log(product:, item:, amount: 10_000_000, to: RECEIVER, emitter: PAYHUB)
    data = addr_word(PAYER) + addr_word(to) + addr_word(TOKEN) + word(amount) + word(product) + word(item)
    { "address" => emitter, "topics" => [EvmPaymentVerifier::PAYHUB_TOPIC], "data" => "0x#{data}" }
  end

  def transfer_log(amount: 10_000_000)
    topic = "0x" + Eth::Util.keccak256("Transfer(address,address,uint256)").unpack1("H*")
    { "address" => TOKEN, "topics" => [topic, "0x" + addr_word(PAYER), "0x" + addr_word(RECEIVER)], "data" => "0x" + word(amount) }
  end

  def verify_with(logs, item_id: ITEM_ID)
    client = Object.new
    client.define_singleton_method(:eth_get_transaction_receipt) { |_| { "result" => { "status" => "0x1", "logs" => logs } } }
    EvmPaymentVerifier.stub(:build_client, client) do
      EvmPaymentVerifier.verify(txhash: "0xabc", chain: "base", token_address: TOKEN, receiver_address: RECEIVER,
        amount: 10_000_000, product_id: EVENT_ID, item_id: item_id)
    end
  end

  test "accepts a PayHub payment carrying the order's real TSID values" do
    assert verify_with([payhub_log(product: tsid_int(EVENT_ID), item: tsid_int(ITEM_ID))]).success
  end

  test "accepts the encoding older frontend builds put on chain" do
    assert verify_with([payhub_log(product: legacy_int(EVENT_ID), item: legacy_int(ITEM_ID))]).success
  end

  test "rejects a PayHub payment made for a different order" do
    other = "3n3q2a7ulb4i6"
    result = verify_with([payhub_log(product: tsid_int(EVENT_ID), item: tsid_int(other))])
    assert_not result.success
  end

  test "rejects a bare ERC-20 transfer that is not bound to the order" do
    # This is what let anyone claim another buyer's payment to the same wallet.
    assert_not verify_with([transfer_log]).success
  end

  test "rejects an underpayment or a payment to someone else" do
    assert_not verify_with([payhub_log(product: tsid_int(EVENT_ID), item: tsid_int(ITEM_ID), amount: 9_999_999)]).success
    assert_not verify_with([payhub_log(product: tsid_int(EVENT_ID), item: tsid_int(ITEM_ID), to: PAYER)]).success
  end

  test "rejects a byte-identical log emitted by any contract other than PayHub" do
    # All six fields are non-indexed data, so anyone can deploy a contract that
    # emits this exact log without moving a token.
    forged = payhub_log(product: tsid_int(EVENT_ID), item: tsid_int(ITEM_ID),
      emitter: "0x000000000000000000000000000000000000dead")
    assert_not verify_with([forged]).success
  end

  test "rejects a method with no token address instead of matching an empty one" do
    client = Object.new
    client.define_singleton_method(:eth_get_transaction_receipt) { |_| raise "must not be called" }
    result = EvmPaymentVerifier.stub(:build_client, client) do
      EvmPaymentVerifier.verify(txhash: "0xabc", chain: "base", token_address: nil, receiver_address: RECEIVER,
        amount: 1, product_id: EVENT_ID, item_id: ITEM_ID)
    end
    assert_not result.success
  end

  test "SKIP_TX_VERIFY is ignored in production" do
    ENV["SKIP_TX_VERIFY"] = "true"
    Rails.env.stub(:production?, true) do
      assert_not verify_with([]).success
    end
  ensure
    ENV.delete("SKIP_TX_VERIFY")
  end

  test "legacy numeric ids still match as plain integers" do
    assert_includes EvmPaymentVerifier.uint_candidates("19327"), 19_327
  end
end
