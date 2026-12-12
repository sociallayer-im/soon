# A group's floor plan and the venues on it (design: FloorPlan).
#
# GET    /groups/:group_id/floor_plan — public, like the group's venue list
# PUT    /groups/:group_id/floor_plan { floor_plan: {...} } — group managers
# DELETE /groups/:group_id/floor_plan — group managers
class Api::V1::FloorPlansController < Api::BaseController
  skip_before_action :authenticate!, only: %i[show]
  before_action :set_group

  def show
    cache_when_anonymous!(max_age: 60)
    render json: payload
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
    { group_id: @group.id, floor_plan: @group.floor_plan,
      venues: JSON.parse(VenueBlueprint.render(venues)) }
  end
end
