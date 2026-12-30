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
    attrs = {nickname: "测试群组", featured_image_url: "https://example.org/cover.jpg"}
    post "/api/v1/groups", params: {group: attrs}, headers: auth_headers(user)
    assert_equal "image_url", json_response["field"]
    post "/api/v1/groups", params: {group: attrs.merge(image_url: "https://example.org/avatar.jpg")}, headers: auth_headers(user)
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
  test "Surf validates each image independently without blocking legacy settings" do
    previous = ENV["SURF_GROUP_IDS"]
    ENV["SURF_GROUP_IDS"] = "*"
    host! "surf.soda.fan"
    user = create_user(nickname: "小乔")
    group = create_group(owner: user, image_url: "https://example.org/original.png")
    headers = auth_headers(user)
    path = "/api/v1/groups/#{group.id}"
    patch path, params: { group: { discussion_enabled: true } }, headers: headers
    assert_response :success
    patch path, params: { group: { featured_image_url: "https://example.org/assets/defaults/paper-1.svg" } }, headers: headers
    assert_equal "featured_image_url", json_response["field"]
    patch path, params: { group: { featured_image_url: "https://example.org/cover.jpg" } }, headers: headers
    assert_response :success
    assert_equal group.image_url, json_response["image_url"]
    patch path, params: { group: { logo_url: "https://example.org/logo.jpg" } }, headers: headers
    assert_response :success
    get path, headers: headers
    assert_equal "https://example.org/cover.jpg", json_response["featured_image_url"]
    assert_equal "https://example.org/logo.jpg", json_response["logo_url"]
  ensure
    ENV["SURF_GROUP_IDS"] = previous
  end

  test "Surf resubmission validates persisted artwork before changing review state" do
    previous = ENV["SURF_GROUP_IDS"]
    ENV["SURF_GROUP_IDS"] = "*"
    host! "surf.soda.fan"
    user = create_user(nickname: "小乔")
    group = create_group(owner: user, review_status: "rejected", active: false, review_reason: "补图")
    path = "/api/v1/groups/#{group.id}"
    headers = auth_headers(user)
    cover = "https://example.org/cover.jpg"
    avatar = "https://example.org/avatar.jpg"
    [[nil, avatar, "featured_image_url"], [cover, nil, "logo_url"],
     [cover, "https://example.org/assets/defaults/group-avatar.png", "logo_url"]].each do |image, logo, field|
      group.update_columns(featured_image_url: image, logo_url: logo, image_url: nil)
      assert_no_difference -> { group.group_review_logs.count } do
        post "#{path}/resubmit", params: { group: { featured_image_url: cover, logo_url: avatar } }, headers: headers, as: :json
        assert_response :unprocessable_entity
        assert_equal "GROUP_IMAGE_REQUIRED", json_response["code"]
        assert_equal field, json_response["field"]
      end
      assert_equal "rejected", group.reload.review_status
      assert_equal "补图", group.review_reason
    end
    group.update_columns(logo_url: nil, image_url: avatar)
    assert_difference -> { group.group_review_logs.count }, 1 do
      post "#{path}/resubmit", headers: headers
      assert_response :success
    end
    assert_equal "pending", group.reload.review_status
  ensure
    ENV["SURF_GROUP_IDS"] = previous
  end
end
