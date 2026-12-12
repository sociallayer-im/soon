# A group's floor plan and the venues on it (design: FloorPlan).
#
# GET    /groups/:group_id/floor_plan — public, like the group's venue list;
#        ?compact=1 leaves out the static layer, which pages load from art_path
# GET    /groups/:group_id/floor_plan/art?v=… — that layer as SVG, cached for good per v
# PUT    /groups/:group_id/floor_plan { floor_plan: {...} } — group managers
# DELETE /groups/:group_id/floor_plan — group managers
class Api::V1::FloorPlansController < Api::BaseController
  skip_before_action :authenticate!, only: %i[show art]
  STATIC_KEYS = %w[art texts quads circles].freeze
  before_action :set_group

  def show
    cache_when_anonymous!(max_age: 60)
    render json: payload
  end

  def art
    svg = @group.floor_plan_svg!
    return head :not_found unless svg

    # The URL names the drawing's digest, so a stored copy never goes stale;
    # any other v gets a short life so a new plan shows up soon.
    if params[:v] == FloorPlan.digest(svg)
      expires_in 1.year, public: true, immutable: true
    else
      expires_in 1.minute, public: true
    end
    response.headers["Content-Security-Policy"] = "default-src 'none'; style-src 'unsafe-inline'"
    response.headers["X-Content-Type-Options"] = "nosniff"
    render body: svg, content_type: "image/svg+xml"
  end

  def update
    authorize @group, :manage?, policy_class: GroupPolicy
    @group.update!(floor_plan: FloorPlan.normalize(params.require(:floor_plan)))
    render json: payload
  rescue FloorPlan::Invalid => e
    render_error(e.message)
  end

  def destroy
    authorize @group, :manage?, policy_class: GroupPolicy
    @group.update!(floor_plan: nil)
    head :no_content
  end

  private

  def set_group
    @group = Group.resolve!(params[:group_id])
  end

  def payload
    venues = @group.venues.where(archived: false).order(:created_at)
    plan = @group.floor_plan
    svg = @group.floor_plan_svg!
    plan = plan.except(*STATIC_KEYS) if plan && params[:compact].present?
    { group_id: @group.id, floor_plan: plan,
      art_path: svg && "/api/v1/groups/#{@group.id}/floor_plan/art?v=#{FloorPlan.digest(svg)}",
      venues: JSON.parse(VenueBlueprint.render(venues)) }
  end
end
