class Api::V1::RecurringController < Api::BaseController
  include EventPublication

  EventCancellationInProgress = Class.new(StandardError)

  # A recurring series belongs to a public event page (the "Repeating Events"
  # list on event/detail), which anonymous visitors can read — and the frontend
  # fetches it with no token both server-side and from RecurringListBtn. Without
  # this skip every anonymous view of a recurring event 500'd the whole page on
  # a 401. Mirrors events#index/#show: public read, visibility enforced below
  # rather than by requiring a session.
  skip_before_action :authenticate!, only: :show
  before_action :authenticate_optional!, only: :show

  # GET /api/v1/recurring/:id
  def show
    recurring = Recurring.find(params[:id])
    # Same rule as events#index — an anonymous viewer sees only the public,
    # non-draft occurrences; the owner and group managers still see all of them.
    # Passed in explicitly because the blueprint's association would otherwise
    # render the unfiltered `recurring.events`.
    # Each occurrence renders EventBlueprint's default view (group, place,
    # venue, owner, track, ticket prices) — preload them, or a 100-event series
    # is ~500 queries.
    events = recurring.events.list_columns
      .includes(:group, :place, { venue: :place }, :owner, :track, tickets: :payment_methods)
      .visible_to(current_user).with_track_access(current_user).order(:start_time)
    return render_not_found if events.empty? && recurring.events.where(track_id: Track.private_tracks.select(:id)).exists?

    render json: RecurringBlueprint.render(recurring, view: :with_events, visible_events: events)
  end

  # POST /api/v1/recurring
  # Creates a Recurring series plus one Event per occurrence. If a venue is
  # given, EVERY occurrence must pass the venue overlap/availability check before
  # anything is created — the whole series is created atomically or not at all.
  def create
    group = Group.find_by(id: params[:group_id])
    return render_not_found unless group
    ticket_required = group.can_publish_event == "ticket"
    authorize Event.new(group: group, owner: current_user), :create? unless ticket_required

    interval = params[:interval].to_s
    return render_error("invalid interval (day|week|month)") unless Recurring::INTERVALS.key?(interval)
    count = params[:event_count].to_i
    return render_error("event_count must be positive") unless count.positive?

    # Parse in the series' own zone (the request's timezone, else the group's,
    # else UTC): a naive "2026-07-16 18:00" then means 18:00 local (not 18:00
    # UTC), and occurrences advance in that zone so a weekly 18:00 stays 18:00
    # across a DST transition (see occurrence_starts).
    zone = resolve_zone(params[:timezone], group)
    start_time = parse_time(params[:start_time], zone)
    end_time   = parse_time(params[:end_time], zone)
    return render_error("invalid start_time/end_time") unless start_time && end_time && end_time > start_time
    duration = end_time - start_time

    occurrences = occurrence_starts(start_time, count, interval)
    attrs = event_attributes

    recurring = nil
    ActiveRecord::Base.transaction do
      venue = Venue.lock.find_by(id: params[:venue_id]) if params[:venue_id].present?
      recurring = Recurring.create!(
        start_time: start_time, end_time: occurrences.last + duration,
        interval: interval, event_count: count, timezone: zone.name
      )
      occurrences.each do |occ_start|
        event = Event.new(attrs.merge(
          group: group, owner: current_user, recurring_id: recurring.id,
          venue_id: params[:venue_id].presence, start_time: occ_start, end_time: occ_start + duration,
          timezone: zone.name
        ))
        authorize event, :create? if ticket_required || event.track_id.present?
        apply_publication_review(event, attrs[:status])
        if (error = reference_error(event, venue: venue))
          raise InvalidBooking, "#{error} (#{occ_start.to_date})"
        end
        event.save!
      end
    end

    # One notice for the series, not one per occurrence.
    first = recurring.events.order(:start_time).first
    EventReview.requested!(first, actor: current_user) if first&.status == "pending"

    render json: RecurringBlueprint.render(recurring.reload, view: :with_events), status: :created
  rescue InvalidBooking => e
    render_error(e.message)
  rescue ActiveRecord::RecordInvalid => e
    render_error(e.record.errors.full_messages.join(", "))
  end

  # PATCH /api/v1/recurring/:recurring_id
  # Updates the events in a series. selector "after" (with after_event_id) limits
  # the change to that occurrence onward; anything else updates the whole series.
  # Optional start_time_diff/end_time_diff (seconds) shift each occurrence; every
  # affected occurrence is re-checked against its venue first — its *new* venue if
  # venue_id is given, otherwise the venue it already has (a time-only shift on a
  # series that already has a venue must still respect that venue's hours; it used
  # to only check when venue_id was explicitly re-sent, silently allowing a
  # time-only edit to move a series into a slot its own venue is closed for).
  def update
    events = selected_events(params[:recurring_id], selector: params[:selector], pivot_id: params[:after_event_id])
    return if performed?

    start_diff = params[:start_time_diff].to_i
    end_diff   = params[:end_time_diff].to_i

    attrs = event_attributes
    return render_error("use the cancellation endpoint") if %w[cancelling cancelled].include?(attrs[:status])

    ActiveRecord::Base.transaction do
      events.sort_by(&:id).each(&:lock!)
      events.each do |event|
        authorize event, :update?
        if attrs.key?(:status) && event.cancellation_started?
          raise EventCancellationInProgress, "use the cancellation endpoint"
        end

        event.assign_attributes(attrs)
        event.start_time += start_diff.seconds if params.key?(:start_time_diff)
        event.end_time += end_diff.seconds if params.key?(:end_time_diff)
        event.venue_id = params[:venue_id] if params.key?(:venue_id)
        apply_publication_review(event)
      end

      venues = Venue.where(id: events.map(&:venue_id).compact).order(:id).lock.index_by(&:id)
      event_ids = events.map(&:id)
      events.each do |event|
        if (error = reference_error(event, venue: venues[event.venue_id], exclude_event_ids: event_ids))
          raise InvalidBooking, error
        end
      end
      events.select { |event| event.venue_id && !event.cancelled? }.group_by(&:venue_id).each_value do |bookings|
        bookings.sort_by(&:start_time).each_cons(2) do |earlier, later|
          raise InvalidBooking, "venue is already booked for this time" if earlier.end_time > later.start_time
        end
      end

      events.each do |event|
        event.save!
        if event.saved_change_to_max_participant? || event.saved_change_to_venue_id? || event.saved_change_to_status?
          event.promote_waitlist!(initiator: current_user)
        end
      end
    end

    submitted = events.select { |event| event.saved_change_to_status? && event.status == "pending" }.min_by(&:start_time)
    EventReview.requested!(submitted, actor: current_user) if submitted

    render json: RecurringBlueprint.render(Recurring.find(params[:recurring_id]), view: :with_events)
  rescue EventCancellationInProgress, InvalidBooking => e
    render_error(e.message)
  rescue ActiveRecord::RecordInvalid => e
    render_error(e.record.errors.full_messages.join(", "))
  end

  # POST /api/v1/recurring/:recurring_id/cancel
  # Soft-cancels the selected occurrences (status → cancelled). Never destroys.
  def cancel
    events = selected_events(params[:recurring_id], selector: params[:selector], pivot_id: params[:event_id])
    return if performed?
    events.each { |event| authorize event, :destroy? }

    Event.transaction do
      events.sort_by(&:id).each { |event| event.cancel_by!(current_user) }
    end
    pending = events.count { |event| event.status == "cancelling" }
    render json: { result: "ok", cancelled: events.count(&:cancelled?), cancelling: pending },
      status: pending.positive? ? :accepted : :ok
  end

  private

  # Loads the series' events (optionally from a pivot occurrence onward), oldest
  # first. Renders 404/422 and returns nil when the selection is empty/invalid.
  def selected_events(recurring_id, selector:, pivot_id:)
    recurring = Recurring.find_by(id: recurring_id)
    unless recurring
      render_not_found
      return nil
    end

    scope = recurring.events.order(:start_time)
    if selector == "after" && pivot_id.present?
      pivot = scope.find_by(id: pivot_id)
      unless pivot
        render_not_found
        return nil
      end
      scope = scope.where("start_time >= ?", pivot.start_time)
    end

    events = scope.to_a
    if events.empty?
      render_error("no events in the selection")
      return nil
    end
    events
  end

  # Advance in the start_time's own zone. On a TimeWithZone, advance(:weeks/:months)
  # preserves the wall-clock time across DST transitions (unlike adding raw
  # seconds/advancing a UTC time, which would shift a weekly 18:00 by an hour).
  def occurrence_starts(start_time, count, interval)
    unit = Recurring::INTERVALS[interval]
    Array.new(count) { |i| start_time.advance(unit => i) }
  end

  # A user-supplied time is interpreted in `zone`; an explicit offset in the
  # string still wins (Time.zone.parse honors it).
  def parse_time(value, zone)
    return nil if value.blank?
    zone.parse(value.to_s)
  rescue ArgumentError, TypeError
    nil
  end

  def resolve_zone(tzid, group = nil)
    candidate = tzid.presence || group&.timezone.presence
    (candidate && ActiveSupport::TimeZone[candidate]) || Time.find_zone!("UTC")
  end

  def event_attributes
    params.permit(:title, :content, :timezone, :status, :visibility, :place_id,
      :track_id, :meeting_url, :external_url, :max_participant, :require_approval,
      :category, :kind, :image_url, :image_note, tags: [], requirement_tags: []).to_h.symbolize_keys
  end
end
