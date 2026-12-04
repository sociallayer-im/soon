# One person's view of a Conversation. Nullable timestamps rather than flags,
# as elsewhere: last_read_at is the read position, cleared_at hides history up
# to that moment ("delete conversation", for this person only), muted_at
# keeps the thread out of the unread badge and the email digest.
class ConversationMember < ApplicationRecord
  STATUSES = %w[inbox request].freeze

  belongs_to :conversation
  belongs_to :user

  validates :status, inclusion: { in: STATUSES }

  def request? = status == "request"
  def muted? = muted_at.present?

  # Messages this person can still see.
  def visible_messages
    scope = conversation.messages
    cleared_at ? scope.where("messages.created_at > ?", cleared_at) : scope
  end

  def unread_messages
    scope = visible_messages.where.not(sender_id: user_id).or(visible_messages.where(sender_id: nil))
    last_read_at ? scope.where("messages.created_at > ?", last_read_at) : scope
  end
end
