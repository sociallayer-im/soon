require "test_helper"

class Api::V1::EventRolesControllerTest < ActionDispatch::IntegrationTest
  include ContentSafetyTestGateway
  test "index lists event roles" do
    owner = create_user
    cohost = create_user
    group = create_group(owner: owner)
    event = create_event(group: group, owner: owner)
    event.event_roles.create!(item_id: cohost.id, item_type: "User", role: "co_host")

    get "/api/v1/events/#{event.id}/event_roles", headers: auth_headers(owner)
    assert_response :success
    assert_equal 1, json_response.size
  end

  test "create requires event manager: owner, existing EventRole holder, or group admin" do
    owner = create_user
    outsider = create_user
    group = create_group(owner: owner)
    event = create_event(group: group, owner: owner)
    target = create_user

    post "/api/v1/events/#{event.id}/event_roles",
      params: { event_role: { item_id: target.id, item_type: "User", role: "speaker" } },
      headers: auth_headers(outsider)
    assert_response :forbidden
    assert_equal 0, event.event_roles.count
  end

  test "create succeeds for the event owner" do
    owner = create_user
    group = create_group(owner: owner)
    event = create_event(group: group, owner: owner)
    target = create_user

    assert_difference "EventRole.count", 1 do
      post "/api/v1/events/#{event.id}/event_roles",
        params: { event_role: { item_id: target.id, item_type: "User", role: "speaker" } },
        headers: auth_headers(owner)
    end
    assert_response :created
  end

  test "create succeeds for a group admin who isn't the owner" do
    owner = create_user
    admin = create_user
    group = create_group(owner: owner)
    create_membership(user: admin, group: group, role: "manager")
    event = create_event(group: group, owner: owner)
    target = create_user

    post "/api/v1/events/#{event.id}/event_roles",
      params: { event_role: { item_id: target.id, item_type: "User", role: "speaker" } },
      headers: auth_headers(admin)
    assert_response :created
  end

  test "create succeeds for an existing EventRole holder" do
    owner = create_user
    cohost = create_user
    group = create_group(owner: owner)
    event = create_event(group: group, owner: owner)
    event.event_roles.create!(item_id: cohost.id, item_type: "User", role: "co_host")
    target = create_user

    post "/api/v1/events/#{event.id}/event_roles",
      params: { event_role: { item_id: target.id, item_type: "User", role: "speaker" } },
      headers: auth_headers(cohost)
    assert_response :created
  end

  test "a judge cannot manage event roles or promote themselves" do
    owner = create_user
    judge = create_user
    group = create_group(owner: owner)
    event = create_event(group: group, owner: owner)
    judge_role = event.event_roles.create!(item_id: judge.id, item_type: "User", role: "judge")

    post "/api/v1/events/#{event.id}/event_roles",
      params: { event_role: { item_id: create_user.id, item_type: "User", role: "co_host" } },
      headers: auth_headers(judge)
    assert_response :forbidden

    patch "/api/v1/events/#{event.id}/event_roles/#{judge_role.id}",
      params: { event_role: { role: "co_host" } }, headers: auth_headers(judge)
    assert_response :forbidden
    assert_equal "judge", judge_role.reload.role
  end

  test "create validates role inclusion" do
    owner = create_user
    group = create_group(owner: owner)
    event = create_event(group: group, owner: owner)
    target = create_user

    post "/api/v1/events/#{event.id}/event_roles",
      params: { event_role: { item_id: target.id, item_type: "User", role: "superadmin" } },
      headers: auth_headers(owner)
    assert_response :unprocessable_entity
  end

  test "create validates item_type inclusion" do
    owner = create_user
    group = create_group(owner: owner)
    event = create_event(group: group, owner: owner)
    target = create_user

    post "/api/v1/events/#{event.id}/event_roles",
      params: { event_role: { item_id: target.id, item_type: "widget", role: "speaker" } },
      headers: auth_headers(owner)
    assert_response :unprocessable_entity
  end

  test "create rejects a duplicate item per event" do
    owner = create_user
    group = create_group(owner: owner)
    event = create_event(group: group, owner: owner)
    target = create_user
    event.event_roles.create!(item_id: target.id, item_type: "User", role: "speaker")

    post "/api/v1/events/#{event.id}/event_roles",
      params: { event_role: { item_id: target.id, item_type: "User", role: "co_host" } },
      headers: auth_headers(owner)
    assert_response :unprocessable_entity
  end

  test "update requires event manager" do
    owner = create_user
    outsider = create_user
    group = create_group(owner: owner)
    event = create_event(group: group, owner: owner)
    target = create_user
    role = event.event_roles.create!(item_id: target.id, item_type: "User", role: "speaker")

    patch "/api/v1/events/#{event.id}/event_roles/#{role.id}",
      params: { event_role: { role: "co_host" } }, headers: auth_headers(outsider)
    assert_response :forbidden

    patch "/api/v1/events/#{event.id}/event_roles/#{role.id}",
      params: { event_role: { role: "co_host" } }, headers: auth_headers(owner)
    assert_response :success
    assert_equal "co_host", role.reload.role
  end

  test "update 404s for an unknown role" do
    owner = create_user
    group = create_group(owner: owner)
    event = create_event(group: group, owner: owner)

    patch "/api/v1/events/#{event.id}/event_roles/does-not-exist",
      params: { event_role: { role: "co_host" } }, headers: auth_headers(owner)
    assert_response :not_found
  end

  test "destroy requires event manager" do
    owner = create_user
    outsider = create_user
    group = create_group(owner: owner)
    event = create_event(group: group, owner: owner)
    target = create_user
    role = event.event_roles.create!(item_id: target.id, item_type: "User", role: "speaker")

    delete "/api/v1/events/#{event.id}/event_roles/#{role.id}", headers: auth_headers(outsider)
    assert_response :forbidden

    delete "/api/v1/events/#{event.id}/event_roles/#{role.id}", headers: auth_headers(owner)
    assert_response :no_content
  end

  test "polymorphic item_type also accepts group" do
    owner = create_user
    group = create_group(owner: owner)
    event = create_event(group: group, owner: owner)
    other_group = create_group

    post "/api/v1/events/#{event.id}/event_roles",
      params: { event_role: { item_id: other_group.id, item_type: "Group", role: "group_host" } },
      headers: auth_headers(owner)
    assert_response :created
    assert_equal "Group", json_response["item_type"]
  end

  test "a co-host added by email is linked to the account with that email" do
    owner = create_user
    event = create_event(group: create_group(owner: owner), owner: owner)
    target = create_user(nickname: "Julien")

    # Typed into the name box, as the editor's "add without an account" sends it.
    post "/api/v1/events/#{event.id}/event_roles",
      params: { event_role: { item_type: "User", role: "co_host", display_name: target.email.upcase } },
      headers: auth_headers(owner)
    assert_response :created
    role = event.event_roles.last
    assert_equal target.id, role.item_id
    assert_equal "Julien", role.display_name
    assert_equal target.email.upcase, role.email

    get "/api/v1/events/#{event.id}", headers: auth_headers(target)
    assert_equal true, json_response["can_edit"]
  end

  test "an email with no account stays an invite, shown by the name before the @" do
    owner = create_user
    event = create_event(group: create_group(owner: owner), owner: owner)

    post "/api/v1/events/#{event.id}/event_roles",
      params: { event_role: { item_type: "User", role: "co_host", display_name: "nobody.here@example.org" } },
      headers: auth_headers(owner)
    assert_response :created
    role = event.event_roles.last
    assert_nil role.item_id
    assert_equal "nobody.here@example.org", role.email
    assert_equal "nobody.here", role.display_name
  end

  test "an email whose account is already on the event does not collide" do
    owner = create_user
    event = create_event(group: create_group(owner: owner), owner: owner)
    target = create_user
    event.event_roles.create!(item_type: "User", item_id: target.id, role: "speaker")

    post "/api/v1/events/#{event.id}/event_roles",
      params: { event_role: { item_type: "User", role: "co_host", email: target.email, display_name: "Their name" } },
      headers: auth_headers(owner)
    assert_response :created
    role = event.event_roles.last
    assert_nil role.item_id
    assert_equal "Their name", role.display_name
  end

  test "an email given inline when creating the event links the account too" do
    owner = create_user
    group = create_group(owner: owner)
    target = create_user
    post "/api/v1/events",
      params: { event: { title: "With co-host", group_id: group.id, start_time: 1.day.from_now, end_time: 2.days.from_now, timezone: "UTC" },
                event_roles: [{ item_type: "User", role: "co_host", display_name: target.email }] },
      headers: auth_headers(owner)
    assert_response :created
    assert_equal [target.id], EventRole.where(event_id: json_response["id"]).pluck(:item_id)
  end
end
