require "test_helper"

class WechatMiniprogramPhoneTest < ActiveSupport::TestCase
  setup do
    @saved = ENV.to_h.slice("WECHAT_MINIPROGRAM_APP_ID", "WECHAT_MINIPROGRAM_APP_SECRET", "WECHAT_MINIPROGRAM_APPS")
    ENV["WECHAT_MINIPROGRAM_APP_ID"] = "phone-test-app"
    ENV["WECHAT_MINIPROGRAM_APP_SECRET"] = "test-secret"
    ENV["WECHAT_MINIPROGRAM_APPS"] = "phone-second-app:second-secret"
    Rails.cache.delete("wechat-mini-access-token:phone-test-app")
    Rails.cache.delete("wechat-mini-access-token:phone-second-app")
  end
  teardown do
    %w[WECHAT_MINIPROGRAM_APP_ID WECHAT_MINIPROGRAM_APP_SECRET WECHAT_MINIPROGRAM_APPS].each { |key| ENV.delete(key) }
    @saved.each { |key, value| ENV[key] = value }
  end

  def with_phone_response(body)
    response = Struct.new(:status, :body)
    client = Object.new
    client.define_singleton_method(:post) do |url, **options|
      if url.end_with?("/stable_token")
        raise unless options[:json][:appid] == "phone-test-app"
        response.new(200, {access_token: "server-token"}.to_json)
      else
        raise unless options[:params][:access_token] == "server-token" && options[:json][:code] == "phone-code"
        response.new(200, body.to_json)
      end
    end
    HTTPX.stub(:with, client) { yield }
  end

  test "exchanges a dedicated phone code and normalizes the verified number" do
    with_phone_response(errcode: 0, phone_info: {purePhoneNumber: "13800138000", countryCode: "86", watermark: {appid: "phone-test-app"}}) do
      assert_equal "+8613800138000", WechatMiniprogramPhone.phone_number("phone-code")
    end
  end

  test "rejects a code for another app and invalid or expired codes" do
    [{errcode: 40029}, {errcode: 0, phone_info: {purePhoneNumber: "13800138000", countryCode: "86", watermark: {appid: "other-app"}}}].each do |body|
      with_phone_response(body) { assert_raises(WechatMiniprogramPhone::InvalidCode) { WechatMiniprogramPhone.phone_number("phone-code") } }
    end
  end

  test "missing credentials do not call WeChat" do
    ENV.delete("WECHAT_MINIPROGRAM_APP_SECRET")
    assert_raises(WechatMiniprogramApps::NotConfigured) { WechatMiniprogramPhone.phone_number("phone-code") }
  end

  test "a second app uses its own access token and only accepts its own phone codes" do
    tokens = []
    response = Struct.new(:status, :body)
    client = Object.new
    client.define_singleton_method(:post) do |url, **options|
      if url.end_with?("/stable_token")
        tokens << options[:json][:appid]
        response.new(200, {access_token: "token-#{options[:json][:appid]}"}.to_json)
      else
        app = options[:params][:access_token].delete_prefix("token-")
        response.new(200, {errcode: 0, phone_info: {purePhoneNumber: "13800138001", countryCode: "86", watermark: {appid: app}}}.to_json)
      end
    end
    HTTPX.stub(:with, client) do
      assert_equal "+8613800138001", WechatMiniprogramPhone.phone_number("c1", appid: "phone-second-app")
      assert_equal "+8613800138001", WechatMiniprogramPhone.phone_number("c2", appid: "phone-second-app")
      assert_equal "+8613800138001", WechatMiniprogramPhone.phone_number("c3")
    end
    # Tests run with a null cache; each app asks for its own token.
    assert_equal %w[phone-second-app phone-second-app phone-test-app], tokens
  end
end
