require "test_helper"

# WiConnect venues sign people onto the Wi-Fi through their own Surf OAuth
# client: mushenzhen (email only, quick admission) and 706 (phone, email and
# WeChat). The client decides the venue, the venue decides who gets in —
# whichever way the person signed in. surf-mini/docs/wiconnect-venue-login.md
class Api::V1::WiconnectVenueTest < ActionDispatch::IntegrationTest
  VERIFIER = "a" * 43
  CHALLENGE = Base64.urlsafe_encode64(Digest::SHA256.digest(VERIFIER), padding: false)
  REDIRECT = "https://client.example.com/callback"

  setup do
    @previous_env = ENV.to_h.slice("SURF_GROUP_IDS", "PHONE_LOGIN_ENABLED")
    ENV["SURF_GROUP_IDS"] = "#{WiconnectVenue::MUSHENZHEN_GROUP_ID},#{WiconnectVenue::GROUP_706_ID}"
    ENV["PHONE_LOGIN_ENABLED"] = "true"
    @mushenzhen = create_group(id: WiconnectVenue::MUSHENZHEN_GROUP_ID, review_status: "approved")
    @g706 = create_group(id: WiconnectVenue::GROUP_706_ID, review_status: "approved")
    @mushenzhen_app, @mushenzhen_secret = create_oauth_application(id: "3mz5yyvlmotv4", provider: "surf")
    @app706, @secret706 = create_oauth_application(id: "3n45ex5oc2amh", provider: "surf")
  end

  teardown do
    %w[SURF_GROUP_IDS PHONE_LOGIN_ENABLED].each { |k| @previous_env.key?(k) ? ENV[k] = @previous_env[k] : ENV.delete(k) }
  end

  def authorize_params(app, **overrides)
    { client_id: app.client_id, redirect_uri: REDIRECT, response_type: "code", scope: "openid profile",
      code_challenge: CHALLENGE, code_challenge_method: "S256", state: "s" }.merge(overrides)
  end

  def authorize(app, token)
    post "/api/v1/oauth/authorize", params: authorize_params(app, decision: "auto"),
      headers: { "Authorization" => "Bearer #{token}" }
  end

  # Real sessions from the three sign-in paths, not hand-made tokens.
  def email_session(email)
    AuthCode.create!(recipient: email, recipient_type: "email", context: "login", code: "123456")
    post "/api/v1/auth/verify_code", params: { email: email, code: "123456" }
    assert_response :success
    [ json_response.fetch("token"), User.find_by!(email: email) ]
  end

  def phone_session(phone)
    post "/api/v1/auth/request_phone_code", params: { phone: phone }
    assert_response :success
    post "/api/v1/auth/verify_phone_code", params: { phone: phone, code: AuthCode.last.code }
    assert_response :success
    [ json_response.fetch("token"), User.find_by!(phone: "+86#{phone}") ]
  end

  def wechat_session(subject)
    identity = { issuer: SodaOauthLogin::ISSUER, subject: subject, nickname: "微信用户" }
    SodaOauthLogin.stub(:identity, ->(**) { identity }) do
      post "/api/v1/auth/soda_oauth", params: { code: "c", verifier: "v" * 43, redirect_uri: "https://web.soda.fan/login/soda/callback" }
    end
    assert_response :success
    [ json_response.fetch("token"), SodaIdentity.find_by!(subject: subject).user ]
  end

  test "each client tells its sign-in page its venue and methods; other clients get nil" do
    OauthConfig.stub(:provider, "surf") do
      get "/api/v1/oauth/authorize", params: authorize_params(@app706)
      assert_response :success
      assert_equal %w[phone email wechat], json_response["auth_methods"]
      assert_equal "706", json_response["venue_name"]

      get "/api/v1/oauth/authorize", params: authorize_params(@mushenzhen_app)
      assert_equal %w[email], json_response["auth_methods"]
      assert_equal "mushenzhen", json_response["venue_name"]

      other, = create_oauth_application
      get "/api/v1/oauth/authorize", params: authorize_params(other)
      assert_nil json_response["auth_methods"]
      assert_nil json_response["venue_name"]
    end
  end

  test "706 admits its own members whichever way they signed in, and no one else" do
    OauthConfig.stub(:provider, "surf") do
      email_token, email_user = email_session("member706@example.com")
      phone_token, phone_user = phone_session("13900139001")
      wechat_token, wechat_user = wechat_session("soda-706-member")

      # Signed in, but not members yet: the venue says no to all three.
      [ email_token, phone_token, wechat_token ].each do |token|
        assert_no_difference "OauthAuthorizationCode.count" do
          authorize(@app706, token)
        end
        assert_response :forbidden
        assert_equal "access_denied", json_response["error"]
      end

      [ email_user, phone_user, wechat_user ].each { |user| create_membership(group: @g706, user: user) }
      [ email_token, phone_token, wechat_token ].each do |token|
        authorize(@app706, token)
        assert_response :success
        assert json_response["code"].present?
      end
    end
  end

  test "a member of one venue cannot use the other venue's Wi-Fi" do
    OauthConfig.stub(:provider, "surf") do
      token706, user706 = email_session("only706@example.com")
      create_membership(group: @g706, user: user706, role: "manager")
      token_sz, user_sz = email_session("onlysz@example.com")
      create_membership(group: @mushenzhen, user: user_sz)

      authorize(@mushenzhen_app, token706)
      assert_response :forbidden
      authorize(@app706, token_sz)
      assert_response :forbidden

      authorize(@app706, token706)
      assert_response :success
      code = json_response.fetch("code")
      authorize(@mushenzhen_app, token_sz)
      assert_response :success

      # Leaving the venue's group between sign-in and the exchange stops the token.
      user706.memberships.find_by(group: @g706).update!(active: false)
      post "/api/v1/oauth/token", params: { grant_type: "authorization_code", code: code, redirect_uri: REDIRECT,
        client_id: @app706.client_id, client_secret: @secret706, code_verifier: VERIFIER }
      assert_response :bad_request
      assert_equal "invalid_grant", json_response["error"]
    end
  end

  test "quick admission stays mushenzhen's: the 706 client neither offers nor accepts it" do
    previous = ENV["WICONNECT_WIFI_ADMISSION_ENABLED"]
    ENV["WICONNECT_WIFI_ADMISSION_ENABLED"] = "true"
    callback = Api::V1::OauthController::WICONNECT_WIFI_CALLBACK
    [ @mushenzhen_app, @app706 ].each { |app| app.update!(redirect_uris: [ callback ]) }
    member = create_user
    create_membership(group: @g706, user: member)
    create_membership(group: @mushenzhen, user: member)
    OauthConfig.stub(:provider, "surf") do
      params706 = authorize_params(@app706, redirect_uri: callback)
      get "/api/v1/oauth/authorize", params: params706
      assert_equal false, json_response["wifi_admission"]
      post "/api/v1/oauth/wifi_admission", params: params706.merge(email: member.email)
      assert_response :forbidden

      params_sz = authorize_params(@mushenzhen_app, redirect_uri: callback)
      get "/api/v1/oauth/authorize", params: params_sz
      assert_equal true, json_response["wifi_admission"]
      post "/api/v1/oauth/wifi_admission", params: params_sz.merge(email: member.email)
      assert_response :success

      # A 706-only member gets no quick admission at mushenzhen.
      only706 = create_user
      create_membership(group: @g706, user: only706)
      post "/api/v1/oauth/wifi_admission", params: params_sz.merge(email: only706.email)
      assert_response :forbidden
    end
  ensure
    previous ? ENV["WICONNECT_WIFI_ADMISSION_ENABLED"] = previous : ENV.delete("WICONNECT_WIFI_ADMISSION_ENABLED")
  end
end
