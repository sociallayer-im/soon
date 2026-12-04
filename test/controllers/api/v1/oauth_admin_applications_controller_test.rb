require "test_helper"

class Api::V1::OauthAdminApplicationsControllerTest < ActionDispatch::IntegrationTest
  def setup
    @admin = create_user(admin: true)
    @client, = create_oauth_application
  end

  # semi's equivalent endpoint had no authentication at all, so anyone could
  # enumerate every registered application and its owner.
  test "a non-admin cannot list applications" do
    get "/api/v1/oauth/admin/applications", headers: auth_headers(create_user)
    assert_response :forbidden
  end

  test "an anonymous caller cannot list applications" do
    get "/api/v1/oauth/admin/applications"
    assert_response :unauthorized
  end

  test "an admin lists every application with owner detail" do
    get "/api/v1/oauth/admin/applications", headers: auth_headers(@admin)
    assert_response :success
    row = json_response["data"].find { |a| a["id"] == @client.id }
    assert row
    assert_equal @client.owner_id, row["owner_id"]
    assert_equal 0, row["grant_count"]
  end

  test "an admin can search by name or client_id" do
    get "/api/v1/oauth/admin/applications", params: { q: @client.client_id }, headers: auth_headers(@admin)
    assert_response :success
    assert_equal [ @client.id ], json_response["data"].map { |a| a["id"] }
  end

  test "review marks and unmarks an application" do
    post "/api/v1/oauth/admin/applications/#{@client.id}/review", headers: auth_headers(@admin)
    assert_response :success
    assert @client.reload.reviewed_at.present?

    post "/api/v1/oauth/admin/applications/#{@client.id}/review", params: { reviewed: false },
         headers: auth_headers(@admin)
    assert_nil @client.reload.reviewed_at
  end

  test "disable stops the application and burns its live tokens" do
    # With no registration review, this is the platform's only lever against an
    # app already in the wild — blocking new authorizations alone would leave
    # every token it already holds working.
    user = create_user
    access = OauthAccessToken.issue(user: user, application: @client, scopes: %w[openid])
    refresh = OauthRefreshToken.issue(user: user, application: @client, access_token: access)

    post "/api/v1/oauth/admin/applications/#{@client.id}/disable", headers: auth_headers(@admin)
    assert_response :success
    assert_equal "disabled", @client.reload.status
    assert_not access.reload.active?
    assert_not refresh.reload.active?
  end

  test "a non-admin cannot disable an application" do
    post "/api/v1/oauth/admin/applications/#{@client.id}/disable", headers: auth_headers(create_user)
    assert_response :forbidden
    assert_equal "active", @client.reload.status
  end
  test "the owner cannot re-enable an application an admin disabled" do
    owner = @client.owner
    user = create_user
    OauthGrant.upsert_for(user: user, application: @client, scopes: %w[openid])

    post "/api/v1/oauth/admin/applications/#{@client.id}/disable", headers: auth_headers(@admin)
    assert_response :success
    assert @client.reload.disabled_by_admin_at.present?
    # Consent is dropped too, so lifting the block later can't silently
    # re-authorize users who never saw the app again.
    assert_equal 0, @client.oauth_grants.count

    patch "/api/v1/oauth/applications/#{@client.id}",
      params: { application: { status: "active" } }, headers: auth_headers(owner)
    assert_response :forbidden
    assert_equal "disabled", @client.reload.status

    # Other edits are still allowed while blocked.
    patch "/api/v1/oauth/applications/#{@client.id}",
      params: { application: { description: "fixed" } }, headers: auth_headers(owner)
    assert_response :success
  end

  test "after an admin lifts the block the owner may reactivate" do
    owner = @client.owner
    @client.disable!

    post "/api/v1/oauth/admin/applications/#{@client.id}/lift_block", headers: auth_headers(create_user)
    assert_response :forbidden

    post "/api/v1/oauth/admin/applications/#{@client.id}/lift_block", headers: auth_headers(@admin)
    assert_response :success
    assert_nil @client.reload.disabled_by_admin_at
    assert_equal "disabled", @client.status

    patch "/api/v1/oauth/applications/#{@client.id}",
      params: { application: { status: "active" } }, headers: auth_headers(owner)
    assert_response :success
    assert_equal "active", @client.reload.status
  end
end
