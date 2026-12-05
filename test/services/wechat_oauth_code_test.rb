require "test_helper"

class WechatOauthCodeTest < ActiveSupport::TestCase
  setup do
    ENV["WECHAT_OA_APP_ID"] = "wxcashierapp"
    ENV["WECHAT_OA_APP_SECRET"] = "s3cret"
  end

  teardown do
    ENV.delete("WECHAT_OA_APP_ID")
    ENV.delete("WECHAT_OA_APP_SECRET")
  end

  def with_reply(body, status: 200)
    seen = nil
    response = Struct.new(:status, :body).new(status, body)
    session = Object.new
    session.define_singleton_method(:get) { |url| seen = url; response }
    HTTPX.stub(:with, ->(**) { session }) { yield }
    seen
  end

  test "redeems the code with the official account's own credentials" do
    openid = nil
    url = with_reply('{"access_token":"t","openid":"o_payer","scope":"snsapi_base"}') do
      openid = WechatOauthCode.openid_for("code123")
    end
    assert_equal "o_payer", openid
    query = URI.decode_www_form(URI(url).query).to_h
    assert_equal({ "appid" => "wxcashierapp", "secret" => "s3cret", "code" => "code123", "grant_type" => "authorization_code" }, query)
  end

  test "a code WeChat refuses is an error, not a blank openid" do
    with_reply('{"errcode":40029,"errmsg":"invalid code"}') do
      error = assert_raises(WechatOauthCode::Error) { WechatOauthCode.openid_for("used") }
      assert_match "40029", error.message
    end
  end

  test "it refuses to run unconfigured or without a code" do
    assert_raises(WechatOauthCode::Error) { WechatOauthCode.openid_for("") }
    ENV.delete("WECHAT_OA_APP_SECRET")
    assert_not WechatOauthCode.configured?
    assert_raises(WechatOauthCode::Error) { WechatOauthCode.openid_for("code") }
  end
end
