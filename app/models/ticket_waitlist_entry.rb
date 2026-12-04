class TicketWaitlistEntry < ApplicationRecord
  belongs_to :event
  belongs_to :ticket
  belongs_to :user
  belongs_to :ticket_item, optional: true

  validates :status, inclusion: { in: %w[waiting offered claimed cancelled] }

  scope :active, -> { where(status: %w[waiting offered]) }
  scope :offered, -> { where(status: "offered") }

  def record_activity!(action, actor)
    Activity.create!(item: self, initiator: actor, action: action,
      payload: { event_id: event_id, ticket_id: ticket_id, user_id: user_id })
  end

  def buyer_state
    { ticket_id: ticket_id, status: status }
  end
end
