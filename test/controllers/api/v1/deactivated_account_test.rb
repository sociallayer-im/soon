require "test_helper"

# A deactivated account (User#deprecate!, or the account a merge absorbed)
# cannot sign in by any path, and the tokens it already holds stop working.
class DeactivatedAccountTest < ActionDispatch::IntegrationTest
  def setup
    @user = create_user
    @headers = auth_headers(@user)
  end

  test "an existing session token stops working" do
    get "/api/v1/users/me", headers: @headers
    assert_response :success

    @user.deprecate!

    get "/api/v1/users/me", headers: @headers
    assert_response :unauthorized
  end

  test "signing in with the email it keeps is refused, and no new account is made" do
    @user.deprecate!
    AuthCode.create!(recipient: @user.email, recipient_type: "email", context: "login", code: "ABC123")

    assert_no_difference -> { User.count } do
      post "/api/v1/auth/verify_code", params: { email: @user.email, code: "ABC123" }
    end
    assert_response :forbidden
  end

  test "the account a merge absorbed cannot use its old token" do
    keeper = create_user
    keeper.merge_account(@user, name: :self, email: :self)

    get "/api/v1/users/me", headers: @headers
    assert_response :unauthorized
  end

  test "its OAuth access and refresh tokens stop working" do
    client, secret = create_oauth_application
    access = OauthAccessToken.issue(user: @user, application: client, scopes: %w[openid profile])
    refresh = OauthRefreshToken.issue(user: @user, application: client, access_token: access)

    @user.deprecate!

    get "/api/v1/oauth/userinfo", headers: { "Authorization" => "Bearer #{access.plaintext_token}" }
    assert_response :unauthorized

    post "/api/v1/oauth/token", params: { grant_type: "refresh_token", refresh_token: refresh.plaintext_token,
                                          client_id: client.client_id, client_secret: secret }
    assert_response :bad_request
    assert_equal "invalid_grant", json_response["error"]
  end

  test "no login code is sent to its email or phone" do
    @user.update!(phone: "+8613800000009")
    @user.deprecate!

    assert_no_difference -> { AuthCode.count } do
      post "/api/v1/auth/request_code", params: { email: @user.email }
    end
    assert_response :forbidden

    ENV["PHONE_LOGIN_ENABLED"] = "true"
    assert_no_difference -> { AuthCode.count } do
      post "/api/v1/auth/request_phone_code", params: { phone: "13800000009" }
    end
    assert_response :forbidden
  ensure
    ENV.delete("PHONE_LOGIN_ENABLED")
  end

  test "it is left out of group broadcasts, attendee mail and admin mail" do
    group = create_group
    create_membership(user: @user, group: group, role: "manager", admin_notification: true)
    event = create_event(group: group, owner: create_user)
    create_participant(event: event, user: @user, status: "attending")
    @user.update!(admin: true)

    @user.deprecate!

    assert_not_includes group.member_emails, @user.email
    assert_not_includes group.admin_notification_emails, @user.email
    assert_not_includes User.admin_emails, @user.email
    assert_no_enqueued_emails { EventAttendeeMailJob.perform_now(event_id: event.id, mailer_action: :updated) }
  end

  test "no mailer writes to it, whatever the path" do
    group = create_group(owner: create_user)
    withdrawal = Withdrawal.create!(user: @user, group: group, amount: 100, bank_name: "b",
                                    bank_account_number: "1", bank_account_name: "n")
    @user.deprecate!

    assert_no_emails do
      GroupMailer.withdrawal_processed(withdrawal_id: withdrawal.id, recipient: @user.email).deliver_now
      AuthMailer.login_code(email: @user.email, code: "123456").deliver_now
    end
  end

  test "the mini program is told in Chinese" do
    @user.deprecate!
    AuthCode.create!(recipient: @user.email, recipient_type: "email", context: "login", code: "ABC124")

    post "/api/v1/auth/verify_code", params: { email: @user.email, code: "ABC124" },
                                     headers: { "Referer" => "https://servicewechat.com/wx123/0/page-frame.html" }
    assert_response :forbidden
    assert_equal "该账号已注销", json_response["error"]
  end
end
