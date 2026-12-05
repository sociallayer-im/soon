require "test_helper"

# The hosted JSAPI cashier: sola.day hands the buyer a signed link to a page on
# soda.fan (registered with the official account), which redeems a 网页授权
# code here and pays the order through the same JSAPI path as the site's own
# checkout.
class Api::V1::WechatCashierTest < ActionDispatch::IntegrationTest
  include FactoryHelpers

  ENVS = {
    "WECHAT_PAY_ENABLED" => "true",
    "WECHAT_CASHIER_URL" => "https://soda.fan/wechat-pay",
    "WECHAT_OA_APP_ID" => "wxcashierapp",
    "WECHAT_OA_APP_SECRET" => "secret",
    "WEB_URL" => "https://sola.day"
  }.freeze

  setup do
    ENVS.each { |k, v| ENV[k] = v }
    @owner = create_user
    @group = create_group(owner: @owner)
    @event = create_event(group: @group, owner: @owner)
    @ticket = create_ticket(event: @event, quantity: 5)
    @merchant = create_wechat_pay_setting(app_id: "wxcashierapp")
    # Signed in by email: no openid of its own, which the cashier must not need.
    @buyer = create_user
    @item = TicketItem.create!(ticket: @ticket, event: @event, user: @buyer, ticket_type: "event",
      status: "pending", amount: 100, currency: "cny", payment_provider: "wechat",
      wechat_pay_setting_id: @merchant.id)
  end

  teardown { ENVS.each_key { |k| ENV.delete(k) } }

  def cashier_link(user = @buyer, item = @item)
    post "/api/v1/tickets/#{item.id}/wechat_cashier", headers: auth_headers(user)
    json_response["cashier_url"]
  end

  def token_from(url) = URI.decode_www_form(URI(url).query).to_h.fetch("t")

  def pay(token, code: "code123", openid: "o_payer")
    exchanged = []
    WechatOauthCode.stub :openid_for, ->(c) { exchanged << c; openid } do
      WechatPayGateway.stub :create_jsapi_order, ->(_s, _i, payer_openid:) { assert_equal openid, payer_openid; "prepay_cashier" } do
        post "/api/v1/wechat_cashier/prepay", params: { t: token, code: code }, as: :json
      end
    end
    exchanged
  end

  test "the buyer gets a signed cashier link and the cashier pays with the redeemed openid" do
    url = cashier_link
    assert_response :success
    assert url.start_with?("https://soda.fan/wechat-pay?t=")
    assert_equal 600, json_response["expires_in"]

    exchanged = pay(token_from(url))
    assert_response :success
    assert_equal [ "code123" ], exchanged
    assert_equal "prepay_id=prepay_cashier", json_response.dig("pay_params", "package")
    assert_equal "https://sola.day/event/detail/#{@event.id}?payment=success&ticket_item=#{@item.id}", json_response["return_url"]
    assert_equal "prepay_cashier", @item.reload.provider_ref
    assert @item.reserved_until > 20.minutes.from_now
    entry = EventActivity.find_by!(order_id: @item.id, action: "prepay_created")
    assert_equal @buyer.id, entry.actor_id
    assert_nil @buyer.reload.wechat_openid, "the payment openid is not written onto the account"
  end

  test "only the buyer can get a link, and only for a pending WeChat order" do
    cashier_link(create_user)
    assert_response :forbidden

    @item.update_columns(status: "succeeded")
    cashier_link
    assert_response :unprocessable_entity
  end

  test "the cashier is off unless the deployment configures it" do
    ENV.delete("WECHAT_CASHIER_URL")
    cashier_link
    assert_response :not_found
    post "/api/v1/wechat_cashier/prepay", params: { t: "x", code: "y" }, as: :json
    assert_response :not_found
  end

  test "forged, expired and reassigned links are refused before any WeChat call" do
    token = token_from(cashier_link)

    assert_empty pay(token + "x")
    assert_response :unprocessable_entity
    assert_equal "CASHIER_EXPIRED", json_response["code"]

    travel 11.minutes do
      assert_empty pay(token)
      assert_equal "CASHIER_EXPIRED", json_response["code"]
    end

    @item.update_columns(user_id: create_user.id)
    assert_empty pay(token)
    assert_equal "CASHIER_EXPIRED", json_response["code"]
  end

  test "an order paid or closed meanwhile sends the buyer back instead of charging again" do
    token = token_from(cashier_link)
    @item.update_columns(status: "succeeded")
    assert_empty pay(token)
    assert_response :unprocessable_entity
    assert_equal "NOT_PENDING", json_response["code"]
    assert_match "ticket_item=#{@item.id}", json_response["return_url"]
  end

  test "a withdrawn registration cannot be paid through the cashier" do
    participant = create_participant(event: @event, user: @buyer, status: "attending")
    @item.update!(participant: participant)
    token = token_from(cashier_link)
    participant.update_columns(status: "cancelled")
    pay(token)
    assert_response :unprocessable_entity
    assert_equal "registration is no longer active", json_response["error"]
    assert_nil @item.reload.provider_ref
  end

  test "a rejected code is reported as an authorization failure" do
    token = token_from(cashier_link)
    WechatOauthCode.stub :openid_for, ->(_) { raise WechatOauthCode::Error, "40029" } do
      post "/api/v1/wechat_cashier/prepay", params: { t: token, code: "bad" }, as: :json
    end
    assert_response :unprocessable_entity
    assert_equal "OAUTH_FAILED", json_response["code"]
  end

  test "a merchant bound to another official account gets no link, and an old link is refused" do
    token = token_from(cashier_link)
    @merchant.update!(app_id: "wxsomeoneelse")

    cashier_link
    assert_response :unprocessable_entity
    assert_equal "wechat pay is not configured for this ticket", json_response["error"]

    assert_empty pay(token)
    assert_response :unprocessable_entity
  end

  test "a merchant marked invalid gets no link" do
    @merchant.update!(status: "invalid")
    cashier_link
    assert_response :unprocessable_entity
  end

  test "a cancelled order goes back to the plain event page, not a payment wait" do
    token = token_from(cashier_link)
    @item.update_columns(status: "cancelled")
    assert_empty pay(token)
    assert_equal "NOT_PENDING", json_response["code"]
    assert_equal "https://sola.day/event/detail/#{@event.id}", json_response["return_url"]
  end

  test "the configured cashier URL keeps its own query, and a bad one switches the cashier off" do
    ENV["WECHAT_CASHIER_URL"] = "https://soda.fan/wechat-pay?site=sola"
    url = cashier_link
    assert_equal "sola", URI.decode_www_form(URI(url).query).to_h["site"]
    assert token_from(url).present?

    ENV["WECHAT_CASHIER_URL"] = "not a url"
    cashier_link
    assert_response :not_found
  end

  test "the payment link and OAuth code are filtered from the request log" do
    filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    filtered = filter.filter("t" => "tok", "code" => "c", "coupon_code" => "SAVE10")
    assert_equal "[FILTERED]", filtered["t"]
    assert_equal "[FILTERED]", filtered["code"]
    assert_equal "SAVE10", filtered["coupon_code"]
  end
end
