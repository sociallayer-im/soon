class Api::V1::CampaignsController < Api::BaseController
  include IdempotentCreation
  skip_before_action :authenticate!, only: %i[index show]
  before_action :authenticate_optional!, only: %i[index show]
  before_action :set_campaign, only: %i[show update destroy]

  def index
    scope = Campaign.publicly_visible
    if ActiveModel::Type::Boolean.new.cast(params[:mine])
      return render_error("Unauthorized", status: :unauthorized) unless current_user
      scope = Campaign.where(owner_id: current_user.id)
    end
    scope = scope.where(group_id: Group.resolve!(params[:group_id]).id) if params[:group_id].present?
    scope = scope.where(owner_id: params[:owner_id]) if params[:owner_id].present?
    if params[:city].present?
      events = Event.visible_to(current_user).where(group_id: DiscoveryCity.groups_in(params[:city]).select(:id))
      scope = scope.where(id: CampaignEvent.where(event_id: events.select(:id)).select(:campaign_id))
    end
    records, meta = paginate(scope.includes(:group).order(created_at: :desc, id: :desc))
    meta = meta.merge(owner_id: params[:owner_id]) if params[:owner_id].present?
    render json: {data: CampaignBlueprint.render_as_hash(records, current_user: current_user), meta: meta}
  end

  def show
    authorize @campaign
    render json: CampaignBlueprint.render(@campaign, current_user: current_user)
  end

  def create
    @campaign = Campaign.new(campaign_params.except(:event_ids, :positions))
    @campaign.owner = current_user
    @campaign.review_status = "pending"
    authorize @campaign
    Campaign.transaction do
      persist_campaign!
      ReviewNotifications.submitted(@campaign, applicant: current_user, cycle: "created")
    end
    render json: CampaignBlueprint.render(@campaign, current_user: current_user), status: :created
  rescue ActiveRecord::RecordInvalid => e
    render_error(e.record.errors.full_messages.join(", "))
  end

  def update
    authorize @campaign
    # The owning group and author are immutable.
    @campaign.with_lock do
      authorize @campaign
      if params.dig(:campaign, :expected_version).present? && params.dig(:campaign, :expected_version) != @campaign.updated_at.iso8601(6)
        return render_error("专题已更新，请重新打开后再编辑", status: :conflict)
      end
      @campaign.assign_attributes(campaign_params.except(:event_ids, :positions, :group_id))
      @campaign.assign_attributes(review_status: "pending", review_reason: nil, reviewed_at: nil, reviewed_by_id: nil)
      persist_campaign!
      log = @campaign.campaign_review_logs.create!(reviewer: current_user, decision: "resubmitted")
      ReviewNotifications.submitted(@campaign, applicant: current_user, cycle: log.id, note: params[:revision_note].to_s.strip.first(500))
    end
    render json: CampaignBlueprint.render_as_hash(@campaign.reload, current_user: current_user).merge(revision_note: params[:revision_note].to_s.strip.first(500))
  rescue ActiveRecord::RecordInvalid => e
    render_error(e.record.errors.full_messages.join(", "))
  end

  def destroy
    authorize @campaign
    @campaign.with_lock do
      authorize @campaign
      @campaign.destroy!
    end
    head :no_content
  end

  private

  def set_campaign
    @campaign = Campaign.find(params[:id])
  end

  def campaign_params
    params.require(:campaign).permit(:group_id, :title, :kicker, :introduction,
      :cover_url, :status, event_ids: [], positions: [], resource_links: [], media: [:type, :url])
  end

  def persist_campaign!
    Campaign.transaction do
      # Serialize edits so two replacements cannot mix their association rows.
      Campaign.where(id: @campaign.id).lock.load if @campaign.persisted?
      # Without event_ids or positions the edit keeps the events in their
      # saved order (surf-mini#3); event_ids alone is unordered.
      ids = if campaign_params.key?(:event_ids)
        campaign_params[:event_ids].uniq
      elsif @campaign.persisted?
        @campaign.campaign_events.order(:position).pluck(:event_id)
      else
        []
      end
      if params[:campaign].key?(:positions)
        positions = params[:campaign][:positions]
        invalid!("positions must contain every associated event ID exactly once") unless positions.is_a?(Array) && positions.all? { |id| id.is_a?(String) } && positions.size == ids.size && positions.uniq.size == positions.size && positions.sort == ids.sort
        ids = positions
      end
      invalid!("at most 200 events may be included") if ids.size > 200
      invalid!("published campaigns require at least one event") if @campaign.status == "published" && ids.empty?
      events = Event.where(id: ids)
      invalid!("one or more events do not exist") unless events.count == ids.size
      # Linking a public event never grants permission to edit it. Hidden
      # events may only be selected by an editor, and cannot be published here.
      events.each do |event|
        # Registration closing does not make an event private: it stays in
        # public lists (closed), so it may stay in a published campaign.
        public_event = %w[published closed].include?(event.status) && %w[normal open_registration].include?(event.visibility)
        invalid!("published campaigns may only include public published events") if @campaign.status == "published" && !public_event
        invalid!("event is not available") unless public_event || EventPolicy.new(current_user, event).update?
      end
      @campaign.save!
      if campaign_params.key?(:event_ids) || params[:campaign].key?(:positions)
        @campaign.campaign_events.destroy_all
        ids.each_with_index { |id, index| @campaign.campaign_events.create!(event_id: id, position: index) }
      end
      @campaign.update_columns(positions: ids)
    end
  end

  def invalid!(message)
    @campaign.errors.add(:base, message)
    raise ActiveRecord::RecordInvalid, @campaign
  end
end
