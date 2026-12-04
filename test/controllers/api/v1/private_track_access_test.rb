require "test_helper"

class Api::V1::PrivateTrackAccessTest < ActionDispatch::IntegrationTest
  include ContentSafetyTestGateway
  setup do
    @manager = create_user
    @buyer = create_user
    @other = create_user
    @group = create_group(owner: @manager, timezone: "Asia/Hong_Kong",
      can_join_event: "ticket", can_publish_event: "ticket")
    @track = create_track(group: @group, title: "Garage", is_private: true)
    @sale = create_group_ticket_event(group: @group, owner: @manager)
    @full = create_ticket(event: @sale, title: "Full Pass")
    @buyer_pass = issue_pass(@full, @buyer)
    @other_pass = issue_pass(@full, @other)
    @manager_headers = auth_headers(@manager)
    @buyer_headers = auth_headers(@buyer)
    @other_headers = auth_headers(@other)
    @batch_path = "/api/v1/groups/#{@group.id}/group_pass_tracks"
    @start = 3.days.from_now.change(hour: 9).in_time_zone("Asia/Hong_Kong").change(hour: 1)
  end

  test "a batch grant unlocks only its selected passes and all activity entry points" do
    garage = activity(track: @track, title: "Garage workshop", visibility: "open_registration")
    ordinary = activity(title: "Ordinary workshop")
    paid_event = activity(track: @track, title: "Garage paid workshop", visibility: "unlisted")
    ticket = create_ticket(event: paid_event, quantity: 2)
    method = create_payment_method(item: ticket)

    # A legacy copy of tracks_allowed is deliberately insufficient.
    @other_pass.update!(tracks_allowed: [@track.id])
    [nil, @other_headers].each do |headers|
      get "/api/v1/events", params: {group_id: @group.id}, headers: headers
      assert_response :ok
      refute_includes json_response.fetch("data").pluck("id"), garage.id
      assert_includes json_response.fetch("data").pluck("id"), ordinary.id
      get "/api/v1/events/#{garage.id}", headers: headers
      assert_response :forbidden
    end
    get "/api/v1/groups/#{@group.id}", headers: @other_headers
    refute_includes json_response.fetch("tracks").pluck("id"), @track.id
    get "/api/v1/tracks/#{@track.id}", headers: @other_headers
    assert_response :not_found
    get "/api/v1/search", params: {keyword: "Garage workshop"}
    refute_includes json_response.fetch("events").pluck("id"), garage.id
    get "/api/v1/groups/#{@group.id}/calendar.ics"
    refute_includes response.body, garage.title
    get "/api/v1/events/#{garage.id}/calendar.ics"
    assert_response :not_found

    post "/api/v1/events/#{ordinary.id}/participants", headers: @other_headers
    assert_response :created
    post "/api/v1/events/#{garage.id}/participants", headers: @other_headers
    assert_response :forbidden
    get "/api/v1/events/#{paid_event.id}/tickets", headers: @other_headers
    assert_response :forbidden
    post rsvp_path(paid_event, ticket), params: {payment_method_id: method.id}, headers: @other_headers
    assert_response :forbidden
    assert_equal 2, ticket.reload.quantity

    patch @batch_path, params: batch_params(@buyer_pass), headers: @other_headers, as: :json
    assert_response :forbidden
    patch @batch_path, params: batch_params(@buyer_pass).merge(ticket_item_ids: [@buyer_pass.id, "missing"]), headers: @manager_headers, as: :json
    assert_response :unprocessable_entity
    assert_empty @buyer_pass.reload.private_track_ids

    day = create_ticket(event: @sale, days_allowed: [(@start + 30.days).to_date])
    day_pass = issue_pass(day, @buyer)
    post "#{@batch_path}/lookup", params: {emails: [@buyer.email, @other.email]}, headers: @manager_headers, as: :json
    assert_response :ok
    rows = json_response.fetch("recipients").to_h { |row| [row.fetch("email"), row.fetch("passes").pluck("ticket_item_id")] }
    assert_equal [@buyer_pass.id, day_pass.id].sort, rows.fetch(@buyer.email).sort
    assert_equal [@other_pass.id], rows.fetch(@other.email)

    batch = batch_params(@buyer_pass).merge(ticket_item_ids: [@buyer_pass.id, day_pass.id])
    patch @batch_path, params: batch, headers: @manager_headers, as: :json
    assert_response :ok
    assert_equal 2, json_response.fetch("passes").count { |pass| pass.fetch("changed") }
    assert @buyer_pass.ticketing_activities.exists?(action: "private_track_grant", actor: @manager)
    assert_equal [@track.id], day_pass.reload.private_track_ids
    assert_empty @other_pass.reload.private_track_ids
    get "/api/v1/events", params: {group_id: @group.id}, headers: @buyer_headers
    assert_response :ok
    assert_includes json_response.fetch("data").pluck("id"), garage.id
    get "/api/v1/events/#{paid_event.id}", headers: @buyer_headers
    assert_response :ok
    get "/api/v1/tracks/#{@track.id}", headers: @buyer_headers
    assert_response :ok
    post "/api/v1/events/#{garage.id}/participants", headers: @buyer_headers
    assert_response :created
    post rsvp_path(paid_event, ticket), params: {payment_method_id: method.id}, headers: @buyer_headers
    assert_response :success
    assert_equal "pending", json_response.fetch("ticket_item").fetch("status")
    order_id = json_response.fetch("ticket_item").fetch("id")

    patch @batch_path, params: batch_params(@buyer_pass, operation: "revoke"), headers: @manager_headers, as: :json
    assert_response :ok
    get "/api/v1/events/#{garage.id}", headers: @buyer_headers
    assert_response :forbidden
    registration = garage.participants.find_by!(user: @buyer)
    get "/api/v1/registrations/#{registration.id}", headers: @buyer_headers
    assert_response :not_found
    get "/api/v1/registrations", headers: @buyer_headers
    refute_includes json_response.fetch("data").map { |row| row.fetch("event").fetch("id") }, garage.id
    assert @buyer_pass.ticketing_activities.exists?(action: "private_track_revoke", actor: @manager)

    stripe_enabled = ENV["STRIPE_ENABLED"]
    begin
      ENV["STRIPE_ENABLED"] = "true"
      StripeGateway.stub :create_checkout_session, ->(*) { flunk "revoked pass reached Stripe" } do
        post "/api/v1/tickets/checkout_session", params: {ticket_item_id: order_id}, headers: @buyer_headers
      end
      assert_response :forbidden
    ensure
      ENV["STRIPE_ENABLED"] = stripe_enabled
    end
  end

  test "authorization and date must be on the same ticket for direct access and each recurring creation" do
    day = create_ticket(event: @sale, days_allowed: [(@start + 1.day).to_date])
    pass = issue_pass(day, @buyer)
    patch @batch_path, params: batch_params(pass), headers: @manager_headers, as: :json
    assert_response :ok

    first = activity(track: @track)
    second = activity(track: @track, start: @start + 1.day)
    get "/api/v1/events", params: {group_id: @group.id}, headers: @buyer_headers
    assert_response :ok
    listed = json_response.fetch("data").pluck("id")
    refute_includes listed, first.id
    assert_includes listed, second.id
    get "/api/v1/events/#{first.id}", headers: @buyer_headers
    assert_response :forbidden

    attrs = {group_id: @group.id, track_id: @track.id, title: "Garage build session", status: "published",
      start_time: second.start_time.iso8601, end_time: second.end_time.iso8601}
    post "/api/v1/events", params: {event: attrs}, headers: @other_headers, as: :json
    assert_response :forbidden
    post "/api/v1/events", params: {event: attrs}, headers: @buyer_headers, as: :json
    assert_response :created
    created = json_response.fetch("id")

    patch "/api/v1/events/#{created}", params: {event: {track_id: nil}}, headers: @buyer_headers, as: :json
    assert_response :forbidden
    assert_no_difference ["Recurring.count", "Event.count"] do
      post "/api/v1/recurring", params: attrs.merge(interval: "day", event_count: 2), headers: @buyer_headers, as: :json
    end
    assert_response :forbidden

    @group.update!(can_publish_event: "everyone")
    post "/api/v1/recurring", params: attrs.merge(interval: "day", event_count: 1), headers: @other_headers, as: :json
    assert_response :forbidden
    post "/api/v1/recurring", params: attrs.merge(interval: "day", event_count: 1), headers: @buyer_headers, as: :json
    assert_response :created
    recurring_id = json_response.fetch("id")
    get "/api/v1/recurring/#{recurring_id}", headers: @other_headers
    assert_response :not_found
    get "/api/v1/recurring/#{recurring_id}", headers: @buyer_headers
    assert_response :ok
  end

  test "a dedicated pass grants only Garage on new issuance, including an email invite" do
    garage_pass = create_ticket(event: @sale, title: "Garage Pass")
    path = "#{@batch_path}/tickets/#{garage_pass.id}"
    patch path, params: {private_track_ids: [@track.id]}, headers: @other_headers, as: :json
    assert_response :forbidden
    patch path, params: {private_track_ids: [@track.id]}, headers: @manager_headers, as: :json
    assert_response :ok

    buyer = create_user
    post rsvp_path(@sale, garage_pass), headers: auth_headers(buyer)
    assert_response :success
    item = TicketItem.find_by!(ticket: garage_pass, user: buyer)
    assert_equal [@track.id], item.private_track_ids
    assert_equal [@track.id], item.private_track_scope_ids
    garage = activity(track: @track)
    ordinary = activity
    post "/api/v1/events/#{ordinary.id}/participants", headers: auth_headers(buyer)
    assert_response :forbidden
    post "/api/v1/events/#{garage.id}/participants", headers: auth_headers(buyer)
    assert_response :created

    email = "garage-#{unique_suffix}@test.com"
    post "/api/v1/tickets/add_group_ticket_item", params: {group_id: @group.id, email: email, ticket_ids: [garage_pass.id]}, headers: @manager_headers, as: :json
    assert_response :ok
    invited = create_user(email: email)
    GroupInvite.auto_accept_ticket_invites_for(invited)
    assert_equal [@track.id], TicketItem.find_by!(ticket: garage_pass, user: invited).private_track_ids

    patch path, params: {private_track_ids: []}, headers: @manager_headers, as: :json
    assert_response :ok
    assert_equal [@track.id], item.reload.private_track_scope_ids
    assert_equal [@track.id], item.private_track_ids
  end

  test "revoked track access is checked again before approval or waitlist promotion" do
    approved_event = activity(track: @track, require_approval: true)
    waitlist_event = activity(track: @track, max_participant: 1, participant_count: 1)
    patch @batch_path, params: batch_params(@buyer_pass), headers: @manager_headers, as: :json
    assert_response :ok

    post "/api/v1/events/#{approved_event.id}/participants", headers: @buyer_headers
    assert_response :created
    pending = approved_event.participants.find_by!(user: @buyer)
    post "/api/v1/events/#{waitlist_event.id}/participants", headers: @buyer_headers
    assert_response :created
    waitlisted = waitlist_event.participants.find_by!(user: @buyer)
    assert_equal "waitlisted", waitlisted.status

    patch @batch_path, params: batch_params(@buyer_pass, operation: "revoke"), headers: @manager_headers, as: :json
    assert_response :ok
    post "/api/v1/events/#{approved_event.id}/participants/#{pending.id}/approve", headers: @manager_headers
    assert_response :unprocessable_entity
    waitlist_event.with_lock do
      waitlist_event.update!(participant_count: 0)
      waitlist_event.promote_waitlist!(initiator: @manager)
    end
    assert_equal "waitlisted", waitlisted.reload.status
  end

  test "existing Full Pass invitations retain their original scope and Garage is a separate pass" do
    garage = create_ticket(event: @sale, title: "Garage Pass")
    full_invite = create_group_invite(group: @group, ticket: @full, receiver_address: @buyer.email)
    early_garage_invite = create_group_invite(group: @group, ticket: garage, receiver_address: @other.email)
    garage.update!(private_track_ids: [@track.id])
    recipient = create_user
    garage_invite = create_group_invite(group: @group, ticket: garage, receiver_address: recipient.email)
    garage.update!(private_track_ids: [])
    full_invite.accept!(@buyer)
    early_garage_invite.accept!(@other)
    garage_invite.accept!(recipient)

    assert_empty TicketItem.find_by!(ticket: @full, auth_type: "invite", user: @buyer).private_track_ids
    assert_empty TicketItem.find_by!(ticket: garage, user: @other).private_track_ids
    held = TicketItem.find_by!(ticket: garage, user: recipient)
    assert_equal [@track.id], held.private_track_ids
    assert_equal [@track.id], held.private_track_scope_ids

    issue_pass(@full, recipient)
    assert_equal [@full.id, garage.id].sort, TicketItem.active_group_passes(recipient.id, @group.id).pluck(:ticket_id).sort
  end

  test "admin-imported Full and Garage passes remain distinct and cannot be claimed publicly" do
    garage = create_ticket(event: @sale, title: "Garage Pass")
    recipient = create_user

    [[@full, []], [garage, [@track.id]]].each do |pass, track_ids|
      patch "#{@batch_path}/tickets/#{pass.id}", params: {private_track_ids: track_ids, import_only: true},
        headers: @manager_headers, as: :json
      assert_response :ok
      assert_equal "hidden", json_response.fetch("status")

      post rsvp_path(@sale, pass), headers: auth_headers(recipient)
      assert_response :unprocessable_entity
      assert_equal "ticket is not on sale", json_response.fetch("error")
    end

    post "/api/v1/tickets/add_group_ticket_item",
      params: {group_id: @group.id, email: recipient.email, ticket_ids: [@full.id, garage.id]},
      headers: @manager_headers, as: :json
    assert_response :ok
    items = TicketItem.active_group_passes(recipient.id, @group.id).index_by(&:ticket_id)
    assert_equal 2, items.size
    assert_empty items.fetch(@full.id).private_track_ids
    assert_equal [@track.id], items.fetch(garage.id).private_track_ids
    assert items.values.all? { |item| item.auth_type == "invite" && item.amount.to_i.zero? }
  end

  test "provider closure and late confirmation never restore a revoked private registration" do
    @buyer_pass.update!(private_track_ids: [@track.id])
    event = activity(track: @track, max_participant: 2, participant_count: 1)
    participant = create_participant(event: event, user: @buyer, payment_status: "pending")
    ticket = create_ticket(event: event, quantity: 0)
    order = TicketItem.create!(user: @buyer, ticket: ticket, event: event, participant: participant,
      ticket_type: "event", status: "pending", payment_provider: "stripe", amount: 1000, inventory_reserved: true)
    patch @batch_path, params: batch_params(@buyer_pass, operation: "revoke"), headers: @manager_headers, as: :json
    assert_response :ok

    Ticketing::PaymentClosure.stub :check, :closed do
      PrivateTrackPaymentClosureJob.perform_now(group_id: @group.id, user_ids: [@buyer.id])
    end
    assert_equal "cancelled", order.reload.status
    assert order.private_track_payment_blocked_at
    assert_equal "cancelled", participant.reload.status
    assert_equal 0, event.reload.participant_count
    assert_equal 1, ticket.reload.quantity

    assert order.accepts_payment_confirmation?
    2.times { order.confirm_payment!(txhash: "pi_private_late", source: "webhook") }
    assert_equal "succeeded", order.reload.status
    assert_equal "pi_private_late", order.txhash
    assert_nil order.participant_id
    assert_equal "cancelled", participant.reload.status
    assert_equal 1, ticket.reload.quantity
    assert_equal 1, order.ticketing_activities.where(action: "payment_received_without_private_track_access").count
  end

  test "removed access keeps the purchaser's refund entry without exposing activity details" do
    @group.update!(self_service_ticket_refunds: true)
    event = activity(track: @track)
    participant = create_participant(event: event, user: @buyer, payment_status: "succeeded")
    ticket = create_ticket(event: event)
    order = TicketItem.create!(user: @buyer, ticket: ticket, event: event, participant: participant,
      ticket_type: "event", status: "succeeded", amount: 0)
    get "/api/v1/tickets/my_restricted_orders", headers: @other_headers
    assert_empty json_response

    get "/api/v1/tickets/my_restricted_orders", headers: @buyer_headers
    assert_response :ok
    assert_equal [order.id], json_response.pluck("id")
    assert_equal %w[id self_service_cancellation], json_response.first.keys.sort
    assert_equal "available", json_response.first.dig("self_service_cancellation", "status")

    post "/api/v1/tickets/#{order.id}/self_service_cancel", headers: @buyer_headers
    assert_response :ok
    assert_equal "cancelled", order.reload.status
  end

  test "a revoked attendee receives no update details and a redacted calendar cancellation" do
    @buyer_pass.update!(private_track_ids: [@track.id])
    event = activity(track: @track, title: "Garage confidential", content: "Private itinerary")
    args = {event_id: event.id, recipient: @buyer.email, recipient_user_id: @buyer.id}
    update = EventMailer.updated(**args).message
    assert_includes update.subject, event.title
    uid = update.attachments["invite.ics"].body.decoded.lines.find { |line| line.start_with?("UID:") }.strip

    @buyer_pass.update!(private_track_ids: [])
    assert_nil EventMailer.updated(**args).message.subject
    cancellation = EventMailer.cancelled(**args).message
    assert_equal "Private event cancelled", cancellation.subject
    calendar = cancellation.attachments["invite.ics"].body.decoded
    assert_includes calendar, "METHOD:CANCEL"
    assert_includes calendar, uid
    refute_includes calendar, event.title
    refute_includes calendar, event.content
    refute_includes calendar, "DTSTART"
  end

  private

  def issue_pass(ticket, user)
    TicketItem.create!(ticket: ticket, event: @sale, group: @group, user: user, status: "succeeded", ticket_type: "group")
  end

  def activity(start: @start, **attrs)
    create_event(group: @group, owner: @manager, start_time: start, end_time: start + 1.hour, status: "published", **attrs)
  end

  def batch_params(item, operation: "grant")
    {track_id: @track.id, ticket_item_ids: [item.id], operation: operation}
  end

  def rsvp_path(event, ticket)
    "/api/v1/events/#{event.id}/tickets/#{ticket.id}/rsvp"
  end
end
