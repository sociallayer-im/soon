# Renders with `current_user:` in options. Name and avatar come from the
# user; the card itself carries no contact details (design/SOCIAL_PROFILE.md).
class SocialProfileBlueprint < Blueprinter::Base
  identifier :id

  fields :group_id, :headline, :intro, :role_tags, :field_tags, :offering, :seeking,
         :want_to_meet, :links, :source, :published_at, :created_at, :updated_at

  field(:published) { |p| p.published? }
  field(:hidden)    { |p| p.hidden? }

  association :user, blueprint: UserBlueprint

  # A list passes `manager:` and `member:` (computed once for the group) so
  # these are not two membership queries per card.
  field :can_edit do |p, options|
    user = options[:current_user]
    next false unless user && p.user_id == user.id
    options.key?(:member) ? options[:member] : SocialProfilePolicy.new(user, p).update?
  end

  field :can_manage do |p, options|
    options.key?(:manager) ? options[:manager] : SocialProfilePolicy.new(options[:current_user], p).manages_group?
  end
end
