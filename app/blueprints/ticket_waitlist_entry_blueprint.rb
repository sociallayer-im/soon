class TicketWaitlistEntryBlueprint < Blueprinter::Base
  identifier :id
  field :ticket_id
  fields :status, :notification_sent_at
  association :user, blueprint: UserBlueprint
end
