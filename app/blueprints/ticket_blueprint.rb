class TicketBlueprint < Blueprinter::Base
  identifier :id

  fields :title, :content, :event_id, :check_badge_class_id, :check_group_ids, :quantity, :end_time,
         :need_approval, :status, :ticket_type, :group_id, :start_date, :end_date,
         :days_allowed, :tracks_allowed, :private_track_ids, :created_at, :membership_duration_days

  view :extended do
    field :occupied_quantity do |ticket, options|
      options[:ticket_occupied_counts] ? options[:ticket_occupied_counts][ticket.id].to_i : ticket.ticket_items.where(inventory_reserved: true, released_at: nil).count
    end
    field :total_quantity do |ticket, options|
      occupied = options[:ticket_occupied_counts] ? options[:ticket_occupied_counts][ticket.id].to_i : ticket.ticket_items.where(inventory_reserved: true, released_at: nil).count
      ticket.quantity.nil? ? nil : ticket.quantity + occupied
    end
    association :payment_methods, blueprint: PaymentMethodBlueprint
  end
end
