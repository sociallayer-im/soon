# Tells every platform administrator that a group asked to be shown among the
# homepage's pop-up cities (PopupCityApplication). Same shape as
# GroupRegisteredMailJob: the admin list is read at delivery time, and a mail
# failure never fails the save that asked.
class PopupCityRequestedMailJob < ApplicationJob
  queue_as :mailers

  def perform(group_id:)
    group = Group.find(group_id)
    return unless group.popup_city_status == "pending"

    User.admin_emails.each do |email|
      GroupMailer.popup_city_requested(group_id: group.id, recipient: email).deliver_later
    end
  end
end
