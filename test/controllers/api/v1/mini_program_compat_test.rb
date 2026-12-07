require "test_helper"

# The Surf WeChat mini program is already in users' hands and cannot be
# updated together with the backend. These pin the contracts it relies on
# that main's registration/ticketing code does not provide on its own.
class Api::V1::MiniProgramCompatTest < ActionDispatch::IntegrationTest
  MINI = { "Referer" => "https://servicewechat.com/wx0000000000000000/1/page-frame.html" }.freeze

  setup do
    @owner = create_user
    @attendee = create_user
    @group = create_group(owner: @owner)
    @event = create_event(group: @group, owner: @owner, start_time: 1.day.from_now, end_time: 1.day.from_now + 2.hours)
    @base = "/api/v1/events/#{@event.id}/participants"
  end

  test "anyone may list attending participants; it is the public roster" do
    create_participant(event: @event, user: @attendee, status: "attending")
    create_participant(event: @event, user: create_user, status: "pending")
    get @base, params: { status: "attending", page: 1, limit: 5 }
    assert_response :success
    assert_equal [ @attendee.id ], json_response["data"].map { |row| row.dig("user", "id") }
  end

  test "organizers filter by attending and awaiting_payment and see application answers and orders" do
    form = Form.create!(title: "Apply", slug: "apply-#{SecureRandom.hex(4)}", created_by_id: @owner.id)
    field = FormField.create!(form: form, label: "Why", field_type: "text", required: false)
    @event.update!(form_id: form.id)
    applicant = create_user
    pending = create_participant(event: @event, user: applicant, status: "pending")
    submission = FormSubmission.create!(form_id: form.id, user_id: applicant.id, submitted_at: Time.current)
    FormAnswer.create!(form_submission: submission, form_field: field, value: "因为")
    ticket = create_ticket(event: @event)
    TicketItem.create!(ticket: ticket, event: @event, user: applicant, participant: pending, status: "pending",
                       amount: 100, currency: "cny", ticket_type: "event")

    get @base, params: { status: "pending" }, headers: auth_headers(@owner)
    assert_response :success
    row = json_response["data"].sole
    assert_equal [ { "label" => "Why", "value" => "因为" } ], row["application_answers"]
    assert_equal [ 100 ], row["review_tickets"].map { |t| t["amount"] }

    create_participant(event: @event, user: @attendee, status: "attending")
    get @base, params: { status: "attending" }, headers: auth_headers(@owner)
    assert_response :success
    assert_equal [ @attendee.id ], json_response["data"].map { |r| r.dig("user", "id") }

    get @base, params: { status: "awaiting_payment" }, headers: auth_headers(@owner)
    assert_response :success
    assert_equal [], json_response["data"]

    get @base, params: { status: "pending" }, headers: auth_headers(@attendee)
    assert_response :forbidden
  end

  test "team members get an entry pass and are admitted on scan" do
    @event.update!(status: "published")
    speaker = create_user
    EventRole.create!(event: @event, role: "speaker", item_type: "User", item_id: speaker.id, display_name: "嘉宾")
    get "#{@base}/ticket_pass", headers: auth_headers(speaker)
    assert_response :success
    assert_equal true, json_response["team"]
    token = json_response.fetch("token")

    post "#{@base}/check_in", params: { token: token }, headers: auth_headers(@owner)
    assert_response :success
    assert_equal true, json_response["team"]
    assert EventTeamCheckIn.exists?(event: @event, user: speaker)
    assert_equal 0, @event.participants.count
  end

  test "ticket quantity is edited as a total that includes sold units" do
    ticket = create_ticket(event: @event, quantity: 5)
    2.times do
      TicketItem.create!(ticket: ticket, event: @event, user: create_user, status: "succeeded",
                         amount: 0, ticket_type: "event")
    end
    path = "/api/v1/events/#{@event.id}/tickets/#{ticket.id}"
    patch path, params: { ticket: { total_quantity: 1 } }, headers: auth_headers(@owner), as: :json
    assert_response :unprocessable_entity
    patch path, params: { ticket: { total_quantity: 10 } }, headers: auth_headers(@owner), as: :json
    assert_response :success
    assert_equal 8, ticket.reload.quantity
    assert_equal 10, json_response["total_quantity"]
    patch path, params: { ticket: { total_quantity: nil } }, headers: auth_headers(@owner), as: :json
    assert_response :success
    assert_nil ticket.reload.quantity
  end

  test "a paid attendee leaving gets the refund-required code, in Chinese for the mini program" do
    participant = create_participant(event: @event, user: @attendee, status: "attending")
    TicketItem.create!(ticket: create_ticket(event: @event), event: @event, user: @attendee, participant: participant,
                       status: "succeeded", amount: 100, currency: "cny", ticket_type: "event",
                       payment_provider: "wechat", txhash: "wx_paid")

    delete "#{@base}/#{participant.id}", headers: auth_headers(@attendee)
    assert_response :unprocessable_entity
    assert_equal "refund required before cancel", json_response["error"]
    assert_equal "PAID_REFUND_REQUIRED", json_response["code"]

    delete "#{@base}/#{participant.id}", headers: auth_headers(@attendee).merge(MINI)
    assert_response :unprocessable_entity
    assert_equal "请先提交退出与退款申请，退款成功后会自动退出活动", json_response["error"]
    assert_equal "PAID_REFUND_REQUIRED", json_response["code"]
    assert_equal "attending", participant.reload.status
  end

  test "registration errors are Chinese only for mini program requests" do
    create_participant(event: @event, user: @attendee, status: "attending")
    post @base, headers: auth_headers(@attendee)
    assert_equal "User can only participate once per event", json_response["error"]
    post @base, headers: auth_headers(@attendee).merge(MINI)
    assert_equal "你已报名该活动", json_response["error"]
  end

  test "another user's waitlist and pending registrations stay private" do
    @event.update!(status: "published")
    create_participant(event: @event, user: @attendee, status: "waitlisted", waitlisted_at: Time.current)
    get "/api/v1/events", params: { attendee_id: @attendee.id, participant_status: "waitlisted" }, headers: auth_headers(create_user)
    assert_response :success
    assert_equal [], json_response["data"].map { |e| e["id"] }
    get "/api/v1/events", params: { attendee_id: @attendee.id, participant_status: "waitlisted" }, headers: auth_headers(@attendee)
    assert_response :success
    assert_equal [ @event.id ], json_response["data"].map { |e| e["id"] }
  end
end
