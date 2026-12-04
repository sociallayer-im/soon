# Community profiles ("社区名片", design/SOCIAL_PROFILE.md §5).
#
#   GET    /groups/:group_id/social_profiles        list (role_tag, field_tag, q)
#   GET    /groups/:group_id/social_profiles/mine   my card, draft or not (null if none)
#   PUT    /groups/:group_id/social_profiles/mine   create or update my card
#   DELETE /groups/:group_id/social_profiles/mine   delete my card
#   GET    /social_profiles/:id                     one card
#   POST   /social_profiles/:id/hide | unhide       group managers
#   DELETE /social_profiles/:id                     author or group manager
#
# Sola Agent reads and drafts cards through OAuth (social_profile:read/write).
# A card written through a token is saved with source "agent" and as a draft
# (an edit to a published card unpublishes it): publishing is the member's
# own decision, made on sola.day (§9.7).
class Api::V1::SocialProfilesController < Api::BaseController
  include SocialProfileGate

  before_action :require_social_profile_enabled!
  skip_before_action :authenticate!, only: %i[index show]
  before_action :authenticate_optional!, only: %i[index show]
  before_action :set_group, only: %i[index mine upsert destroy_mine]
  before_action :set_profile, only: %i[show destroy hide unhide]

  oauth_scope "social_profile:read",  only: %i[index show mine]
  oauth_scope "social_profile:write", only: %i[upsert destroy_mine]

  def index
    return render_not_found unless SocialProfilePolicy.can_view_group?(current_user, @group)

    # Managers also see cards they have hidden (flagged `hidden`), or a
    # hidden card could only be found again by its URL.
    scope = (group_manager? ? @group.social_profiles.listed(include_hidden: true) : @group.social_profiles.listed).includes(:user)
    scope = scope.where("? = ANY(role_tags)", params[:role_tag].to_s) if params[:role_tag].present?
    scope = scope.where("? = ANY(field_tags)", params[:field_tag].to_s) if params[:field_tag].present?
    scope = scope.search(params[:q])

    render_collection scope.order(published_at: :desc, id: :desc),
                      blueprint: SocialProfileBlueprint, **list_options
  end

  def show
    return render_not_found unless SocialProfilePolicy.new(current_user, @profile).show?

    render_profile(@profile)
  end

  def mine
    profile = @group.social_profiles.find_by(user_id: current_user.id)
    return render json: nil unless profile

    render_profile(profile)
  end

  # PUT /groups/:group_id/social_profiles/mine
  #   { social_profile: { headline, intro, role_tags: [], field_tags: [], offering,
  #                       seeking, want_to_meet, links: {name: url} },
  #     publish: true | false }   (omitted: published state unchanged)
  def upsert
    profile = @group.social_profiles.find_or_initialize_by(user_id: current_user.id)
    authorize profile, profile.new_record? ? :create? : :update?

    profile.assign_attributes(profile_params)
    if oauth_token
      # Agent-written text never goes live on its own: even an edit to a
      # published card turns it back into a draft for the member to confirm.
      profile.source = "agent"
      profile.published_at = nil
    elsif profile_params.present?
      profile.source = "page"
    end

    unless params[:publish].nil?
      publish = ActiveModel::Type::Boolean.new.cast(params[:publish])
      if publish && oauth_token
        return render_error("publishing is confirmed by the member on sola.day", status: :forbidden)
      end
      profile.published_at = publish ? (profile.published_at || Time.current) : nil
    end

    created = profile.new_record?
    profile.save!
    render_profile(profile, status: created ? :created : :ok)
  rescue ActiveRecord::RecordInvalid => e
    render_error(e.record.errors.full_messages.join(", "))
  rescue ActiveRecord::RecordNotUnique
    # Two first saves at once; the other one won. The client retries as an update.
    render_error("profile was just created, please retry", status: :conflict)
  end

  def destroy_mine
    @group.social_profiles.where(user_id: current_user.id).delete_all
    head :no_content
  end

  def destroy
    authorize @profile
    @profile.destroy!
    head :no_content
  end

  def hide
    authorize @profile, :hide?
    @profile.update!(hidden_at: Time.current, hidden_by_id: current_user.id)
    render_profile(@profile)
  end

  def unhide
    authorize @profile, :hide?
    @profile.update!(hidden_at: nil, hidden_by_id: nil)
    render_profile(@profile)
  end

  private

  # The group switch is checked on every path, including by profile id, so
  # turning the module off closes it everywhere and not just the list.
  def set_group
    @group = Group.resolve!(params[:group_id])
    render_not_found unless @group.social_profile_enabled?
  end

  def set_profile
    @profile = SocialProfile.includes(:group, :user).find(params[:id])
    render_not_found unless @profile.group.social_profile_enabled?
  end

  def profile_params
    # Blank, not absent: Rails' JSON params wrapper adds an empty
    # social_profile key to a body that only says { publish: true }.
    return {} if params[:social_profile].blank?

    params.require(:social_profile).permit(
      :headline, :intro, :offering, :seeking, :want_to_meet,
      role_tags: [], field_tags: [], links: {}
    ).to_h
  end

  def group_manager?
    @group_manager = !!GroupPolicy.new(current_user, @group).manage? if @group_manager.nil?
    @group_manager
  end

  def list_options
    member = !!current_user&.memberships&.active&.exists?(group: @group)
    { current_user: current_user, manager: group_manager?, member: member }
  end

  def render_profile(profile, status: :ok)
    render json: SocialProfileBlueprint.render(profile, current_user: current_user), status: status
  end
end
