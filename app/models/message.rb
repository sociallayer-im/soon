# One direct message. Plain text; never edited. Kept when either side
# "deletes" the conversation (that only moves their cleared_at), so a report
# can always point at the original.
class Message < ApplicationRecord
  MAX_LENGTH = 2000

  belongs_to :conversation
  belongs_to :sender, class_name: "User", optional: true

  before_validation { self.body = body.to_s.strip }
  validates :body, presence: true, length: { maximum: MAX_LENGTH }
end
