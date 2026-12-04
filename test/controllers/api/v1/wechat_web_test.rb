require "test_helper"

class Api::V1::WechatWebTest < ActionDispatch::IntegrationTest
  setup do
    @previous_token = ENV["NEXT_TOKEN"]
    ENV["NEXT_TOKEN"] = "web-test"
  end

  teardown do
    ENV["NEXT_TOKEN"] = @previous_token
  end

  test "web login stores an independent identity and is repeatable" do
    assert_difference "User.count", 1 do
      2.times do
        post "/api/v1/auth/trusted_signin", params: {
          next_token: "web-test", wechat_web_openid: "web-only"
        }
        assert_response :success
      end
    end
    user = User.find_by!(wechat_web_openid: "web-only")
    assert_nil user.wechat_openid
    assert_nil user.wechat_mini_openid
    assert user.valid?
  end

  test "web login joins a service account by unionid without changing its payment openid" do
    user = create_user(wechat_openid: "service-id", wechat_unionid: "shared-union")
    assert_no_difference "User.count" do
      post "/api/v1/auth/trusted_signin", params: {
        next_token: "web-test", wechat_web_openid: "website-id", wechat_unionid: "shared-union"
      }
    end
    assert_response :success
    assert_equal "website-id", user.reload.wechat_web_openid
    assert_equal "service-id", user.wechat_openid
  end

  test "service login attaches to an existing website account by unionid" do
    user = create_user(wechat_web_openid: "web-existing", wechat_unionid: "reverse-union")
    assert_no_difference "User.count" do
      post "/api/v1/auth/trusted_signin", params: {
        next_token: "web-test", wechat_openid: "service-new", wechat_unionid: "reverse-union"
      }
    end
    assert_response :success
    assert_equal "service-new", user.reload.wechat_openid
    assert_equal "web-existing", user.wechat_web_openid
  end

  test "equal openid strings from different applications do not identify the same person" do
    service_user = create_user(wechat_openid: "same-string")
    assert_difference "User.count", 1 do
      post "/api/v1/auth/trusted_signin", params: {
        next_token: "web-test", wechat_web_openid: "same-string"
      }
    end
    assert_response :success
    assert_nil service_user.reload.wechat_web_openid
  end

  test "web identity cannot bypass the trusted server credential" do
    assert_no_difference "User.count" do
      post "/api/v1/auth/trusted_signin", params: { wechat_web_openid: "untrusted" }
    end
    assert_response :unauthorized
  end

  test "onboarding merge carries the website identity" do
    from = create_user(email: nil, name: nil, wechat_web_openid: "merge-web")
    into = create_user
    controller = Api::V1::AuthController.new
    assert controller.send(:mergeable?, from, into)
    controller.send(:merge_wechat_account!, from, into)
    assert_equal "merge-web", into.reload.wechat_web_openid
    assert_not User.exists?(from.id)
    assert_not controller.send(:mergeable?, create_user(name: nil, wechat_web_openid: "other-web"), into)
  end
end
