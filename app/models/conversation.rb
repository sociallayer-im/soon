# A one-to-one direct-message thread (design/DIRECT_MESSAGES.md). Each pair of
# people has exactly one, keyed by their ids sorted into (low, high). Per-person
# state — inbox or request, read position, cleared, muted — lives on
# ConversationMember; the rules for who may write live in DirectMessaging.
class Conversation < ApplicationRecord
  has_many :members, class_name: "ConversationMember", dependent: :delete_all
  has_many :messages, dependent: :delete_all
  belongs_to :created_by, class_name: "User", optional: true

  validates :user_low_id, uniqueness: { scope: :user_high_id }
  validate :two_different_people

  def self.pair_ids(a_id, b_id) = [ a_id, b_id ].map(&:to_s).sort

  def self.between(a, b)
    low, high = pair_ids(a.id, b.id)
    find_by(user_low_id: low, user_high_id: high)
  end

  def user_ids = [ user_low_id, user_high_id ]

  def other_user_id(user) = user_ids.find { |id| id != user.id }

  def member_for(user) = members.detect { |m| m.user_id == user.id } || members.find_by(user_id: user.id)

  private

  def two_different_people
    errors.add(:base, "a conversation needs two different people") if user_low_id == user_high_id
  end
end
