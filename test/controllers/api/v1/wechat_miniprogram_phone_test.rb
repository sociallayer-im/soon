require "test_helper"

class Api::V1::WechatMiniprogramPhoneTest < ActionDispatch::IntegrationTest
  test "requires an authenticated account" do
    post "/api/v1/auth/wechat_miniprogram_phone", params: {phone_code: "code"}
    assert_response :unauthorized

  end

  test "email accounts can authorize a WeChat number without changing their login identity" do
    user = create_user
    WechatMiniprogramPhone.stub(:phone_number, "+8613800138011") do
      post "/api/v1/auth/wechat_miniprogram_phone", params: {phone_code: "code"}, headers: auth_headers(user)
    end
    assert_response :success
    assert_equal "+8613800138011", user.reload.phone
    assert_nil user.wechat_openid
    assert_equal user.id, json_response["id"]
  end

  test "binds only the server verified number ignoring client asserted phone" do
    user = create_user(wechat_openid: "wx_#{unique_suffix}")
    WechatMiniprogramPhone.stub(:phone_number, "+8613800138000") do
      post "/api/v1/auth/wechat_miniprogram_phone", params: {phone_code: "code", phone: "+8613900139000"}, headers: auth_headers(user)
    end
    assert_response :success
    assert_equal "+8613800138000", user.reload.phone
  end

  test "existing phone account receives the WeChat identity and a new session" do
    source = create_user(email: nil, name: nil, wechat_openid: "wx_#{unique_suffix}")
    target = create_user(phone: "+8613800138001")
    WechatMiniprogramPhone.stub(:phone_number, target.phone) do
      post "/api/v1/auth/wechat_miniprogram_phone", params: {phone_code: "code"}, headers: auth_headers(source)
    end
    assert_response :success
    assert_equal target.id, json_response.dig("user", "id")
    assert json_response["merged"]
    assert_equal source.wechat_openid, target.reload.wechat_openid
  end

  test "invalid code does not bind a number" do
    user = create_user(wechat_openid: "wx_#{unique_suffix}")
    WechatMiniprogramPhone.stub(:phone_number, ->(*) { raise WechatMiniprogramPhone::InvalidCode }) do
      post "/api/v1/auth/wechat_miniprogram_phone", params: {phone_code: "expired"}, headers: auth_headers(user)
    end
    assert_response :unauthorized
    assert_nil user.reload.phone
  end

  test "Surf phone merge replaces placeholder names and preserves chosen names" do
    host! "surf.soda.fan"
    ["706 用户", "乔"].each_with_index do |name, index|
      source = create_user(email: nil, name: nil, nickname: "小乌鸦", wechat_openid: "wx_#{unique_suffix}")
      target = create_user(phone: "+861380013803#{index}", nickname: name)
      WechatMiniprogramPhone.stub(:phone_number, target.phone) do
        post "/api/v1/auth/wechat_miniprogram_phone", params: { phone_code: "code" }, headers: auth_headers(source)
      end
      assert_response :success
      assert_equal target.id, json_response.dig("user", "id")
      assert_equal(index.zero? ? "小乌鸦" : "乔", json_response.dig("user", "nickname"))
      assert_equal false, json_response.dig("user", "nickname_required")
      get "/api/v1/users/me", headers: auth_headers(target)
      assert_equal target.reload.nickname, json_response["nickname"]
    end
  end
end
