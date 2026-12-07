require "test_helper"

# GET /handles/check: what the sign-up and group-creation screens ask while
# someone types. Each failure comes back as its own reason code, and a free
# handle here is one a save accepts.
class Api::V1::HandlesControllerTest < ActionDispatch::IntegrationTest
  def check(name, **params)
    get "/api/v1/handles/check", params: { name: name, **params }, headers: params.delete(:headers) || {}
    assert_response :ok
    json_response
  end

  test "each rule has its own reason" do
    {
      "" => "blank", "Ab_cd!" => "invalid_characters", "abc" => "too_short",
      "a" * 21 => "too_long", "-abcdef" => "hyphen_edge", "abcdef-" => "hyphen_edge",
      "abc--def" => "hyphen_repeat", "create" => "reserved", "success" => "reserved"
    }.each do |name, reason|
      body = check(name)
      assert_equal false, body["available"], name
      assert_equal reason, body["reason"], name
    end
  end

  test "a free handle is available and a save accepts it" do
    body = check("brand-new-#{unique_suffix}"[0, 20])
    assert body["available"]
    assert_nil body["reason"]
    assert Group.create!(name: body["name"]).persisted?
  end

  test "a taken handle, by a user or a group, comes with free alternatives" do
    user = create_user(name: "taken-#{unique_suffix}"[0, 14])
    group = create_group

    [ user.name, group.name ].each do |name|
      body = check(name)
      assert_equal "taken", body["reason"]
      assert_not_empty body["suggestions"]
      body["suggestions"].each { |s| assert check(s)["available"], s }
    end
  end

  test "your own handle is not taken when checking for yourself" do
    user = create_user(name: "mine-#{unique_suffix}"[0, 14])
    get "/api/v1/handles/check", params: { name: user.name, for: "user" }, headers: auth_headers(user)
    assert json_response["available"]
    assert_equal "taken", check(user.name)["reason"]
  end
end
