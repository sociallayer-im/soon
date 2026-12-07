class Api::V1::EventActivitiesController < Api::BaseController
  def deleted_events
    group = Group.find(params[:group_id])
    authorize group, :manage?

    scope = EventActivity.where(group_id: group.id, action: "events.delete")
                         .where.not(event_id: Event.select(:id))
    scope = scope.where(event_id: params[:event]) if params[:event].present?
    if params[:before].present?
      cursor = scope.find(params[:before])
      scope = scope.where("id < ?", cursor.id)
    end
    rows = scope.order(id: :desc).limit(51).to_a
    response.headers["Cache-Control"] = "private, no-store"
    render json: {
      data: rows.first(50).map { |row| { event_id: row.event_id, title: row.before_values["title"], deleted_at: row.created_at } },
      next_cursor: rows.size > 50 ? rows[49].id.to_s : nil
    }
  end

  def index
    event = find_event
    scope = EventActivity.where(event_id: event&.id || params[:event_id])
    if event
      authorize event, :view_activity_history?
      scope = scope.where(group_id: event.group_id, category: policy(event).activity_history_categories)
    else
      # Only managers of the historical group can read a deleted event.
      group = Group.find(scope.order(id: :desc).pick(:group_id))
      authorize group, :manage?
      scope = scope.where(group_id: group.id)
    end
    %i[category ticket_id order_id actor_id operation_id].each do |key|
      scope = scope.where(key => params[key]) if params[key].present?
    end
    scope = scope.where(action: params[:action_name]) if params[:action_name].present?
    %i[from until].each do |boundary|
      next if params[boundary].blank?
      time = Time.iso8601(params[boundary])
      scope = boundary == :from ? scope.where(created_at: time..) : scope.where(created_at: ...time)
    end
    if params[:before].present?
      cursor = scope.find(params[:before])
      scope = scope.where("(created_at, id) < (?, ?)", cursor.created_at, cursor.id)
    end
    rows = scope.order(created_at: :desc, id: :desc).limit(51).to_a
    response.headers["Cache-Control"] = "private, no-store"
    render json: { data: rows.first(50), next_cursor: rows.size > 50 ? rows[49].id.to_s : nil }
  rescue ArgumentError
    render json: { error: "Expected an ISO 8601 timestamp" }, status: :bad_request
  end

  private

  def find_event
    Event.find_by_id_or_legacy!(params[:event_id])
  rescue ActiveRecord::RecordNotFound
    nil
  end
end
