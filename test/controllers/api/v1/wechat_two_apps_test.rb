require "test_helper"

# Two mini programs share one user database: each app's sign-in is an
# (appid, openid) identity, and the same person is one account in both.
class Api::V1::WechatTwoAppsTest < ActionDispatch::IntegrationTest
  ORIGINAL = "wxa0fde9108d775630".freeze
  SECOND = "wx46d68a9da9163dcf".freeze

  setup do
    @saved = ENV.to_h.slice("WECHAT_MINIPROGRAM_APP_ID", "WECHAT_MINIPROGRAM_APP_SECRET", "WECHAT_MINIPROGRAM_APPS")
    ENV["WECHAT_MINIPROGRAM_APP_ID"] = ORIGINAL
    ENV["WECHAT_MINIPROGRAM_APP_SECRET"] = "original-secret"
    ENV["WECHAT_MINIPROGRAM_APPS"] = "#{SECOND}:second-secret"
  end

  teardown do
    %w[WECHAT_MINIPROGRAM_APP_ID WECHAT_MINIPROGRAM_APP_SECRET WECHAT_MINIPROGRAM_APPS].each { |key| ENV.delete(key) }
    @saved.each { |key, value| ENV[key] = value }
  end

  # Redeems "<openid>/<unionid>" codes for whichever app the controller asked for.
  def with_wechat(seen = [])
    redeem = lambda do |code, appid: nil|
      appid, = WechatMiniprogramApps.credentials(appid)
      seen << appid
      openid, unionid = code.split("/")
      { appid: appid, openid: "#{appid}-#{openid}", unionid: unionid }
    end
    WechatMiniprogramAuth.stub(:identity, redeem) { yield seen }
  end

  def referer(appid) = { "Referer" => "https://servicewechat.com/#{appid}/32/page-frame.html" }

  def login(code, headers: {}, **params)
    post "/api/v1/auth/wechat_miniprogram", params: { js_code: code, **params }, headers: headers
  end

  # An account as the original app's sign-in left it: users.wechat_openid is
  # that app's OpenID, mirrored by its mapping row.
  def original_account(openid:, unionid:, **attrs)
    user = create_user(email: nil, wechat_openid: "#{ORIGINAL}-#{openid}", wechat_unionid: unionid, **attrs)
    WechatMiniprogramIdentity.create!(appid: ORIGINAL, openid: user.wechat_openid, user: user)
    user
  end

  test "a request picks its app from appid, else WeChat's referer, else the original app" do
    with_wechat do |seen|
      login("a/#{unique_suffix}", appid: SECOND)
      login("b/#{unique_suffix}", headers: referer(SECOND))
      login("c/#{unique_suffix}")
      assert_equal [SECOND, SECOND, ORIGINAL], seen
    end
  end

  test "the same person is the same account in both apps through the UnionID" do
    union = "union-#{unique_suffix}"
    admin = original_account(openid: "jiang", unionid: union, admin: true)
    group = create_group(owner: admin)
    with_wechat do
      assert_no_difference "User.count" do
        login("jiang-second/#{union}", headers: referer(SECOND))
      end
      assert_response :success
      assert_equal admin.id, json_response.dig("user", "id")
      login("jiang/#{union}")
      assert_equal admin.id, json_response.dig("user", "id")
    end
    admin.reload
    assert admin.platform_admin?
    assert_equal "#{ORIGINAL}-jiang", admin.wechat_openid
    assert_equal({ ORIGINAL => "#{ORIGINAL}-jiang", SECOND => "#{SECOND}-jiang-second" },
      admin.wechat_miniprogram_identities.pluck(:appid, :openid).to_h)
    assert group.memberships.active.exists?(user: admin, role: "owner")
  end

  test "without a UnionID the second app's account joins the existing one through the verified phone" do
    existing = original_account(openid: "p", unionid: "union-#{unique_suffix}", phone: "+86138#{rand(10**8).to_s.rjust(8, "0")}")
    with_wechat do
      assert_difference "User.count", 1 do
        login("p-second", headers: referer(SECOND))
      end
    end
    newcomer = User.find(json_response.dig("user", "id"))
    # Another app's OpenID never lands in the original app's column.
    assert_nil newcomer.wechat_openid
    WechatMiniprogramPhone.stub(:phone_number, ->(_code, appid: nil) { appid == SECOND ? existing.phone : flunk }) do
      post "/api/v1/auth/wechat_miniprogram_phone", params: { phone_code: "phone" },
        headers: auth_headers(newcomer).merge(referer(SECOND))
    end
    assert_response :success
    assert json_response["merged"]
    assert_equal existing.id, json_response.dig("user", "id")
    assert_equal [ORIGINAL, SECOND].sort, existing.wechat_miniprogram_identities.order(:appid).pluck(:appid)
    with_wechat do
      assert_no_difference "User.count" do
        login("p-second", headers: referer(SECOND))
      end
      assert_equal existing.id, json_response.dig("user", "id")
    end
  end

  test "a phone account already signed into the same app as someone else is not merged" do
    existing = original_account(openid: "q", unionid: nil, phone: "+86139#{rand(10**8).to_s.rjust(8, "0")}")
    WechatMiniprogramIdentity.create!(appid: SECOND, openid: "#{SECOND}-q-elsewhere", user: existing)
    with_wechat { login("q-second", headers: referer(SECOND)) }
    newcomer = User.find(json_response.dig("user", "id"))
    WechatMiniprogramPhone.stub(:phone_number, existing.phone) do
      post "/api/v1/auth/wechat_miniprogram_phone", params: { phone_code: "phone" }, headers: auth_headers(newcomer)
    end
    assert_response :unprocessable_entity
    assert User.exists?(newcomer.id)
    assert_equal "#{SECOND}-q-second", newcomer.wechat_miniprogram_identities.pick(:openid)
  end

  test "an app without a configured secret cannot sign in" do
    with_wechat do
      assert_no_difference "User.count" do
        login("x", appid: "wx0000000000000000")
      end
    end
    assert_response :forbidden
    assert_equal "WECHAT_APP_NOT_CONFIGURED", json_response["code"]
  end
end
