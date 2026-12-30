class Api::V1::AdminStatsController < Api::BaseController
  before_action :require_platform_admin!

  def weekly
    response.headers["Cache-Control"] = "private, no-store"
    now = Time.current.in_time_zone("Asia/Shanghai")
    first = now.to_date - 6
    window = first.in_time_zone(now.time_zone)...now
    users = daily_counts(User, window)
    events = daily_counts(Event, window)
    registrations = daily_counts(Participant, window)

    days = (first..now.to_date).map do |date|
      {
        date: date.iso8601,
        users: users.fetch(date, 0),
        events: events.fetch(date, 0),
        registrations: registrations.fetch(date, 0)
      }
    end
    render json: { as_of: now.iso8601(6), days: days }
  end

  private

  def require_platform_admin!
    render_error("仅平台管理员可查看统计", status: :forbidden) unless current_user.platform_admin?
  end

  def daily_counts(model, window)
    # Rails stores created_at as a UTC timestamp without time zone. Convert only
    # for grouping, leaving the time-range predicate on the raw column.
    day = Arel.sql("DATE(created_at AT TIME ZONE 'UTC' AT TIME ZONE 'Asia/Shanghai')")
    model.where(created_at: window).group(day).count
  end
end
