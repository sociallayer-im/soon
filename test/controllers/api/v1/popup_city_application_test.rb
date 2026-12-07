require "test_helper"

# Asking to be a homepage pop-up city is filling in the city and dates; a
# platform admin approves (the `top` tag) or rejects; the owners are told.
class Api::V1::PopupCityApplicationTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  def setup
    @owner = create_user
    @admin = create_user(admin: true)
  end

  def create_with_details(**extra)
    post "/api/v1/groups", params: { group: { name: "city-#{unique_suffix}"[0, 20], nickname: "City",
                                              location: "Shenzhen", start_date: "2027-01-10", end_date: "2027-01-30",
                                              timezone: "Asia/Shanghai", **extra } },
                           headers: auth_headers(@owner), as: :json
    assert_response :created
    Group.find(json_response["id"])
  end

  test "creating a group with a city and dates asks, and the admins are emailed" do
    group = nil
    assert_enqueued_with(job: PopupCityRequestedMailJob) { group = create_with_details }
    assert_equal "pending", group.popup_city_status
    assert_equal "pending", json_response["popup_city_status"]
    assert_not group.group_tags.include?("top")
  end

  test "a group without the details does not ask, and editing an old dated group's bio does not either" do
    post "/api/v1/groups", params: { group: { name: "plain-#{unique_suffix}"[0, 20] } }, headers: auth_headers(@owner), as: :json
    assert_nil Group.find(json_response["id"]).popup_city_status

    old = create_group(owner: @owner, location: "Paris", start_date: "2025-01-01", end_date: "2025-02-01")
    patch "/api/v1/groups/#{old.id}", params: { group: { bio: "hello" } }, headers: auth_headers(@owner), as: :json
    assert_response :ok
    assert_nil old.reload.popup_city_status
  end

  test "an admin sees pending requests and approves one: on the homepage, owner told in app and by mail" do
    group = create_with_details
    # On this line a new group waits for the platform's own review first; its
    # pop-up city request is listed once the group itself is live.
    group.update_columns(active: true)

    get "/api/v1/groups/popup_city_applications", headers: auth_headers(@admin)
    assert_includes json_response["data"].map { |g| g["id"] }, group.id
    get "/api/v1/groups/popup_city_applications", headers: auth_headers(@owner)
    assert_response :forbidden

    post "/api/v1/groups/#{group.id}/popup_city_review", params: { decision: "approve" }, headers: auth_headers(@owner), as: :json
    assert_response :forbidden

    assert_enqueued_emails(1) do
      post "/api/v1/groups/#{group.id}/popup_city_review", params: { decision: "approve" }, headers: auth_headers(@admin), as: :json
    end
    assert_response :ok
    assert_equal "approved", json_response["popup_city_status"]
    assert_includes group.reload.group_tags, "top"
    assert Activity.exists?(receiver_id: @owner.id, item: group, action: "group/popup_city_approved")
    get "/api/v1/discover"
    assert_includes json_response["popup_cities"].map { |g| g["id"] }, group.id
  end

  test "a rejected request is asked again when the details change" do
    group = create_with_details
    post "/api/v1/groups/#{group.id}/popup_city_review", params: { decision: "reject" }, headers: auth_headers(@admin), as: :json
    assert_equal "rejected", group.reload.popup_city_status
    assert Activity.exists?(receiver_id: @owner.id, item: group, action: "group/popup_city_rejected")

    patch "/api/v1/groups/#{group.id}", params: { group: { bio: "x" } }, headers: auth_headers(@owner), as: :json
    assert_equal "rejected", group.reload.popup_city_status

    patch "/api/v1/groups/#{group.id}", params: { group: { end_date: "2027-02-05" } }, headers: auth_headers(@owner), as: :json
    assert_equal "pending", group.reload.popup_city_status
  end

  test "a group's handle cannot be changed; sending it back unchanged is fine" do
    group = create_group(owner: @owner)
    patch "/api/v1/groups/#{group.id}", params: { group: { name: "other-#{unique_suffix}"[0, 20] } }, headers: auth_headers(@owner), as: :json
    assert_response :unprocessable_entity
    patch "/api/v1/groups/#{group.id}", params: { group: { name: group.name, bio: "b" } }, headers: auth_headers(@owner), as: :json
    assert_response :ok
  end
end
