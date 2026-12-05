class TicketItemPolicy < ApplicationPolicy
  # Refunds: the event owner, a co-host, and a manager or owner of the
  # event's group. Group-ticket orders with no event still allow that
  # group's owner.
  def refund?
    return false unless user

    event = record.event
    if event
      return true if owner?(event) || group_admin?(event.group)
      return true if event.event_roles.exists?(item_type: "User", item_id: user.id, role: "co_host")
    end
    record.ticket_type == "group" && record.group.present? &&
      record.group.memberships.active.exists?(user_id: user.id, role: "owner")
  end
end
