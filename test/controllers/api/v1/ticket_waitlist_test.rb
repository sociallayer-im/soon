require "test_helper"

class Api::V1::TicketWaitlistTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    @owner = create_user
    @group = create_group(owner: @owner)
    @event = create_event(group: @group, owner: @owner, status: "published", max_participant: 1)
    @ticket = create_ticket(event: @event, quantity: 1)
    @method = create_payment_method(item: @ticket)
    @first = create_user
    @second = create_user
    @third = create_user
  end

  test "all waitlisted buyers are notified and the first checkout gets the last seat" do
    buy(@third)
    assert_response :success
    other_order = json_response.fetch("ticket_item").fetch("id")

    assert_no_difference "TicketItem.count", "Participant.count" do
      join_waitlist(@first)
      assert_response :created
      join_waitlist(@first)
      assert_response :success
      join_waitlist(@second)
      assert_response :created
    end
    assert_equal 2, @event.ticket_waitlist_entries.count
    history = EventActivity.where(event_id: @event.id, action: "ticket_waitlist_entries.insert")
    assert_equal [@first.id, @second.id].sort, history.pluck(:actor_id).sort

    post "/api/v1/tickets/cancel_unpaid_item", params: { ticket_item_id: other_order }, headers: auth_headers(@third)
    assert_response :success
    assert_enqueued_jobs 2, only: TicketWaitlistNotificationJob do
      TicketWaitlistJob.perform_now
    end
    assert_equal "offered", entry(@first).status
    assert_equal "offered", entry(@second).status
    message = EventMailer.ticket_waitlist_offer(entry_id: entry(@first).id,
      notified_at: entry(@first).updated_at.iso8601(6))
    assert_equal [@first.email], message.to
    assert_includes message.text_part.body.to_s, "tab=tickets"

    get "/api/v1/events/#{@event.id}", headers: auth_headers(@first)
    assert_response :success
    assert_equal "offered", json_response.dig("ticket_waitlist", "current_entry", "status")
    assert_equal false, json_response["registration_full"]
    get "/api/v1/events/#{@event.id}", headers: auth_headers(@third)
    assert_nil json_response.dig("ticket_waitlist", "current_entry")

    buy(@second)
    assert_response :success
    assert_equal "pending", json_response.dig("ticket_item", "status")
    assert_equal "claimed", entry(@second).status
    assert_equal 0, @ticket.reload.quantity
    assert_equal 1, @event.reload.participant_count

    assert_no_difference "TicketItem.count" do
      buy(@first)
      assert_response :unprocessable_entity
    end
    assert_equal "TICKET_WAITLIST_AVAILABLE", json_response["code"]
    assert_equal "waiting", entry(@first).status

    post "/api/v1/tickets/cancel_unpaid_item",
      params: { ticket_item_id: entry(@second).ticket_item_id }, headers: auth_headers(@second)
    assert_response :success
    assert_enqueued_jobs 1, only: TicketWaitlistNotificationJob do
      TicketWaitlistJob.perform_now
    end
    buy(@first)
    assert_response :success
    assert_equal "claimed", entry(@first).status
  end

  test "waitlisted buyers can check out before notifications and after thirty minutes" do
    @event.update!(max_participant: 2)
    @ticket.update!(quantity: 0)
    join_waitlist(@first)
    join_waitlist(@second)
    @ticket.update!(quantity: 2)

    buy(@second)
    assert_response :success
    assert_equal "claimed", entry(@second).status
    TicketWaitlistJob.perform_now
    assert_equal "offered", entry(@first).status

    travel 31.minutes do
      buy(@first)
      assert_response :success
      assert_equal "claimed", entry(@first).status
      assert_equal 0, @ticket.reload.quantity
    end
  end

  test "a claimed offer awaiting approval protects the seat and only starts payment after approval" do
    @ticket.update!(need_approval: true, quantity: 0)
    join_waitlist(@first)
    join_waitlist(@second)
    @ticket.update!(quantity: 2)
    TicketWaitlistJob.perform_now

    buy(@first)
    assert_response :success
    order = entry(@first).ticket_item
    assert_equal "pending", order.participant.status
    assert_equal 0, @event.reload.participant_count
    assert_operator order.reserved_until, :>, 1.hour.from_now
    buy(@second)
    assert_response :unprocessable_entity

    travel 1.hour do
      post "/api/v1/events/#{@event.id}/participants/#{order.participant_id}/approve", headers: auth_headers(@owner)
      assert_response :success
      assert_equal "attending", order.participant.reload.status
      assert_in_delta 35.minutes.from_now.to_i, order.reload.reserved_until.to_i, 5
      assert_equal 1, @event.reload.participant_count
    end
  end

  test "declining a claimed offer releases inventory and preserves the review result" do
    @ticket.update!(need_approval: true, quantity: 0)
    join_waitlist(@first)
    join_waitlist(@second)
    @ticket.update!(quantity: 1)
    TicketWaitlistJob.perform_now
    buy(@first)
    assert_response :success
    order = entry(@first).ticket_item
    participant = order.participant

    post "/api/v1/events/#{@event.id}/participants/#{participant.id}/reject", headers: auth_headers(@owner)
    assert_response :success
    assert_equal "declined", participant.reload.status
    assert_equal "cancelled", order.reload.status
    assert_equal 1, @ticket.reload.quantity
    TicketWaitlistJob.perform_now
    assert_equal "offered", entry(@second).status
  end

  test "an available ticket, free ticket, closed event and ineligible buyer do not enter the queue" do
    join_waitlist(@first)
    assert_response :unprocessable_entity
    assert_equal "TICKET_AVAILABLE", json_response["code"]

    @event.update!(status: "closed")
    join_waitlist(@first)
    assert_response :unprocessable_entity
    @event.update!(status: "published")
    @ticket.update!(check_group_ids: [@group.id], quantity: 0)
    join_waitlist(@first)
    assert_response :forbidden
    @ticket.update!(check_group_ids: [])
    @method.destroy!
    join_waitlist(@first)
    assert_response :unprocessable_entity
    assert_equal 0, @event.ticket_waitlist_entries.count
  end

  test "availability notices do not occupy capacity for other tickets and cancellation clears the list" do
    @ticket.update!(quantity: 0)
    join_waitlist(@first)
    @ticket.update!(quantity: 1)
    TicketWaitlistJob.perform_now
    free_ticket = create_ticket(event: @event, quantity: 1)
    post "/api/v1/events/#{@event.id}/tickets/#{free_ticket.id}/rsvp", headers: auth_headers(@second)
    assert_response :success
    assert_equal "waiting", entry(@first).status

    @event.update!(status: "cancelled")
    TicketWaitlistJob.perform_now
    assert_equal "cancelled", entry(@first).status
    assert_equal 1, @ticket.reload.quantity
  end

  test "the roster is organizer-only and organizers can remove notified buyers" do
    @ticket.update!(quantity: 0)
    join_waitlist(@first)
    join_waitlist(@second)
    @ticket.update!(quantity: 1)
    TicketWaitlistJob.perform_now

    roster_path = "/api/v1/events/#{@event.id}/ticket_waitlist"
    get roster_path, headers: auth_headers(@second)
    assert_response :forbidden
    get roster_path, headers: auth_headers(@owner)
    assert_response :success
    rows = json_response.fetch("data")
    assert_equal [@first.id, @second.id], rows.map { |row| row.dig("user", "id") }
    assert_equal %w[offered offered], rows.map { |row| row.fetch("status") }
    assert_not rows.first.fetch("user").key?("email")

    delete "#{roster_path}/#{entry(@first).id}", headers: auth_headers(@owner)
    assert_response :no_content
    assert_equal "cancelled", entry(@first).status
    assert_equal "offered", entry(@second).status
  end

  test "a missing required answer leaves the offer and inventory intact" do
    form = create_form
    required = create_form_field(form: form, required: true, for_admin: false)
    @event.update!(form_id: form.id)
    @ticket.update!(quantity: 0)
    join_waitlist(@first)
    assert_response :created
    @ticket.update!(quantity: 1)
    TicketWaitlistJob.perform_now

    buy(@first)
    assert_response :unprocessable_entity
    assert_equal "missing required form fields", json_response.fetch("error")
    assert_equal "offered", entry(@first).status
    assert_equal 1, @ticket.reload.quantity

    post "#{ticket_path}/rsvp", params: {
      payment_method_id: @method.id, chain: "stripe",
      answers: [{ field_id: required.id, value: "Answer" }]
    }, headers: auth_headers(@first)
    assert_response :success
    # A form alone no longer implies approval, so the answered buyer is
    # admitted (payment still outstanding) rather than put up for review.
    assert_equal "attending", json_response.dig("participant", "status")
  end

  test "candidate with two tickets under review reserves one event seat" do
    @event.update!(max_participant: 2)
    @ticket.update!(need_approval: true, quantity: 0)
    join_waitlist(@first)
    @ticket.update!(quantity: 3)
    buy(@first)
    assert_response :success
    applicant = entry(@first).ticket_item.participant
    @event.update!(max_participant: 1)

    other_ticket = create_ticket(event: @event, quantity: 1, need_approval: true)
    other_method = create_payment_method(item: other_ticket)
    post "/api/v1/events/#{@event.id}/tickets/#{other_ticket.id}/rsvp",
      params: { payment_method_id: other_method.id }, headers: auth_headers(@first)
    assert_response :success
    assert_equal 2, @event.ticket_items.where(participant: applicant).count
    assert_equal 1, @event.ticket_review_seats
    @event.update!(max_participant: 2)

    buy(@second)
    assert_response :success
    assert_equal 2, @event.ticket_review_seats
    buy(@third)
    assert_response :unprocessable_entity
    assert_equal "TICKET_WAITLIST_AVAILABLE", json_response["code"]

    post "/api/v1/events/#{@event.id}/participants/#{applicant.id}/approve", headers: auth_headers(@owner)
    assert_response :success
    assert_equal 1, @event.reload.participant_count
    assert_equal 1, @event.ticket_review_seats
    @event.ticket_items.where(participant: applicant).each do |order|
      assert_in_delta 35.minutes.from_now.to_i, order.reserved_until.to_i, 5
      assert_nil order.provider_ref
    end
  end

  test "an offer survives queue failure and retries without sending twice" do
    @ticket.update!(quantity: 0)
    join_waitlist(@first)
    @ticket.update!(quantity: 1)
    failing_enqueue = ->(*) { raise ActiveJob::EnqueueError, "queue unavailable" }
    TicketWaitlistNotificationJob.stub :perform_later, failing_enqueue do
      assert_no_enqueued_jobs(only: TicketWaitlistNotificationJob) { TicketWaitlistJob.perform_now }
    end
    assert_equal "offered", entry(@first).status
    assert_nil entry(@first).notification_sent_at

    assert_enqueued_jobs 1, only: TicketWaitlistNotificationJob do
      TicketWaitlistJob.perform_now
    end
    offer = entry(@first)
    args = [offer.id, offer.updated_at.iso8601(6)]
    assert_emails 1 do
      2.times { TicketWaitlistNotificationJob.perform_now(*args) }
    end
    assert offer.reload.notification_sent_at
    assert_no_enqueued_jobs(only: TicketWaitlistNotificationJob) { TicketWaitlistJob.perform_now }
  end

  test "checkout and waitlist both reject unpublished and ended events" do
    %w[draft pending archived closed].each do |status|
      @event.update!(status: status)
      join_waitlist(@first)
      assert_response :unprocessable_entity
      buy(@first)
      assert_response :unprocessable_entity
    end

    @event.update!(status: "published", start_time: 2.hours.ago, end_time: 1.minute.ago)
    join_waitlist(@first)
    assert_response :unprocessable_entity
    buy(@first)
    assert_response :unprocessable_entity
    assert_empty @event.ticket_items
    assert_empty @event.ticket_waitlist_entries
  end

  private

  def entry(user) = @event.ticket_waitlist_entries.find_by!(user: user)
  def ticket_path = "/api/v1/events/#{@event.id}/tickets/#{@ticket.id}"

  def join_waitlist(user)
    post "#{ticket_path}/waitlist", headers: auth_headers(user)
  end

  def buy(user)
    post "#{ticket_path}/rsvp", params: {
      payment_method_id: @method.id, chain: "stripe"
    }, headers: auth_headers(user)
  end
end
