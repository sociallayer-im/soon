# A group asking to be shown among the homepage's pop-up cities, and a
# platform admin's answer.
#
# Asking is filling in the pop-up city details — city, start and end date —
# when the group is created or later in its settings; there is no separate
# button. An admin approves (the group gets the `top` tag, which is what the
# homepage reads) or rejects, and the group's owners hear about it in their
# notifications and by email. Changing the details after a rejection asks
# again.
#
# `groups.popup_city_status` records the request: pending, approved or
# rejected. Whether a group IS on the homepage stays the `top` tag — an admin
# can still add or remove it by hand — so #status reads the tag first.
class PopupCityApplication
  DETAIL_COLUMNS = %w[location start_date end_date featured_image_url].freeze
  DECISIONS = %w[approve reject].freeze

  def self.status(group)
    return "approved" if group.group_tags&.include?("top")

    group.popup_city_status == "approved" ? nil : group.popup_city_status
  end

  def self.complete?(group)
    group.location.present? && group.start_date.present? && group.end_date.present?
  end

  # After a group is created or updated: does this save ask (again)? Only a
  # save that touched the details does — an old group that has had dates for
  # years does not turn into an application because someone edited its bio.
  def self.record!(group)
    return if group.group_tags&.include?("top")

    touched = (group.saved_changes.keys & DETAIL_COLUMNS).any?
    if !complete?(group)
      # Details cleared while waiting: nothing left to review.
      group.update_columns(popup_city_status: nil) if group.popup_city_status == "pending" && touched
      return
    end
    return unless touched && group.popup_city_status != "pending"

    group.update_columns(popup_city_status: "pending", popup_city_requested_at: Time.current)
    PopupCityRequestedMailJob.perform_later(group_id: group.id)
  end

  def self.review!(group, decision:, reviewer:)
    raise ArgumentError, "decision must be approve or reject" unless DECISIONS.include?(decision)

    approved = decision == "approve"
    Group.transaction do
      tags = group.group_tags.to_a
      group.update_columns(
        group_tags: approved ? (tags | [ "top" ]) : (tags - [ "top" ]),
        popup_city_status: approved ? "approved" : "rejected",
        popup_city_reviewed_at: Time.current
      )
      action = approved ? "group/popup_city_approved" : "group/popup_city_rejected"
      owners(group).each do |owner|
        Activity.create!(item: group, initiator: reviewer, receiver: owner, action:,
                         payload: { group_id: group.id, group_name: group.name,
                                   group_display_name: group.display_name })
      end
    end
    owners(group).filter_map(&:email).each do |email|
      GroupMailer.popup_city_reviewed(group_id: group.id, approved:, recipient: email).deliver_later
    end
    group
  end

  def self.owners(group)
    User.where(id: group.memberships.where(role: "owner", active: true).select(:user_id), active: true)
  end
end
