require "test_helper"

class WechatMiniprogramAuthTest < ActiveSupport::TestCase
  setup do
    @saved = ENV.to_h.slice("WECHAT_MINIPROGRAM_APP_ID", "WECHAT_MINIPROGRAM_APP_SECRET", "WECHAT_MINIPROGRAM_APPS")
    ENV["WECHAT_MINIPROGRAM_APP_ID"] = "test-app"
    ENV["WECHAT_MINIPROGRAM_APP_SECRET"] = "test-secret"
    ENV["WECHAT_MINIPROGRAM_APPS"] = "second-app:second-secret"
  end

  teardown do
    %w[WECHAT_MINIPROGRAM_APP_ID WECHAT_MINIPROGRAM_APP_SECRET WECHAT_MINIPROGRAM_APPS].each { |key| ENV.delete(key) }
    @saved.each { |key, value| ENV[key] = value }
  end

  test "exchanges a code and excludes the session key" do
    response = Struct.new(:status, :body).new(200, { openid: "verified", unionid: "union", session_key: "private" }.to_json)
    client = Object.new
    client.define_singleton_method(:get) do |url, params:|
      raise unless url == "https://api.weixin.qq.com/sns/jscode2session" && params[:js_code] == "once" && params[:secret] == "test-secret" && params[:grant_type] == "authorization_code"
      response
    end
    HTTPX.stub(:with, client) do
      assert_equal({ appid: "test-app", openid: "verified", unionid: "union" }, WechatMiniprogramAuth.identity("once"))
    end
  end

  test "missing config fails before network" do
    ENV.delete("WECHAT_MINIPROGRAM_APP_SECRET")
    assert_raises(WechatMiniprogramApps::NotConfigured) { WechatMiniprogramAuth.identity("code") }
  end

  test "each app redeems its codes with its own secret; an unknown app is refused before network" do
    client = Object.new
    client.define_singleton_method(:get) do |_url, params:|
      raise unless params[:appid] == "second-app" && params[:secret] == "second-secret"
      Struct.new(:status, :body).new(200, { openid: "second-openid", unionid: "union" }.to_json)
    end
    HTTPX.stub(:with, client) do
      assert_equal({ appid: "second-app", openid: "second-openid", unionid: "union" },
        WechatMiniprogramAuth.identity("once", appid: "second-app"))
    end
    assert_raises(WechatMiniprogramApps::NotConfigured) { WechatMiniprogramAuth.identity("once", appid: "wx0000000000000000") }
  end

  test "the app a request comes from: parameter, then WeChat's referer, then the original app" do
    referer = "https://servicewechat.com/wx46d68a9da9163dcf/12/page-frame.html"
    assert_equal "second-app", WechatMiniprogramApps.for_request("second-app", referer)
    assert_equal "wx46d68a9da9163dcf", WechatMiniprogramApps.for_request(nil, referer)
    assert_equal "test-app", WechatMiniprogramApps.for_request("", "https://example.com/wx46d68a9da9163dcf/")
    assert_equal({ "second-app" => "second-secret", "test-app" => "test-secret" }, WechatMiniprogramApps.secrets)
  end

  test "wechat rejection cannot become an identity" do
    client = Object.new
    client.define_singleton_method(:get) { |*args, **kwargs| Struct.new(:status, :body).new(200, '{"errcode":40029,"errmsg":"invalid code"}') }
    HTTPX.stub(:with, client) do
      assert_raises(WechatMiniprogramAuth::InvalidCode) { WechatMiniprogramAuth.identity("invalid") }
    end
  end
end
