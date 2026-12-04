require "test_helper"

class Api::V1::WeekPassInvitationTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    @owner = create_user
    @group = create_group(owner: @owner)
    @sale = create_event(group: @group, owner: @owner)
    @group.update!(group_ticket_event_id: @sale.id)
  end

  test "one invitation email lists both passes and verified signup claims them" do
    first = create_ticket(event: @sale, group_id: @group.id, ticket_type: "group", title: "Week One")
    second = create_ticket(event: @sale, group_id: @group.id, ticket_type: "group", title: "Week Two")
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

    assert_no_enqueued_jobs(only: MailDeliveryJob) do
      post "/api/v1/tickets/invite_group_passes",
        params: { group_id: @group.id, email: email.upcase, ticket_ids: ids.reverse },
        headers: auth_headers(@owner), as: :json
      assert_response :ok
    end

    AuthCode.create!(recipient: email, recipient_type: "email", context: "login", code: "123456")
    post "/api/v1/auth/verify_code", params: { email: email, code: "123456" }, as: :json
    assert_response :success
    user = User.find_by!(email: email)
    assert_equal ids.sort, TicketItem.active_group_passes(user.id, @group.id).pluck(:ticket_id).sort

    assert_no_enqueued_jobs(only: MailDeliveryJob) do
      post "/api/v1/tickets/invite_group_passes",
        params: { group_id: @group.id, email: email, ticket_ids: ids },
        headers: auth_headers(@owner), as: :json
      assert_response :ok
    end
  end
end
