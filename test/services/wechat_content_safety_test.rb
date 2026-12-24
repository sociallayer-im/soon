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
      WechatContentSafety.check!(identity: WechatSafetyIdentity.new("safety-test", "server-openid"), content: "test content")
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

  test "expired identity cannot fall back to an anonymous check" do
    [40003, 61010].each do |code|
      assert_raises(WechatSafetyIdentity::LoginRequired) { check_response({errcode: code}) }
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

  test "both text and image use the signed app even with two identities" do
    original = ENV["WECHAT_MINIPROGRAM_APPS"]
    ENV["WECHAT_MINIPROGRAM_APPS"] = "safety-second:second-only"
    user = create_user
    apps = %w[safety-test safety-second]
    apps.each do |app|
      Rails.cache.delete("wechat-mini-access-token:#{app}")
      WechatMiniprogramIdentity.create!(appid: app, openid: "#{app}-openid", user: user)
    end
    response = Struct.new(:status, :body)
    apps.reverse_each do |app|
      identity = WechatSafetyIdentity.resolve(user: user, session_appid: app, header: app, referer: nil)
      client = Object.new
      client.define_singleton_method(:post) do |url, **options|
        if url.end_with?("stable_token")
          raise unless options[:json][:appid] == app
          response.new(200, {access_token: "#{app}-token"}.to_json)
        else
          raise unless options[:params][:access_token] == "#{app}-token"
          raise if url.end_with?("msg_sec_check") && options[:json][:openid] != "#{app}-openid"
          response.new(200, {errcode: 0, result: {suggest: "pass"}}.to_json)
        end
      end
      HTTPX.stub(:with, client) do
        assert WechatContentSafety.check!(identity: identity, content: "text")
        assert WechatContentSafety.check_image!("bytes", appid: identity.appid)
      end
    end
    assert_raises(WechatSafetyIdentity::LoginRequired) do
      WechatSafetyIdentity.resolve(user: user, session_appid: nil, header: apps.first, referer: nil)
    end
    assert_raises(WechatSafetyIdentity::LoginRequired) do
      WechatSafetyIdentity.resolve(user: user, session_appid: apps.first, header: apps.last, referer: nil)
    end
  ensure
    ENV["WECHAT_MINIPROGRAM_APPS"] = original
  end

  test "a legacy session can use its only identity but cannot claim another" do
    user = create_user
    WechatMiniprogramIdentity.create!(appid: "safety-test", openid: "only", user: user)
    identity = WechatSafetyIdentity.resolve(user: user, session_appid: nil, header: nil, referer: nil)
    assert_equal "only", identity.openid
    assert_raises(WechatSafetyIdentity::LoginRequired) do
      WechatSafetyIdentity.resolve(user: user, session_appid: nil, header: "different", referer: nil)
    end
    assert_nil WechatSafetyIdentity.resolve(user: user, session_appid: false, header: nil, referer: nil)
  end
end
