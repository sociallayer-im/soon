require "test_helper"

# UserMerger and direct messages: threads follow the surviving account, two
# threads with the same person become one, a thread between the two merged
# accounts goes.
class UserMergerMessagesTest < ActiveSupport::TestCase
  def setup
    @from  = create_user(created_at: 2.days.ago)
    @into  = create_user(created_at: 2.days.ago)
    @carol = create_user(created_at: 2.days.ago)
    @dave  = create_user(created_at: 2.days.ago)
    [ @from, @into, @carol, @dave ].each { |u| u.update!(dm_policy: "everyone") }
  end

  test "threads are re-keyed, merged and dropped" do
    travel_to(2.minutes.ago) { DirectMessaging.deliver!(sender: @carol, recipient: @from, body: "to from") }
    DirectMessaging.deliver!(sender: @carol, recipient: @into, body: "to into")
    DirectMessaging.deliver!(sender: @dave, recipient: @from, body: "dave")
    DirectMessaging.deliver!(sender: @from, recipient: @into, body: "self")

    @into.merge_account(@from, name: :self, email: :self)

    with_carol = Conversation.between(@into, @carol)
    assert_equal [ "to from", "to into" ], with_carol.messages.order(:created_at).pluck(:body)
    low, high = Conversation.pair_ids(@into.id, @carol.id)
    assert_equal 1, Conversation.where(user_low_id: low, user_high_id: high).count
    assert_equal 1, with_carol.members.where(user: @into).count
    assert_equal [ "dave" ], Conversation.between(@into, @dave).messages.pluck(:body)
    assert ConversationMember.exists?(conversation: Conversation.between(@into, @dave), user: @into)
    assert_not Message.exists?(body: "self")
    assert_not ConversationMember.exists?(user_id: @from.id)
  end
end
