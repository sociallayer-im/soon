require "test_helper"

class Api::V1::GroupPassRegistrationTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    @year = Date.current.year + 1
    @owner = create_user
    @buyer = create_user
    @group = create_group(owner: @owner, timezone: "Asia/Hong_Kong", can_join_event: "ticket")
    @sale = create_event(group: @group, owner: @owner)
    @group.update!(group_ticket_event_id: @sale.id)
    @headers = auth_headers(@buyer)
  end

  test "a group manager can replace a member's pass atomically without altering the old order" do
    full = create_ticket(event: @sale, title: "Full Pass")
    day = create_ticket(event: @sale, title: "Day Pass", days_allowed: [Date.new(@year, 12, 1)])
    post ticket_path(@sale, full), headers: @headers
    assert_response :success
    old = TicketItem.find_by!(ticket: full, user: @buyer)
    @group.add_member(@buyer.id, "member") unless @group.memberships.exists?(user: @buyer)
    path = "/api/v1/groups/#{@group.id}/members/#{@buyer.id}/group_passes"
    params = { add_ticket_ids: [day.id], revoke_ticket_item_ids: [old.id], reason: "Pass correction" }

    patch path, params: params, headers: @headers, as: :json
    assert_response :forbidden

    manager_headers = auth_headers(@owner)
    patch path, params: params.merge(add_ticket_ids: ["unknown"]), headers: manager_headers, as: :json
    assert_response :unprocessable_entity
    assert_nil old.reload.group_pass_revoked_at

    patch path, params: params, headers: manager_headers, as: :json
    assert_response :ok
    assert_equal "revoked", json_response.fetch("revocations").first.fetch("status")
    assert_equal "succeeded", old.reload.status
    assert old.group_pass_revoked_at
    assert_equal [day.id], TicketItem.active_group_passes(@buyer.id, @group.id).pluck(:ticket_id)
    assert @group.memberships.exists?(user: @buyer)
    assert old.ticketing_activities.exists?(action: "group_pass_revoked", reason: "Pass correction")

    patch path, params: params, headers: manager_headers, as: :json
    assert_response :ok
    assert_equal "already_revoked", json_response.fetch("revocations").first.fetch("status")
    assert_equal "already_held", json_response.fetch("grants").first.fetch("status")

    patch path, params: { add_ticket_ids: [full.id] }, headers: manager_headers, as: :json
    assert_response :ok
    assert_not_equal old.id, json_response.fetch("grants").first.fetch("ticket_item_id")
    assert old.reload.group_pass_revoked_at
  end

  test "two separately claimed day passes grant access to both days and no intervening date" do
    first = create_ticket(event: @sale, title: "Day One", days_allowed: [ Date.new(@year, 12, 1) ])
    last = create_ticket(event: @sale, title: "Day Three", days_allowed: [ Date.new(@year, 12, 3) ])
    [ first, last ].each do |pass|
      post ticket_path(@sale, pass), headers: @headers
      assert_response :success
    end
    post ticket_path(@sale, first), headers: @headers
    assert_response :unprocessable_entity

    # Dec 1 at 01:00 local is still Nov 30 in UTC.
    dec1 = activity_at("#{@year}-11-30T17:00:00Z")
    dec2 = activity_at("#{@year}-12-01T17:00:00Z")
    dec3 = activity_at("#{@year}-12-02T17:00:00Z")
    post "/api/v1/events/#{dec1.id}/participants", headers: @headers
    assert_response :created
    post "/api/v1/events/#{dec2.id}/participants", headers: @headers
    assert_response :forbidden

    allowed_ticket = create_ticket(event: dec3)
    post ticket_path(dec3, allowed_ticket), headers: @headers
    assert_response :success
    blocked_ticket = create_ticket(event: dec2, quantity: 4)
    post ticket_path(dec2, blocked_ticket), headers: @headers
    assert_response :forbidden
    assert_equal 4, blocked_ticket.reload.quantity

    get "/api/v1/events/#{dec3.id}", headers: @headers
    assert_response :ok
    assert_equal [ first.id.to_s, last.id.to_s ].sort, json_response.fetch("current_group_passes").pluck("id").sort
    assert_equal true, json_response["group_pass_allows_join"]
    get "/api/v1/events/#{dec3.id}", headers: auth_headers(create_user)
    assert_empty json_response.fetch("current_group_passes")
    assert_equal false, json_response["group_pass_allows_join"]

    TicketItem.find_by!(ticket: first, user: @buyer).update!(status: "refunded")
    get "/api/v1/events/#{dec1.id}", headers: @headers
    assert_response :ok
    assert_equal [ last.id.to_s ], json_response.fetch("current_group_passes").pluck("id")
    assert_equal false, json_response["group_pass_allows_join"]
    get "/api/v1/events/#{dec3.id}", headers: @headers
    assert_response :ok
    assert_equal true, json_response["group_pass_allows_join"]
  end

  test "pending and refunded passes do not grant access and open registration still works" do
    week = create_ticket(event: @sale, start_date: Date.new(@year, 12, 1), end_date: Date.new(@year, 12, 7))
    day = activity_at("#{@year}-12-01T02:00:00Z")
    order = TicketItem.create!(event: @sale, group: @group, ticket: week, user: @buyer, ticket_type: "group", status: "pending")
    path = "/api/v1/events/#{day.id}/participants"

    post path, headers: @headers
    assert_response :forbidden
    order.update!(status: "succeeded")
    post path, headers: @headers
    assert_response :created
    order.update!(status: "refunded")
    other = activity_at("#{@year}-12-02T02:00:00Z")
    post "/api/v1/events/#{other.id}/participants", headers: @headers
    assert_response :forbidden

    other.update!(visibility: "open_registration")
    post "/api/v1/events/#{other.id}/participants", headers: @headers
    assert_response :created
  end

  test "open registration allows both registration paths without a pass" do
    free_event = activity_at("#{@year}-12-01T02:00:00Z")
    ticketed_event = activity_at("#{@year}-12-02T02:00:00Z")
    [ free_event, ticketed_event ].each { |event| event.update!(visibility: "open_registration") }

    post "/api/v1/events/#{free_event.id}/participants", headers: @headers
    assert_response :created
    post ticket_path(ticketed_event, create_ticket(event: ticketed_event)), headers: @headers
    assert_response :success
  end

  test "event tickets respect member and manager scopes while the group pass sale stays open" do
    event = activity_at("#{@year}-12-01T02:00:00Z")
    ticket = create_ticket(event: event, quantity: 2)

    %w[member manager].each do |scope|
      @group.update!(can_join_event: scope)
      post ticket_path(event, ticket), headers: @headers
      assert_response :forbidden
    end
    assert_equal 2, ticket.reload.quantity

    post ticket_path(@sale, create_ticket(event: @sale)), headers: @headers
    assert_response :success
    @group.update!(can_join_event: "member")
    post ticket_path(event, ticket), headers: @headers
    assert_response :success
  end

  test "an unrestricted full pass covers all dates and incomplete ranges are rejected" do
    invalid = @sale.tickets.build(title: "Incomplete week", start_date: Date.new(@year, 12, 1))
    assert_not invalid.valid?

    full = create_ticket(event: @sale, title: "Full Pass")
    post ticket_path(@sale, full), headers: @headers
    assert_response :success

    activity = activity_at("#{@year}-12-15T02:00:00Z")
    post "/api/v1/events/#{activity.id}/participants", headers: @headers
    assert_response :created
  end

  test "a manager assigns multiple passes by ID and a retry preserves the existing role" do
    first = create_ticket(event: @sale, title: "Day One")
    second = create_ticket(event: @sale, title: "Day Two")
    create_membership(group: @group, user: @buyer, role: "manager")
    params = { group_id: @group.name, email: " #{@buyer.email.upcase} ", ticket_ids: [ first.id.to_s, second.id.to_s ] }
    path = "/api/v1/tickets/add_group_ticket_item"

    post path, params: params, headers: @headers, as: :json
    assert_response :ok
    assert_equal %w[granted granted], json_response.fetch("grants").pluck("status")
    post path, params: params, headers: @headers, as: :json
    assert_response :ok
    assert_equal %w[already_held already_held], json_response.fetch("grants").pluck("status")
    assert_equal 2, TicketItem.active_group_passes(@buyer.id, @group.id).count
    assert_equal "manager", @group.memberships.find_by!(user: @buyer).role
  end

  test "an external buyer gets every pending pass after verifying their email" do
    first = create_ticket(event: @sale, title: "Day One")
    second = create_ticket(event: @sale, title: "Day Two")
    email = "external-buyer@example.com"
    path = "/api/v1/tickets/add_group_ticket_item"
    params = { group_id: @group.id, email: email, ticket_ids: [ first.id.to_s, second.id.to_s ] }

    post path, params: params, headers: auth_headers(@owner), as: :json
    assert_response :ok
    assert_equal %w[pending_signup pending_signup], json_response.fetch("grants").pluck("status")
    post path, params: params, headers: auth_headers(@owner), as: :json
    assert_response :ok
    assert_equal 2, GroupInvite.pending_for_email(email).where(group: @group).count

    user = create_user(email: email)
    GroupInvite.auto_accept_ticket_invites_for(user)
    assert_equal [ first.id, second.id ].sort, TicketItem.active_group_passes(user.id, @group.id).pluck(:ticket_id).sort
  end

  test "one invitation email lists both passes and verified signup claims them" do
    first = create_ticket(event: @sale, title: "Week One")
    second = create_ticket(event: @sale, title: "Week Two")
    email = "new-visitor@example.com"
    ids = [first.id, second.id]

    mails = ActionMailer::Base.deliveries
    assert_difference -> { mails.size }, 1 do
      perform_enqueued_jobs(only: MailDeliveryJob) do
        post "/api/v1/tickets/invite_group_passes",
          params: { group_id: @group.id, email: email, ticket_ids: ids, message: "See you soon" },
          headers: auth_headers(@owner), as: :json
      end
      assert_response :ok
    end
    assert_equal %w[pending_signup pending_signup], json_response.fetch("grants").pluck("status")
    mail = mails.last
    assert_equal [email], mail.to
    assert_includes mail.text_part.decoded, "Week One"
    assert_includes mail.text_part.decoded, "Week Two"
    assert_includes mail.text_part.decoded, "See you soon"

    AuthCode.create!(recipient: email, recipient_type: "email", context: "login", code: "123456")
    post "/api/v1/auth/verify_code", params: { email: email, code: "123456" }, as: :json
    assert_response :success
    user = User.find_by!(email: email)
    assert_equal ids.sort, TicketItem.active_group_passes(user.id, @group.id).pluck(:ticket_id).sort
  end

  test "assignment rejects an unrelated ticket without assigning any passes" do
    pass = create_ticket(event: @sale)
    other = create_ticket(event: create_event(group: @group, owner: @owner))

    assert_no_difference("TicketItem.count") do
      post "/api/v1/tickets/add_group_ticket_item",
        params: { group_id: @group.id, email: @buyer.email, ticket_ids: [ pass.id.to_s, other.id.to_s ] },
        headers: auth_headers(@owner), as: :json
      assert_response :unprocessable_entity
    end
  end

  private

  def activity_at(value)
    start = Time.iso8601(value)
    create_event(group: @group, owner: @owner, start_time: start, end_time: start + 1.hour, status: "published")
  end

  def ticket_path(event, ticket)
    "/api/v1/events/#{event.id}/tickets/#{ticket.id}/rsvp"
  end
end
