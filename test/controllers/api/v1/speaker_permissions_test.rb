require "test_helper"

# A speaker edits the event they speak at, but not its tickets, coupons or
# roles (EventPolicy#manage_tickets? / #manage_roles?). A co-host does all of it.
class Api::V1::SpeakerPermissionsTest < ActionDispatch::IntegrationTest
  include ContentSafetyTestGateway
  def setup
    @owner = create_user
    @group = create_group(owner: @owner, nickname: "group-#{unique_suffix}")
    @event = create_event(group: @group, owner: @owner)
    @speaker = create_user
    @cohost = create_user
    create_event_role(event: @event, item: @speaker, role: "speaker")
    create_event_role(event: @event, item: @cohost, role: "co_host")
  end

  test "a speaker can still edit the event itself" do
    patch "/api/v1/events/#{@event.id}", params: { event: { title: "Retitled by the speaker" } },
      headers: auth_headers(@speaker)
    assert_response :success
    assert_equal "Retitled by the speaker", @event.reload.title
  end

  test "a speaker cannot create, change or remove tickets; a co-host can" do
    ticket = create_ticket(event: @event)

    assert_no_difference "Ticket.count" do
      post "/api/v1/events/#{@event.id}/tickets", params: { ticket: { title: "Sneaky" } },
        headers: auth_headers(@speaker)
    end
    assert_response :forbidden

    patch "/api/v1/events/#{@event.id}/tickets/#{ticket.id}", params: { ticket: { title: "Renamed" } },
      headers: auth_headers(@speaker)
    assert_response :forbidden

    delete "/api/v1/events/#{@event.id}/tickets/#{ticket.id}", headers: auth_headers(@speaker)
    assert_response :forbidden
    assert Ticket.exists?(ticket.id)

    patch "/api/v1/events/#{@event.id}/tickets/#{ticket.id}", params: { ticket: { title: "Renamed" } },
      headers: auth_headers(@cohost)
    assert_response :success
    assert_equal "Renamed", ticket.reload.title
  end

  test "a speaker cannot set or read coupons; a co-host can" do
    coupon = create_coupon(event: @event, code: "KEEP", discount_type: "amount", discount: 100)
    new_coupon = { selector_type: "code", discount_type: "ratio", discount: 1000, max_allowed_usages: 5 }

    assert_no_difference "Coupon.count" do
      post "/api/v1/tickets/set_coupon", params: { event_id: @event.id, coupons: [new_coupon] },
        headers: auth_headers(@speaker)
    end
    assert_response :forbidden

    get "/api/v1/tickets/coupons", params: { event_id: @event.id }, headers: auth_headers(@speaker)
    assert_response :forbidden
    get "/api/v1/tickets/get_coupon", params: { id: coupon.id }, headers: auth_headers(@speaker)
    assert_response :forbidden

    assert_difference "Coupon.count", 1 do
      post "/api/v1/tickets/set_coupon", params: { event_id: @event.id, coupons: [new_coupon] },
        headers: auth_headers(@cohost)
    end
    assert_response :success
  end

  test "a speaker cannot change the event's roles, their own included" do
    role = @event.event_roles.find_by(item_id: @speaker.id)

    patch "/api/v1/events/#{@event.id}/event_roles/#{role.id}", params: { event_role: { role: "co_host" } },
      headers: auth_headers(@speaker)
    assert_response :forbidden
    assert_equal "speaker", role.reload.role

    assert_no_difference "EventRole.count" do
      post "/api/v1/events/#{@event.id}/event_roles",
        params: { event_role: { item_type: "User", role: "co_host", display_name: "A friend" } },
        headers: auth_headers(@speaker)
      delete "/api/v1/events/#{@event.id}/event_roles/#{role.id}", headers: auth_headers(@speaker)
    end

    assert_difference "EventRole.count", 1 do
      post "/api/v1/events/#{@event.id}/event_roles",
        params: { event_role: { item_type: "User", role: "speaker", display_name: "Guest without an account" } },
        headers: auth_headers(@cohost)
    end
    assert_response :created
  end

  test "an email-matched speaker is held to the same limit" do
    invited = create_user(email: "invited-#{unique_suffix}@test.com")
    @event.event_roles.create!(item_type: "User", role: "speaker", display_name: "Invited", email: invited.email)

    assert EventPolicy.new(invited, @event).update?
    assert_not EventPolicy.new(invited, @event).manage_tickets?
  end

  test "the event detail tells the editor which of the two they are" do
    get "/api/v1/events/#{@event.id}", headers: auth_headers(@speaker)
    assert_equal true, json_response["can_edit"]
    assert_equal false, json_response["can_manage_tickets"]

    get "/api/v1/events/#{@event.id}", headers: auth_headers(@cohost)
    assert_equal true, json_response["can_manage_tickets"]

    get "/api/v1/events/#{@event.id}", headers: auth_headers(@owner)
    assert_equal true, json_response["can_manage_tickets"]
  end
end
