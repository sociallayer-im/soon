require "test_helper"

class WechatContentSafetyTest < ActiveSupport::TestCase
  setup do
    @saved = ENV.to_h.slice("WECHAT_MINIPROGRAM_APP_ID", "WECHAT_MINIPROGRAM_APP_SECRET")
    ENV["WECHAT_MINIPROGRAM_APP_ID"] = "safety-test"
    ENV["WECHAT_MINIPROGRAM_APP_SECRET"] = "test-only"
    Rails.cache.delete("wechat-mini-access-token:safety-test")
  end
  teardown do
    %w[WECHAT_MINIPROGRAM_APP_ID WECHAT_MINIPROGRAM_APP_SECRET].each { |key| ENV.delete(key) }
    @saved.each { |key, value| ENV[key] = value }
  end

  def check_response(body)
    response = Struct.new(:status, :body)
    client = Object.new
    client.define_singleton_method(:post) do |url, **options|
      if url.end_with?("stable_token")
        response.new(200, {access_token: "test-token"}.to_json)
      else
        raise "untrusted identity" unless options[:json][:openid] == "server-openid"
        response.new(200, body.to_json)
      end
    end
    HTTPX.stub(:with, client) do
      WechatContentSafety.check!(user: Struct.new(:wechat_openid).new("server-openid"), content: "test content")
    end
  end
  test "image endpoint sends a multipart file and fails closed" do
    response = Struct.new(:status, :body)
    [0, 87014, 45009].each do |code|
      client = Object.new
      client.define_singleton_method(:post) do |url, **options|
        if url.end_with?("stable_token")
          response.new(200, {access_token: "test-token"}.to_json)
        else
          raise unless url.end_with?("img_sec_check") && options[:form][:media].read == "image-bytes"
          response.new(200, {errcode: code}.to_json)
        end
      end
      HTTPX.stub(:with, client) do
        case code
        when 0 then assert WechatContentSafety.check_image!("image-bytes")
        when 87014 then assert_raises(WechatContentSafety::Rejected) { WechatContentSafety.check_image!("image-bytes") }
        else assert_raises(WechatContentSafety::Unavailable) { WechatContentSafety.check_image!("image-bytes") }
        end
      end
    end
  end

  test "expired v2 identity still requires an explicit successful v1 safety check" do
    response = Struct.new(:status, :body)
    [0, 87014].each do |fallback_code|
      client = Object.new
      client.define_singleton_method(:post) do |url, **options|
        result = if url.end_with?("stable_token")
          {access_token: "test-token"}
        elsif options[:json][:version] == 2
          {errcode: 61010}
        else
          {errcode: fallback_code}
        end
        response.new(200, result.to_json)
      end
      HTTPX.stub(:with, client) do
        invoke = -> { WechatContentSafety.check!(user: Struct.new(:wechat_openid).new("old-identity"), content: "text") }
        fallback_code.zero? ? assert(invoke.call) : assert_raises(WechatContentSafety::Rejected, &invoke)
      end
    end
  end

  test "accepts only explicit pass" do
    assert check_response({errcode: 0, result: {suggest: "pass"}})
  end
  test "blocks risky and review results" do
    %w[risky review].each do |suggest|
      assert_raises(WechatContentSafety::Rejected) { check_response({errcode: 0, result: {suggest: suggest}}) }
    end
    assert_raises(WechatContentSafety::Rejected) { check_response({errcode: 87014}) }
  end
  test "fails closed on missing result or upstream error" do
    [{errcode: 0}, {errcode: 40001}, {errcode: 45009}].each do |body|
      assert_raises(WechatContentSafety::Unavailable) { check_response(body) }
    end
  end

  test "a user who only signed into another configured app is checked with that app's token and OpenID" do
    ENV["WECHAT_MINIPROGRAM_APPS"] = "safety-second:second-only"
    Rails.cache.delete("wechat-mini-access-token:safety-second")
    user = create_user
    WechatMiniprogramIdentity.create!(appid: "safety-second", openid: "second-openid", user: user)
    response = Struct.new(:status, :body)
    client = Object.new
    client.define_singleton_method(:post) do |url, **options|
      if url.end_with?("stable_token")
        raise unless options[:json][:appid] == "safety-second"
        response.new(200, {access_token: "second-token"}.to_json)
      else
        raise unless options[:params][:access_token] == "second-token" && options[:json][:openid] == "second-openid"
        response.new(200, {errcode: 0, result: {suggest: "pass"}}.to_json)
      end
    end
    HTTPX.stub(:with, client) { assert WechatContentSafety.check!(user: user, content: "text") }
  ensure
    ENV.delete("WECHAT_MINIPROGRAM_APPS")
  end
end
