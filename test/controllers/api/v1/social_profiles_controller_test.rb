require "test_helper"

# Community profiles (design/SOCIAL_PROFILE.md): the two gates, who may read
# and write, drafts and take-downs, and what an OAuth token (Sola Agent) may do.
class Api::V1::SocialProfilesControllerTest < ActionDispatch::IntegrationTest
  def setup
    @owner    = create_user
    @member   = create_user
    @member2  = create_user
    @stranger = create_user
    @group = create_group(owner: @owner, social_profile_enabled: true)
    create_membership(user: @member, group: @group)
    create_membership(user: @member2, group: @group)
    ENV["SOCIAL_PROFILE_ENABLED"] = "true"
  end

  def teardown
    ENV.delete("SOCIAL_PROFILE_ENABLED")
  end

  def card(user, **attrs)
    SocialProfile.create!({ group: @group, user: user, headline: "Hi from #{user.name}",
                            published_at: Time.current }.merge(attrs))
  end

  def save_mine(user, body, headers: auth_headers(user))
    put "/api/v1/groups/#{@group.id}/social_profiles/mine", params: body, headers: headers, as: :json
  end

  def bearer(token) = { "Authorization" => "Bearer #{token.plaintext_token}" }

  test "every endpoint 404s with either switch off" do
    profile = card(@member)
    ENV.delete("SOCIAL_PROFILE_ENABLED")
    get "/api/v1/groups/#{@group.id}/social_profiles", headers: auth_headers(@member)
    assert_response :not_found

    ENV["SOCIAL_PROFILE_ENABLED"] = "true"
    @group.update!(social_profile_enabled: false)
    get "/api/v1/groups/#{@group.id}/social_profiles", headers: auth_headers(@member)
    assert_response :not_found
    get "/api/v1/social_profiles/#{profile.id}", headers: auth_headers(@member)
    assert_response :not_found
    save_mine(@member, { social_profile: { headline: "x" } })
    assert_response :not_found
  end

  test "a member creates, publishes and edits a card; it shows in the list" do
    save_mine(@member, { social_profile: { headline: "Robotics founder", intro: "Building arms",
                                           role_tags: %w[founder Engineer bogus], field_tags: %w[robotics ai],
                                           offering: "Hardware advice", seeking: "A co-founder",
                                           want_to_meet: "Designers", links: { "GitHub" => "https://github.com/x" } } })
    assert_response :created
    assert_equal %w[founder engineer], json_response["role_tags"], "tags are normalised to the vocabulary"
    assert_equal false, json_response["published"]

    get "/api/v1/groups/#{@group.id}/social_profiles", headers: auth_headers(@member2)
    assert_equal 0, json_response["data"].size, "a draft is not listed"

    save_mine(@member, { publish: true })
    assert_response :ok
    assert json_response["published"]

    get "/api/v1/groups/#{@group.name}/social_profiles", headers: auth_headers(@member2)
    assert_equal [ "Robotics founder" ], json_response["data"].map { |p| p["headline"] }
    assert_equal @member.id, json_response["data"][0]["user"]["id"]
    assert_equal false, json_response["data"][0]["can_edit"]
  end

  test "publishing an empty card is refused" do
    save_mine(@member, { social_profile: { seeking: "anything" }, publish: true })
    assert_response :unprocessable_entity
  end

  test "only active members may write; tickets alone do not count" do
    save_mine(@stranger, { social_profile: { headline: "hi" } })
    assert_response :forbidden
    assert_match(/active members/, json_response["error"])

    Membership.find_by(user: @member, group: @group).update!(expires_at: 1.day.ago)
    save_mine(@member, { social_profile: { headline: "hi" } })
    assert_response :forbidden
  end

  test "reading follows can_view_social_profile" do
    card(@member)
    get "/api/v1/groups/#{@group.id}/social_profiles"
    assert_response :not_found, "members only by default"
    get "/api/v1/groups/#{@group.id}/social_profiles", headers: auth_headers(@stranger)
    assert_response :not_found

    @group.update!(can_view_social_profile: "everyone")
    get "/api/v1/groups/#{@group.id}/social_profiles"
    assert_response :ok
    assert_equal 1, json_response["data"].size

    @group.update!(can_view_social_profile: "manager")
    get "/api/v1/groups/#{@group.id}/social_profiles", headers: auth_headers(@member2)
    assert_response :not_found
    get "/api/v1/groups/#{@group.id}/social_profiles", headers: auth_headers(@owner)
    assert_response :ok
  end

  test "someone whose membership lapses drops out of the list but keeps the card" do
    profile = card(@member)
    Membership.find_by(user: @member, group: @group).update!(expires_at: 1.minute.ago)
    get "/api/v1/groups/#{@group.id}/social_profiles", headers: auth_headers(@member2)
    assert_equal 0, json_response["data"].size
    assert SocialProfile.exists?(profile.id)
  end

  test "filters by tag and searches the text fields" do
    card(@member, role_tags: %w[investor], field_tags: %w[ai], seeking: "Early AI teams")
    card(@member2, role_tags: %w[designer], field_tags: %w[games])

    get "/api/v1/groups/#{@group.id}/social_profiles", params: { role_tag: "investor" }, headers: auth_headers(@owner)
    assert_equal [ @member.id ], json_response["data"].map { |p| p["user"]["id"] }
    get "/api/v1/groups/#{@group.id}/social_profiles", params: { field_tag: "games" }, headers: auth_headers(@owner)
    assert_equal [ @member2.id ], json_response["data"].map { |p| p["user"]["id"] }
    get "/api/v1/groups/#{@group.id}/social_profiles", params: { q: "ai team" }, headers: auth_headers(@owner)
    assert_equal [ @member.id ], json_response["data"].map { |p| p["user"]["id"] }
    get "/api/v1/groups/#{@group.id}/social_profiles", params: { q: "%" }, headers: auth_headers(@owner)
    assert_equal 0, json_response["data"].size, "LIKE wildcards are matched literally"
  end

  test "a manager hides a card: gone for others, visible to its author" do
    profile = card(@member)
    post "/api/v1/social_profiles/#{profile.id}/hide", headers: auth_headers(@member2)
    assert_response :forbidden
    post "/api/v1/social_profiles/#{profile.id}/hide", headers: auth_headers(@owner)
    assert_response :ok

    get "/api/v1/social_profiles/#{profile.id}", headers: auth_headers(@member2)
    assert_response :not_found
    get "/api/v1/groups/#{@group.id}/social_profiles", headers: auth_headers(@member2)
    assert_equal 0, json_response["data"].size
    get "/api/v1/groups/#{@group.id}/social_profiles", headers: auth_headers(@owner)
    assert_equal [ true ], json_response["data"].map { |p| p["hidden"] }, "managers still find hidden cards"
    get "/api/v1/social_profiles/#{profile.id}", headers: auth_headers(@member)
    assert_response :ok
    assert json_response["hidden"]

    post "/api/v1/social_profiles/#{profile.id}/unhide", headers: auth_headers(@owner)
    get "/api/v1/social_profiles/#{profile.id}", headers: auth_headers(@member2)
    assert_response :ok
  end

  test "mine returns null without a card, and delete removes it" do
    get "/api/v1/groups/#{@group.id}/social_profiles/mine", headers: auth_headers(@member)
    assert_response :ok
    assert_equal "null", response.body

    card(@member)
    delete "/api/v1/groups/#{@group.id}/social_profiles/mine", headers: auth_headers(@member)
    assert_response :no_content
    assert_not SocialProfile.exists?(group: @group, user: @member)
  end

  test "an OAuth token reads with social_profile:read and drafts with social_profile:write" do
    card(@member2)
    app, = create_oauth_application
    read = OauthAccessToken.issue(user: @member, application: app, scopes: %w[openid social_profile:read])
    get "/api/v1/groups/#{@group.id}/social_profiles", headers: bearer(read)
    assert_response :ok
    assert_equal 1, json_response["data"].size

    save_mine(@member, { social_profile: { headline: "from agent" } }, headers: bearer(read))
    assert_response :forbidden
    assert_equal "insufficient_scope", json_response["error"]

    write = OauthAccessToken.issue(user: @member, application: app, scopes: %w[social_profile:write])
    save_mine(@member, { social_profile: { headline: "from agent" }, publish: true }, headers: bearer(write))
    assert_response :forbidden, "the agent cannot publish"

    save_mine(@member, { social_profile: { headline: "from agent" } }, headers: bearer(write))
    assert_response :created
    assert_equal "agent", json_response["source"]
    assert_equal false, json_response["published"]

    # The member publishes on sola.day; a later agent edit drafts it again.
    save_mine(@member, { publish: true })
    assert json_response["published"]
    save_mine(@member, { social_profile: { intro: "more" } }, headers: bearer(write))
    assert_equal false, json_response["published"]
  end

  test "an OAuth token is refused on endpoints that did not opt in" do
    app, = create_oauth_application
    token = OauthAccessToken.issue(user: @owner, application: app, scopes: OauthApplication::VALID_SCOPES)
    profile = card(@member)
    post "/api/v1/social_profiles/#{profile.id}/hide", headers: bearer(token)
    assert_response :unauthorized
    get "/api/v1/activities", headers: bearer(token)
    assert_response :unauthorized
  end
end
