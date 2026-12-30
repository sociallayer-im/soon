require "test_helper"

class SurfGroupVisibilityTest < ActionDispatch::IntegrationTest
  test "Surf filters the directory, group details and events before pagination, including for admins" do
    previous = ENV["SURF_GROUP_IDS"]
    owner = create_user(admin: true)
    allowed = create_group(owner: owner)
    hidden = create_group(owner: owner)
    hidden_event = create_event(group: hidden, owner: owner, status: "published")
    ENV["SURF_GROUP_IDS"] = " #{allowed.id}, #{allowed.id} "
    OauthConfig.stub(:provider, "surf") do
      host! "surf.juluo.xyz"
      get "/api/v1/groups/#{hidden.id}", headers: auth_headers(owner)
      assert_response :not_found
    end
    host! "surf.soda.fan"
    get "/api/v1/groups/directory", params: {limit: 1}
    assert_response :success
    assert_equal [allowed.id], json_response.fetch("data").pluck("id")
    get "/api/v1/groups/#{hidden.name}", headers: auth_headers(owner)
    assert_response :not_found
    get "/api/v1/events/#{hidden_event.id}", headers: auth_headers(owner)
    assert_response :not_found
    get "/api/v1/groups/#{hidden.id}", headers: {"X-Forwarded-Host" => "sola.day"}
    assert_response :not_found
    ENV.delete("SURF_GROUP_IDS")
    get "/api/v1/groups/directory"
    assert_response :success
    assert_empty json_response.fetch("data")
    ENV["SURF_GROUP_IDS"] = "*"
    get "/api/v1/groups/directory"
    assert_response :success
    assert_equal [allowed.id, hidden.id].sort, json_response.fetch("data").pluck("id").sort
    get "/api/v1/events/#{hidden_event.id}", headers: auth_headers(owner)
    assert_response :success
    host! "surf.soda.fan"
    host! "sola.day"
    get "/api/v1/groups/#{hidden.id}", headers: auth_headers(owner)
    assert_response :success
  ensure
    previous ? ENV["SURF_GROUP_IDS"] = previous : ENV.delete("SURF_GROUP_IDS")
  end
end

class SurfGroupCreationTest < ActionDispatch::IntegrationTest
  test "a Surf application gets a public board and stays hidden until allowlisted" do
    user = create_user(nickname: "小乔")
    host! "surf.soda.fan"
    post "/api/v1/groups", params: { group: { nickname: "测试群组" } }, headers: auth_headers(user)
    assert_response :created
    group = Group.find(json_response.fetch("id"))
    assert_equal "pending", group.review_status
    assert group.discussion_enabled?
    assert_equal "everyone", group.can_post_topic
    assert group.categories.listed.exists?(visibility: "public")
    get "/api/v1/groups/#{group.id}", headers: auth_headers(user)
    assert_response :not_found
  end
end

class SurfProfileTest < ActionDispatch::IntegrationTest
  test "a placeholder blocks publishing until a real nickname is saved without an avatar" do
    user = create_user(nickname: "706 用户")
    host! "surf.soda.fan"
    headers = auth_headers(user)
    get "/api/v1/users/me", headers: headers
    assert_equal true, json_response["nickname_required"]
    post "/api/v1/groups", params: { group: { nickname: "上海" } }, headers: headers
    assert_equal "NICKNAME_REQUIRED", json_response["code"]
    [" ", "\u200b", "706 用户", "微信用户123", "SurfUser_123"].each do |name|
      patch "/api/v1/users/me", params: { user: { nickname: name } }, headers: headers, as: :json
      assert_equal "nickname", json_response["field"], [name, response.body].inspect
    end
    patch "/api/v1/users/me", params: { user: { nickname: "706小乔" } }, headers: headers, as: :json
    assert_response :success
    get "/api/v1/users/me", headers: headers
    assert_equal "706小乔", json_response["nickname"]
    assert_equal false, json_response["nickname_required"]
  end

  test "Surf group artwork is optional and each field can change independently" do
    previous = ENV["SURF_GROUP_IDS"]
    ENV["SURF_GROUP_IDS"] = "*"
    host! "surf.soda.fan"
    user = create_user(nickname: "小乔")
    headers = auth_headers(user)
    cover = "https://example.org/cover.jpg"
    avatar = "https://example.org/avatar.jpg"
    post "/api/v1/groups", params: { group: { nickname: "单图群组", image_url: avatar } }, headers: headers
    assert_response :created
    assert_equal avatar, json_response["image_url"]
    assert json_response["featured_image_url"].blank?

    group = create_group(owner: user, review_status: "rejected", active: false, review_reason: "资料")
    path = "/api/v1/groups/#{group.id}"
    post "#{path}/resubmit", headers: headers
    assert_response :success
    assert_equal "pending", group.reload.review_status
    patch path, params: { group: { featured_image_url: cover } }, headers: headers
    assert_response :success
    assert json_response["logo_url"].blank?
    patch path, params: { group: { logo_url: avatar } }, headers: headers
    assert_response :success
    assert_equal cover, json_response["featured_image_url"]
    assert_equal avatar, json_response["logo_url"]
    patch path, params: { group: { featured_image_url: "" } }, headers: headers
    assert_response :success
    assert json_response["featured_image_url"].blank?
    assert_equal avatar, json_response["logo_url"]
  ensure
    ENV["SURF_GROUP_IDS"] = previous
  end
end
