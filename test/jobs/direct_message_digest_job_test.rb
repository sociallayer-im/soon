require "test_helper"

# DirectMessageDigestJob (design/DIRECT_MESSAGES.md §5): unread for 30 minutes,
# inbox only, not muted, at most once a day, never the message text.
class DirectMessageDigestJobTest < ActiveJob::TestCase
  include ActionMailer::TestHelper

  def setup
    ENV["MESSAGES_ENABLED"] = "true"
    @alice = create_user(created_at: 2.days.ago)
    @bob   = create_user(created_at: 2.days.ago)
    group = create_group(owner: @alice)
    create_membership(user: @bob, group: group)
  end

  def teardown
    ENV.delete("MESSAGES_ENABLED")
  end

  def deliver(body = "secret text")
    DirectMessaging.deliver!(sender: @alice, recipient: @bob, body: body)
  end

  test "mails once after 30 minutes, names the sender, not the text" do
    message = deliver
    assert_no_enqueued_emails { DirectMessageDigestJob.perform_now }

    travel 31.minutes do
      assert_enqueued_emails(1) { DirectMessageDigestJob.perform_now }
      mail = DirectMessageMailer.digest(user_id: @bob.id, count: 1, sender_ids: [ @alice.id ])
      assert_equal [ @bob.email ], mail.to
      assert_includes mail.text_part.body.to_s, @alice.name
      assert_not_includes mail.text_part.body.to_s, "secret text"

      assert_no_enqueued_emails { DirectMessageDigestJob.perform_now }
    end
    assert message
  end

  test "nothing for read, muted, opted-out or request messages" do
    conversation = deliver.conversation
    member = conversation.member_for(@bob)

    member.update!(muted_at: Time.current)
    travel(31.minutes) { assert_no_enqueued_emails { DirectMessageDigestJob.perform_now } }
    member.update!(muted_at: nil, status: "request")
    travel(31.minutes) { assert_no_enqueued_emails { DirectMessageDigestJob.perform_now } }
    member.update!(status: "inbox")
    @bob.update!(dm_email: false)
    travel(31.minutes) { assert_no_enqueued_emails { DirectMessageDigestJob.perform_now } }
    @bob.update!(dm_email: true)
    member.update!(last_read_at: 1.minute.from_now)
    travel(31.minutes) { assert_no_enqueued_emails { DirectMessageDigestJob.perform_now } }
  end
end
