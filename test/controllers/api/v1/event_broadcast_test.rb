require "test_helper"

# An organizer emailing an event's registrants (EventsController#send_email).
class EventBroadcastTest < ActionDispatch::IntegrationTest
  setup do
    @owner = create_user(email: "owner@test.com")
    @manager = create_user(email: "manager@test.com")
    @group = create_group(owner: create_user)
    create_membership(user: @manager, group: @group, role: "manager")
    @event = create_event(group: @group, owner: @owner)

    @attending = create_participant(event: @event, user: create_user(email: "a@test.com"))
    @unpaid = create_participant(event: @event, user: create_user(email: "unpaid@test.com"), payment_status: "pending")
    @pending = create_participant(event: @event, user: create_user(email: "p@test.com"), status: "pending")
    @waitlisted = create_participant(event: @event, user: create_user(email: "w@test.com"), status: "waitlisted")
    create_participant(event: @event, user: create_user(email: "c@test.com"), status: "cancelled")
    create_participant(event: @event, user: create_user(email: nil, phone: "+8613800000000"))
    create_participant(event: @event, user: create_user(email: "gone@test.com", active: false))
  end

  def send_email(user, **params)
    post "/api/v1/events/#{@event.id}/send_email",
      params: { subject: "Hello", content: "Bring a laptop" }.merge(params), headers: auth_headers(user)
  end

  test "only the event owner and group admins may email registrants" do
    co_host = create_user(email: "co@test.com")
    create_event_role(event: @event, item: co_host, role: "co_host")

    [ co_host, @attending.user, create_user ].each do |user|
      send_email(user)
      assert_response :forbidden
      get "/api/v1/events/#{@event.id}/email_recipients", headers: auth_headers(user)
      assert_response :forbidden
    end

    post "/api/v1/events/#{@event.id}/send_email", params: { subject: "x", content: "y" }
    assert_response :unauthorized
  end

  test "recipient counts per audience skip unpaid, cancelled, addressless and inactive" do
    get "/api/v1/events/#{@event.id}/email_recipients", headers: auth_headers(@manager)
    assert_response :success
    assert_equal({ "attending" => 1, "pending" => 1, "waitlisted" => 1 }, json_response)
  end

  test "defaults to attending; audiences widen it; one mail per recipient" do
    assert_enqueued_emails 1 do
      perform_enqueued_jobs(only: EventBroadcastMailJob) { send_email(@owner) }
    end
    assert_equal({ "sent_count" => 1, "test" => false }, json_response)

    assert_enqueued_emails 3 do
      perform_enqueued_jobs(only: EventBroadcastMailJob) do
        send_email(@manager, audiences: %w[attending pending waitlisted])
      end
    end
    assert_equal 3, json_response["sent_count"]
  end

  test "test send goes only to the sender, whatever address is supplied" do
    assert_enqueued_emails 1 do
      send_email(@owner, test: true, test_recipient: "stranger@example.com")
    end
    assert_equal({ "sent_count" => 1, "test" => true }, json_response)
    mail_args = enqueued_jobs.last[:args].last["args"].first
    assert_equal "owner@test.com", mail_args["recipient"]
  end

  test "rejects blank content, unknown audiences and an empty audience" do
    send_email(@owner, subject: "", content: "")
    assert_response :unprocessable_entity

    send_email(@owner, audiences: %w[everyone])
    assert_response :unprocessable_entity

    @waitlisted.destroy!
    send_email(@owner, audiences: %w[waitlisted])
    assert_response :unprocessable_entity
  end

  test "the mail carries the event and escapes the organizer's text" do
    mail = EventMailer.attendee_broadcast(event_id: @event.id, subject: "Hello",
      content: "<script>x</script> see you", recipient: "a@test.com")
    assert_equal [ "a@test.com" ], mail.to
    assert_equal "Hello", mail.subject
    html = mail.html_part.body.to_s
    assert_includes html, @event.title
    assert_includes html, "&lt;script&gt;"
    assert_not_includes html, "<script>x"
    assert_includes html, "/event/detail/#{@event.id}"
  end
end
