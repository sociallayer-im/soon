# The rules for direct messages (design/DIRECT_MESSAGES.md §3), in one place so
# the API, the permission probe and the tests all agree.
#
#   - Either side blocking the other stops all sending.
#   - Starting a conversation needs the recipient's dm_policy to allow it;
#     an existing conversation can always continue.
#   - A first message from someone the recipient does not "know" lands in
#     their requests; until they accept or reply, the sender gets 3 messages.
#   - Limits: 20 new conversations a day, 30 messages a minute; an account
#     younger than a day, or with neither email nor phone, can only reply.
class DirectMessaging
  POLICIES = %w[everyone community following nobody].freeze
  REQUEST_MESSAGE_CAP = 3
  NEW_CONVERSATIONS_PER_DAY = 20
  MESSAGES_PER_MINUTE = 30
  MIN_ACCOUNT_AGE = 24.hours

  class Refused < StandardError
    attr_reader :code, :status

    def initialize(code, message, status: :forbidden)
      @code = code
      @status = status
      super(message)
    end
  end

  def self.blocked?(a, b)
    Block.where(user_id: a.id, target_user_id: b.id).or(Block.where(user_id: b.id, target_user_id: a.id)).exists?
  end

  def self.follows?(follower, target)
    Follow.active.exists?(user_id: follower.id, target_type: "User", target_id: target.id)
  end

  def self.share_community?(a, b)
    Membership.active.where(user_id: a.id)
              .where(group_id: Membership.active.where(user_id: b.id).select(:group_id))
              .exists?
  end

  # Does `recipient` know `sender` well enough for a message to skip requests?
  def self.knows?(recipient, sender)
    follows?(recipient, sender) || share_community?(recipient, sender)
  end

  def self.policy_allows?(sender, recipient)
    case recipient.dm_policy
    when "everyone"  then true
    when "community" then follows?(recipient, sender) || share_community?(recipient, sender)
    when "following" then follows?(recipient, sender)
    else false
    end
  end

  # Why `sender` may not message `recipient`, or nil if they may. Checks the
  # standing rules only, not the rate limits.
  def self.refusal(sender, recipient, conversation: Conversation.between(sender, recipient))
    return Refused.new("self", "you cannot message yourself", status: :unprocessable_entity) if sender.id == recipient.id
    return Refused.new("unavailable", "this person cannot be messaged") if !recipient.active? || blocked?(sender, recipient)

    if conversation.nil?
      return Refused.new("policy", "this person only accepts messages from people they know") unless policy_allows?(sender, recipient)
      return Refused.new("new_account", "new accounts can reply but not start conversations yet") if restricted_starter?(sender)
    else
      other = conversation.member_for(recipient)
      if other&.request? && !conversation.messages.where(sender_id: recipient.id).exists? &&
         conversation.messages.where(sender_id: sender.id).count >= REQUEST_MESSAGE_CAP
        return Refused.new("awaiting_reply", "wait for a reply before sending more")
      end
    end
    nil
  end

  def self.restricted_starter?(user)
    user.created_at > MIN_ACCOUNT_AGE.ago || (user.email.blank? && user.phone.blank?)
  end

  # Sends `body` from `sender` to `recipient`, creating the conversation if
  # needed. Returns the Message. Raises Refused or ActiveRecord::RecordInvalid.
  def self.deliver!(sender:, recipient:, body:, conversation: nil)
    conversation ||= Conversation.between(sender, recipient)
    refused = refusal(sender, recipient, conversation: conversation)
    raise refused if refused

    if Message.where(sender_id: sender.id).where("created_at > ?", 1.minute.ago).count >= MESSAGES_PER_MINUTE
      raise Refused.new("rate_limited", "sending too quickly, please wait a moment", status: :too_many_requests)
    end

    Conversation.transaction do
      conversation ||= start!(sender, recipient)
      message = conversation.messages.create!(sender: sender, body: body)
      conversation.update_columns(last_message_at: message.created_at, updated_at: message.created_at)
      mine = conversation.member_for(sender)
      # Replying is accepting; and what I just sent is read by me.
      mine.update_columns(status: "inbox", last_read_at: message.created_at, updated_at: message.created_at)
      message
    end
  end

  def self.start!(sender, recipient)
    if Conversation.where(created_by_id: sender.id).where("created_at > ?", 1.day.ago).count >= NEW_CONVERSATIONS_PER_DAY
      raise Refused.new("rate_limited", "daily limit of new conversations reached", status: :too_many_requests)
    end

    low, high = Conversation.pair_ids(sender.id, recipient.id)
    conversation = Conversation.create!(user_low_id: low, user_high_id: high, created_by: sender)
    conversation.members.create!(user: sender, status: "inbox")
    conversation.members.create!(user: recipient, status: knows?(recipient, sender) ? "inbox" : "request")
    conversation.members.reset
    conversation
  rescue ActiveRecord::RecordNotUnique
    # Both people wrote first at the same moment; use the one that won.
    Conversation.between(sender, recipient) || raise
  end

  # Following someone accepts their pending request (§3.4).
  def self.accept_requests_on_follow(follower, target_id)
    conversation = Conversation.find_by(user_low_id: Conversation.pair_ids(follower.id, target_id).first,
                                        user_high_id: Conversation.pair_ids(follower.id, target_id).last)
    conversation&.members&.where(user_id: follower.id, status: "request")&.update_all(status: "inbox", updated_at: Time.current)
  end
end
