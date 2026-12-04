# Community profiles (design/SOCIAL_PROFILE.md §3).
#
# Reading follows the group's can_view_social_profile; writing your own card
# needs an active membership — tickets alone do not count (decision §9.3).
# Managers can see and take down any card in their group.
class SocialProfilePolicy < ApplicationPolicy
  def show?
    return true if author? || manages_group?
    return false unless record.published? && !record.hidden?

    self.class.can_view_group?(user, record.group)
  end

  def create? = active_member?
  def update? = author? && active_member?
  def destroy? = author? || manages_group?
  def hide? = manages_group?

  # Shown as-is by the frontend (Api::BaseController's Pundit rescue).
  def denial_message(query, locale: :en)
    return unless %w[create? update?].include?(query.to_s) && record.group

    group = record.group.display_name.presence || record.group.name
    locale.to_s == "zh" ? "只有 #{group} 的有效成员可以创建或编辑社区名片。" :
                          "Only active members of #{group} can create or edit a community profile."
  end

  def manages_group?
    !!GroupPolicy.new(user, record.group).manage?
  end

  # The list endpoint has no record yet, only a group.
  def self.can_view_group?(user, group)
    return true if GroupPolicy.new(user, group).manage?

    case group.can_view_social_profile
    when "everyone" then true
    when "manager"  then false
    else !!user&.memberships&.active&.exists?(group: group)
    end
  end

  private

  def author? = !!(user && record.user_id == user.id)

  def active_member?
    !!user&.memberships&.active&.exists?(group: record.group)
  end
end
