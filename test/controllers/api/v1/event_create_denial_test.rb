require "test_helper"

# A refused event create must say why (the frontend toasts `error`), not a bare
# "Forbidden" after the person has filled in the whole form.
class Api::V1::EventCreateDenialTest < ActionDispatch::IntegrationTest
  include ContentSafetyTestGateway
  setup do
    @manager = create_user
    @user = create_user
    @group = create_group(owner: @manager, nickname: "muShenzhen", timezone: "Asia/Hong_Kong",
      can_join_event: "ticket", can_publish_event: "ticket")
    @sale = create_group_ticket_event(group: @group, owner: @manager)
    @start = 10.days.from_now.change(hour: 10)
  end

  test "no pass: says a pass is needed and to check the signed-in account" do
    create_event_as(@user)
    assert_response :forbidden
    error = json_response.fetch("error")
    assert_includes error, "Only managers and muShenzhen pass holders can create events in muShenzhen"
    assert_includes error, "signed in with the account you bought it with"
  end

  test "the message follows Accept-Language" do
    create_event_as(@user, headers: { "Accept-Language" => "zh-CN,zh;q=0.9,en;q=0.8" })
    assert_response :forbidden
    assert_includes json_response.fetch("error"), "在 muShenzhen 只有管理员和持有有效 muShenzhen 通行证的人可以创建活动"
  end

  test "a pass that does not cover the dates names the pass and its dates" do
    ticket = create_ticket(event: @sale, title: "Weekend Pass",
      start_date: (@start + 20.days).to_date, end_date: (@start + 22.days).to_date)
    TicketItem.create!(ticket: ticket, event: @sale, group: @group, user: @user, status: "succeeded", ticket_type: "group")

    create_event_as(@user)
    assert_response :forbidden
    error = json_response.fetch("error")
    assert_includes error, "doesn't cover this event's dates or track"
    assert_includes error, "Weekend Pass: #{(@start + 20.days).to_date} – #{(@start + 22.days).to_date}"
  end

  test "a covering pass still creates the event" do
    ticket = create_ticket(event: @sale, title: "Full Pass")
    TicketItem.create!(ticket: ticket, event: @sale, group: @group, user: @user, status: "succeeded", ticket_type: "group")

    create_event_as(@user)
    assert_response :created
  end

  test "member- and manager-only groups say so" do
    @group.update!(can_publish_event: "member")
    create_event_as(@user)
    assert_response :forbidden
    assert_equal "Only members of muShenzhen can create events in it.", json_response.fetch("error")

    @group.update!(can_publish_event: "manager")
    create_event_as(@user)
    assert_response :forbidden
    assert_equal "Only muShenzhen managers can create events in it.", json_response.fetch("error")
  end

  test "other refusals keep the generic Forbidden" do
    event = create_event(group: @group, owner: @manager, start_time: @start, end_time: @start + 1.hour)
    patch "/api/v1/events/#{event.id}", params: { event: { title: "x" } }, headers: auth_headers(@user)
    assert_response :forbidden
    assert_equal "Forbidden", json_response.fetch("error")
  end

  private

  def create_event_as(user, headers: {})
    post "/api/v1/events", params: {
      event: { title: "Home dinner", start_time: @start, end_time: @start + 3.hours,
               timezone: "Asia/Hong_Kong", group_id: @group.id }
    }, headers: auth_headers(user).merge(headers)
  end
end
