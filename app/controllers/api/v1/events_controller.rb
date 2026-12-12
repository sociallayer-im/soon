class Api::V1::EventsController < Api::BaseController
  include ContentSafetyGate
  include IdempotentCreation
  # Raised when a nested role/ticket in an atomic create is malformed; rolls the
  # whole event create back with a precise message.
  class InvalidChild < StandardError; end

  include EventPublication

  # Event browsing/pages are public — EventPolicy/visible_to still hide
  # drafts/private events from anonymous viewers.
  skip_before_action :authenticate!, only: %i[index show tag_suggestions days]
  before_action :authenticate_optional!, only: %i[index show tag_suggestions days]
  before_action :set_event, only: %i[show update destroy approve reject email_recipients send_email]
  before_action :refuse_oauth_payment_effects!, only: %i[create destroy]

  # Third-party apps acting for the user (design/SOCIAL_PROFILE.md §8.5).
  # Tickets and payments are not part of events:write.
  oauth_scope "events:read",  only: %i[index show days]
  oauth_scope "events:write", only: %i[create update destroy approve reject]

  # GET /api/v1/events — the browse/schedule listing.
  # Filters: group_id (TSID or slug), collection (upcoming|past|ongoing),
  # start_date/end_date (+timezone), search_title, tags, venue_id, track_id,
  # kind, category, pinned, skip_recurring, owner_id, attendee_id, co_host_id,
  # starred_id (each of the last four accepts a TSID or username),
  # role_name (+ role_type): co-host/speaker/host name search. Anonymous
  # → public events; with a token the response also carries
  # is_attending/is_starred/is_owner flags.
  #
  # view=schedule renders ScheduleEventBlueprint: only what a schedule card
  # draws, without the group and ticket preloads.
  def index
    cache_when_anonymous!(max_age: 30)
    if params[:view] == "schedule"
      scope = Event.select(*SCHEDULE_COLUMNS.map { |c| Event.arel_table[c] })
                   .includes(:place, { venue: :place }, :owner, :track).visible_to(current_user)
      return render_collection apply_filters(scope).with_track_access(current_user),
        blueprint: ScheduleEventBlueprint, **personalization_options
    end

    scope = Event.list_columns.includes(:group, :place, { venue: :place }, :owner, :track, :event_roles, tickets: :payment_methods).visible_to(current_user)
    scope = apply_filters(scope).with_track_access(current_user)
    render_collection scope, blueprint: EventBlueprint, **personalization_options
  end

  # Suggestions only expose tags from discoverable public events, never drafts or unlisted events.
  def tag_suggestions
    query = params[:q].to_s.strip.first(50)
    limit = params[:limit].to_i.clamp(1, 20)
    limit = 10 if params[:limit].blank?
    visible = Event.publicly_discoverable.select(:id)
    rows = Event.where(id: visible).where.not(tags: nil)
      .joins("CROSS JOIN LATERAL unnest(events.tags) AS event_tag(value)")
      .where("event_tag.value <> ''")
    # Cache candidates briefly, then re-check their visibility against live rows.
    # This avoids leaking a tag when the last public event becomes private.
    key = ["event-tag-suggestions:v1", SurfGroupVisibility.cache_key]
    candidates = Rails.cache.fetch(key, expires_in: 30.seconds, race_condition_ttl: 2.seconds) do
      rows.group("event_tag.value").order(Arel.sql("COUNT(*) DESC, event_tag.value ASC")).pluck(Arel.sql("event_tag.value"))
    end
    candidates = candidates.select { |tag| tag.downcase.include?(query.downcase) }.first(limit)
    if candidates.any?
      still_visible = Event.where(id: visible).where("events.tags && ARRAY[?]::varchar[]", candidates)
        .joins("CROSS JOIN LATERAL unnest(events.tags) AS event_tag(value)")
        .where("event_tag.value IN (?)", candidates).distinct.pluck(Arel.sql("event_tag.value"))
      candidates &= still_visible
    end
    render json: { data: candidates }
  end

  SCHEDULE_COLUMNS = %w[id title start_time end_time timezone tags pinned recurring_id external_url
                        meeting_url group_id owner_id track_id venue_id place_id].freeze

  # GET /api/v1/events/days?group_id=&start_date=&end_date=&timezone=
  # The local dates (in `timezone`) on which events start, for the schedule's
  # day strip to mark days that have events without loading the events.
  # Takes #index's filters, the same visibility rules, and the two filters the
  # schedule applies itself: joined=1 (the viewer is attending) and
  # skip_multi_day=1. The window is capped at MAX_DAYS_RANGE.
  MAX_DAYS_RANGE = 62

  def days
    zone = filter_zone
    from = (zone.parse(params[:start_date].to_s) rescue nil)
    to = (zone.parse(params[:end_date].to_s) rescue nil)
    if from.nil? || to.nil? || to < from || (to.to_date - from.to_date) > MAX_DAYS_RANGE
      return render_error("start_date and end_date are required, at most #{MAX_DAYS_RANGE} days apart", status: :bad_request)
    end

    cache_when_anonymous!(max_age: 30)
    scope = apply_filters(Event.visible_to(current_user)).with_track_access(current_user).unscope(:order)
    local = ->(column) { "(events.#{column} AT TIME ZONE 'UTC' AT TIME ZONE #{Event.connection.quote(zone.tzinfo.name)})::date" }
    if params[:joined].present?
      scope = current_user ? scope.where(id: current_user.participants.where(status: "attending").select(:event_id)) : scope.none
    end
    scope = scope.where("#{local.(:start_time)} = #{local.(:end_time)}") if params[:skip_multi_day].present?

    unless params[:overlap].present?
      return render json: { days: scope.distinct.pluck(Arel.sql("to_char(#{local.(:start_time)}, 'YYYY-MM-DD')")).sort }
    end

    # Every day of the window an event covers, not just the one it starts on.
    window = "#{Event.connection.quote(from.to_date)}::date AND #{Event.connection.quote(to.to_date)}::date"
    covered = Event.connection.select_values(<<~SQL)
      SELECT DISTINCT to_char(d, 'YYYY-MM-DD') FROM (#{scope.select(:start_time, :end_time).to_sql}) e,
        generate_series(GREATEST(#{local.(:start_time).sub("events.", "e.")}, #{Event.connection.quote(from.to_date)}::date),
                        LEAST(#{local.(:end_time).sub("events.", "e.")}, #{Event.connection.quote(to.to_date)}::date),
                        interval '1 day') AS d
      WHERE d::date BETWEEN #{window}
    SQL
    render json: { days: covered.sort }
  end

  # GET /api/v1/events/:id
  #
  # `include_participants=false` omits the attendee array (see EventBlueprint);
  # the viewer's own participant row is emitted either way, so the RSVP state
  # doesn't depend on it.
  def show
    authorize @event
    options = show_options
    view = ActiveModel::Type::Boolean.new.cast(params[:summary]) ? :default : :extended
    if view == :extended
      # :extended renders each participant's user, the roles and the tickets;
      # without this an event with 60 attendees took 68 queries.
      ActiveRecord::Associations::Preloader.new(
        records: [ @event ],
        associations: [ :group, :place, { venue: :place }, :owner, :track, :event_roles,
                        { participants: :user }, { tickets: :payment_methods } ]
      ).call
      occupied = TicketItem.where(ticket_id: @event.tickets.select(:id), inventory_reserved: true, released_at: nil).group(:ticket_id).count
      options[:ticket_occupied_counts] = Hash.new(0).merge(occupied)
    end
    render json: EventBlueprint.render(@event, view: view, **options)
  end

  # Optionally accepts `event_roles: [...]` and `tickets: [...]` alongside the
  # event. When present, the event and its children are created in one
  # transaction so a child failure can't leave a half-configured event — and a
  # retry after failure starts from a clean slate instead of duplicating
  # children against a partially-created parent.
  def create
    return unless safe_text_submission?(event_params, scene: 4)
    attrs = event_params.to_h
    group = Group.find_by(id: attrs[:group_id])
    gate_pinned!(attrs, group)
    normalize_times!(attrs, group: group)
    event = Event.new(attrs.merge(owner: current_user))
    authorize event
    apply_publication_review(event, attrs[:status])

    ActiveRecord::Base.transaction do
      error = reference_error(event)
      raise InvalidBooking, error if error
      event.save!
      apply_group_ticket_designation!(event)
      create_nested_roles!(event, params[:event_roles])
      SiteNotifications.roles_changed(event, {}, actor: current_user)
      create_nested_tickets!(event, params[:tickets], event.group_id)
      ReviewNotifications.submitted(event, applicant: current_user, cycle: "created")
    end
    notify_group_admins_of_submission(event)
    render json: EventBlueprint.render(event), status: :created
  rescue InvalidChild, InvalidBooking => e
    render_error(e.message)
  rescue ActiveRecord::RecordInvalid => e
    render_error(e.record.errors.full_messages.join(", "))
  end

  def update
    return unless safe_text_submission?(event_params, scene: 4, previous: @event)
    authorize @event
    # group_id is intentionally not updatable — moving an event into another
    # group would escape the authorization that was checked against its current
    # group. venue/track references are re-validated against the current group.
    @event.with_lock do
      attrs = event_params.to_h.except("group_id")
      return render_error("use the cancellation endpoint") if %w[cancelling cancelled].include?(attrs["status"]) || (@event.cancellation_started? && attrs.key?("status"))
      gate_pinned!(attrs, @event.group)
      normalize_times!(attrs, group: @event.group, current_tz: @event.timezone)
      @event.assign_attributes(attrs)
      # Publishing a draft/archived event is a submission, and a pending one
      # stays pending until a manager decides — regardless of endpoint.
      apply_publication_review(@event)
      if (err = reference_error(@event))
        return render_error(err)
      end
      # The role list is replaced only for someone who may manage roles: a
      # speaker edits the event, and a role list sent along with that edit is
      # left alone rather than failing the whole save (EventPolicy#manage_roles?).
      replace_roles = params.key?(:event_roles) && EventPolicy.new(current_user, @event).manage_roles?
      prior_roles = SiteNotifications.role_links(@event) if replace_roles
      @event.save!
      if replace_roles
        @event.event_roles.destroy_all
        create_nested_roles!(@event, params[:event_roles])
        SiteNotifications.roles_changed(@event, prior_roles, actor: current_user)
      end
      apply_group_ticket_designation!(@event)
      if @event.saved_change_to_max_participant? || @event.saved_change_to_venue_id? || @event.saved_change_to_status?
        @event.promote_waitlist!(initiator: current_user)
      end
      ReviewNotifications.submitted(@event, applicant: current_user)
      notify_attendees_of_update if calendar_relevant_change?
      render json: EventBlueprint.render(@event)
    end
  rescue InvalidChild => e
    render_error(e.message)
  rescue ActiveRecord::RecordInvalid => e
    render_error(e.record.errors.full_messages.join(", "))
  end

  # "Cancelling" an event must not destroy it (and cascade away every
  # participant/ticket/coupon) — it flips status to cancelled and keeps the record.
  def destroy
    authorize @event
    @event.cancel_by!(current_user)
    return render json: { status: @event.status }, status: :accepted if @event.status == "cancelling"

    head :no_content
  end

  # GET /api/v1/events/pending_approval — events awaiting review in groups the
  # caller manages (the dashboard inbox).
  def pending_approval
    managed = current_user.memberships.active.where(role: %w[manager owner]).select(:group_id)
    scope = Event.list_columns.includes(:group, :place, { venue: :place }, :owner, :track, :event_roles, tickets: :payment_methods)
                 .where(status: "pending", group_id: managed).order(:start_time)
    # An event that ended while it waited can no longer be usefully approved.
    scope = scope.where("events.end_time > ?", Time.current)
    # ?group_id= (TSID or handle) narrows the inbox to one community — the
    # community page's "Pending Requests" button. Still intersected with the
    # caller's managed groups, so naming someone else's group yields nothing.
    if params[:group_id].present?
      group = Group.find_by(id: params[:group_id]) || Group.find_by(name: params[:group_id])
      scope = scope.where(group_id: group&.id)
    end
    render_collection scope, blueprint: EventBlueprint, **personalization_options
  end

  # POST /api/v1/events/:id/approve — group manager publishes a pending event.
  def approve
    authorize @event
    @event.with_lock do
      return render_error("event is not pending approval", status: :conflict) unless @event.status == "pending"
      @event.update!(status: "published")
    end
    render json: EventBlueprint.render(@event)
  end

  # POST /api/v1/events/:id/reject { reason } — group manager turns a pending
  # event down. It is cancelled; the submitter is told, with the reason.
  def reject
    authorize @event, :approve?
    return render_error("event is not pending approval") unless @event.status == "pending"
    EventReview.reject!(@event, reviewer: current_user, reason: params[:reason])
    render json: EventBlueprint.render(@event.reload)
  end

  # GET /api/v1/events/:id/email_recipients — how many people each audience
  # in send_email would reach (only those with a usable address).
  def email_recipients
    authorize @event, :email_attendees?
    render json: EventBroadcast::AUDIENCES.index_with { |a| EventBroadcast.recipients(@event, [ a ]).size }
  end

  # POST /api/v1/events/:id/send_email { subject, content, audiences[], test }
  # — the organizer writes to the event's registrants. audiences picks from
  # attending (confirmed, paid if ticketed) / pending / waitlisted; default
  # attending. With test=true the mail goes only to the sender's own address,
  # so the preview can't be pointed at strangers.
  def send_email
    authorize @event, :email_attendees?
    subject = params[:subject].to_s.strip
    content = params[:content].to_s.strip
    return render_error("subject and content are required") if subject.blank? || content.blank?
    return render_error("subject is too long") if subject.length > 200
    return render_error("content is too long") if content.length > 20_000

    if ActiveModel::Type::Boolean.new.cast(params[:test])
      return render_error("your account has no email address") if current_user.email.blank?
      EventMailer.attendee_broadcast(event_id: @event.id, subject: subject, content: content,
        recipient: current_user.email).deliver_later
      return render json: { sent_count: 1, test: true }
    end

    audiences = Array(params[:audiences].presence || "attending").map(&:to_s)
    unknown = audiences - EventBroadcast::AUDIENCES
    return render_error("unknown audience: #{unknown.join(', ')}") if unknown.any?

    count = EventBroadcast.recipients(@event, audiences).size
    return render_error("no recipients with an email address") if count.zero?

    EventBroadcastMailJob.perform_later(event_id: @event.id, subject: subject, content: content,
      audiences: audiences)
    render json: { sent_count: count, test: false }
  end

  private

  # Creating ticket tiers, or cancelling an event that sells tickets (which
  # refunds its orders), is money: it stays on sola.day itself.
  def refuse_oauth_payment_effects!
    return unless oauth_token
    return unless action_name == "create" ? params[:tickets].present? : @event&.tickets&.exists?

    render_error("tickets and payments can only be managed on sola.day", status: :forbidden)
  end

  def set_event
    @event = Event.find_by_id_or_legacy!(params[:id])
  end

  # Narrows the browse scope by the request's filter params. Invalid dates are
  # ignored rather than 422ing — a bad filter degrades to "unfiltered".
  # The zone date filters are read in: ?timezone=, else the filtered group's,
  # else UTC — so a schedule can ask before it has loaded its group.
  def filter_zone
    ActiveSupport::TimeZone[params[:timezone].to_s] ||
      (params[:group_id].present? && ActiveSupport::TimeZone[(@filter_group ||= Group.resolve!(params[:group_id])).timezone.to_s]) ||
      Time.zone
  end

  # role_name: events with a role (co-host, speaker, host, judge) whose name
  # contains the text — the role's own display name, or the nickname/handle of
  # the account or group it is linked to. Emails are not searched.
  # role_type narrows to some roles (comma list or array of EventRole::ROLES).
  def filter_by_role_name(scope)
    pattern = "%#{EventRole.sanitize_sql_like(params[:role_name].to_s.strip)}%"
    roles = EventRole.where(<<~SQL, pattern: pattern)
      event_roles.display_name ILIKE :pattern
      OR (event_roles.item_type = 'User' AND event_roles.item_id IN
          (SELECT id FROM users WHERE nickname ILIKE :pattern OR name ILIKE :pattern))
      OR (event_roles.item_type = 'Group' AND event_roles.item_id IN
          (SELECT id FROM groups WHERE nickname ILIKE :pattern OR name ILIKE :pattern))
    SQL
    if params[:role_type].present?
      types = Array(params[:role_type]).flat_map { |t| t.to_s.split(",") }.map(&:strip) & EventRole::ROLES
      roles = types.any? ? roles.where(role: types) : roles.none
    end
    scope.where(id: roles.select(:event_id))
  end

  def apply_filters(scope)
    scope = scope.merge(Event.publicly_discoverable) if ActiveModel::Type::Boolean.new.cast(params[:browse_all])
    if params[:group_id].present?
      @filter_group ||= Group.resolve!(params[:group_id])
      scope = scope.where(group_id: @filter_group.event_group_ids)
      # Group browsing and schedules omit unlisted events even for managers.
      scope = scope.where("events.visibility IS DISTINCT FROM ?", "unlisted")
    elsif current_user && !ActiveModel::Type::Boolean.new.cast(params[:browse_all]) && params[:owner_id].blank? && params[:attendee_id].blank? && params[:city].blank? && params[:campaign_id].blank? && params[:user_id].blank? && params[:role_name].blank?
      # No group/user filter: an authenticated caller browses their own groups
      # (the pre-existing "my events" behavior); anonymous callers see all
      # public events (feeds/search). Profile-tab filters (owner_id/attendee_id)
      # must NOT be narrowed to the viewer's groups, and neither is a search
      # by role name, which looks across every event the caller can see.
      scope = scope.where(group_id: current_user.groups.select(:id))
    end

    now = Time.current
    scope = case params[:collection]
    when "upcoming" then scope.where("end_time >= ?", now).order(:start_time)
    when "past"     then scope.where("end_time < ?", now).order(start_time: :desc)
    when "ongoing"  then scope.where("start_time <= ? AND end_time >= ?", now, now).order(:start_time)
    # visible_to (applied above, in #index) already limits pending events to
    # their owner or the group's managers/owner — nothing extra to gate here.
    when "pending"  then scope.where(status: "pending").order(:start_time)
    else scope.order(:start_time)
    end

    if params[:sort] == "upcoming_first"
      now_sql = Event.connection.quote(Time.current)
      scope = scope.reorder(Arel.sql("CASE WHEN events.end_time >= #{now_sql} THEN 0 ELSE 1 END, CASE WHEN events.end_time >= #{now_sql} THEN events.start_time END ASC, events.start_time DESC, events.id ASC"))
    end

    # Profile-page tabs: events a user hosts / attends (public visibility rules
    # still apply through visible_to). Both accept a TSID or username.
    if params[:user_id].present?
      profile = User.resolve!(params[:user_id])
      scope = scope.merge(Event.agenda_for(profile).or(Event.where(owner_id: profile.id)))
    end
    if params[:owner_id].present?
      scope = scope.where(owner_id: User.resolve!(params[:owner_id]).id)
    end
    if params[:attendee_id].present?
      attendee = User.resolve!(params[:attendee_id])
      participant_status = params[:participant_status].presence || "attending"
      registrations = Participant.where(user_id: attendee.id, status: participant_status)
      # Someone else's waitlist, pending or declined registrations are theirs
      # alone; others see only confirmed (paid or free) attendance.
      unless attendee.id == current_user&.id
        registrations = participant_status == "attending" ? registrations.confirmed_public : Participant.none
      end
      scope = scope.where(id: registrations.select(:event_id))
    end
    if params[:co_host_id].present?
      co_host = User.resolve!(params[:co_host_id])
      scope = scope.where(id: EventRole.where(item_type: "User", item_id: co_host.id).select(:event_id))
    end
    scope = filter_by_role_name(scope) if params[:role_name].present?
    if params[:starred_id].present?
      starrer = User.resolve!(params[:starred_id])
      scope = scope.where(id: Comment.where(user_id: starrer.id, comment_type: "star", item_type: "Event")
                                      .visible.select(:item_id))
    end

    # An event's own city, or (for events without one) its group's.
    if params[:city].present?
      city = params[:city].to_s.strip
      scope = scope.where("events.city = :city OR events.group_id IN (:groups)", city: city, groups: Group.where(city: city).select(:id))
    end
    scope = scope.where(id: CampaignEvent.where(campaign_id: params[:campaign_id]).select(:event_id)) if params[:campaign_id].present?
    scope = scope.where(venue_id: params[:venue_id]) if params[:venue_id].present?
    scope = scope.where(track_id: params[:track_id]) if params[:track_id].present?
    scope = scope.where(kind: params[:kind])         if params[:kind].present?
    scope = scope.where(category: params[:category]) if params[:category].present?
    scope = scope.where(pinned: true)                if params[:pinned].present?
    scope = scope.where(recurring_id: nil)           if params[:skip_recurring].present?
    # Title search uses the global search's matching (short Latin keywords
    # match whole words). With no collection it searches upcoming and ended
    # together, ranked like global search: upcoming first, best match first.
    if params[:search_title].present?
      search = SiteSearch.new(params[:search_title])
      scope = search.match_titles(scope)
      scope = scope.reorder(search.event_order) if params[:collection].blank?
    end
    scope = scope.where("events.tags @> ARRAY[?]::varchar[]", params[:tag].to_s.strip) if params[:tag].present?
    if params[:tags].present?
      scope = scope.where("tags && ARRAY[?]::varchar[]", Array(params[:tags]))
    end

    # Date-window filter, interpreted in the request's timezone (else UTC) so
    # "events on the 16th" means the 16th where the viewer/group is.
    # overlap=1 keeps events that started before the window but are still on
    # in it (a schedule's multi-day events); otherwise the window is on start.
    zone = filter_zone
    if params[:start_date].present? && (from = zone.parse(params[:start_date].to_s) rescue nil)
      column = params[:overlap].present? ? "end_time" : "start_time"
      scope = scope.where("events.#{column} >= ?", from.beginning_of_day)
    end
    if params[:end_date].present? && (to = zone.parse(params[:end_date].to_s) rescue nil)
      scope = scope.where("events.start_time <= ?", to.end_of_day)
    end

    scope
  end

  # Options for #show. `current_participant` is looked up rather than searched
  # for in the (possibly absent) array, and uses `active` so a withdrawn RSVP
  # reads as "not joined" — the same rule the array itself applies.
  def show_options
    options = personalization_options
    options[:manage_participants] = EventPolicy.new(current_user, @event).update?
    options[:can_manage_orders] = current_user && (@event.owner_id == current_user.id ||
      current_user.memberships.active.exists?(group_id: @event.group_id, role: %w[owner manager]) ||
      @event.event_roles.exists?(item_type: "User", item_id: current_user.id, role: "co_host"))
    options[:can_edit] = options[:manage_participants]
    options[:can_register] = @event.registration_open? && (!current_user || EventPolicy.new(current_user, @event).join?)
    options[:registration_unavailable_reason] = if @event.moderated_at.present?
      "活动已下架"
    elsif !@event.registration_open?
      {"draft" => "尚未发布", "pending" => "待审核", "closed" => "报名已截止", "archived" => "已归档", "cancelled" => "活动已取消"}[@event.status] || "报名已结束"
    elsif !options[:can_register]
      "当前账号不符合群组的报名条件"
    end
    options[:viewer_id] = current_user&.id
    options[:include_participants] = false if params[:include_participants].to_s == "false"
    # A registration that lapsed unpaid (timeout) stays visible to its owner so
    # the page can say so instead of offering a fresh sign-up.
    options[:current_participant] = @event.participants.where("status != ? OR cancellation_reason = ?", "cancelled", "timeout").find_by(user_id: current_user.id) if current_user
    policy = EventPolicy.new(current_user, @event)
    # The page's edit button. Clients used to rebuild this rule from the
    # group membership and event roles and kept drifting from it (missing
    # group_host, email-matched roles, private tracks); this is the rule.
    options[:can_edit] = policy.update? if current_user
    # Narrower than can_edit: a speaker edits the event but not its tickets,
    # coupons or roles, so the editor leaves those sections out for them.
    options[:can_manage_tickets] = policy.manage_tickets? if current_user
    options[:can_view_submissions] = policy.view_submissions? if current_user
    options[:activity_history_categories] = policy.activity_history_categories
    options[:group_pass_required] = policy.group_pass_required?
    options[:group_pass_allows_join] = policy.group_pass_allows_join?
    if current_user && (@event.group.group_ticket_event_id.present? || @event.group.can_join_event == "ticket")
      options[:current_group_passes] = policy.group_passes.map(&:ticket).uniq(&:id)
    end
    waitlist = Ticketing::Waitlist.new(@event)
    eligible_ticket_ids = @event.tickets.filter_map { |ticket| ticket.id if waitlist.supported?(ticket) }
    if eligible_ticket_ids.any?
      options[:ticket_waitlist] = {
        ticket_ids: eligible_ticket_ids,
        current_entry: current_user && @event.ticket_waitlist_entries.active.find_by(user: current_user)&.buyer_state
      }
    end
    options[:reveal_image_note] = reveal_image_note?(options[:current_participant])
    options
  end

  # image_note is the "after you're in" image (a group QR code, typically), so
  # it is withheld until the RSVP is actually settled: approved if the event
  # reviews applications (pending holds no seat), paid if it sells tickets.
  # Organizers see their own note regardless — they have to edit it.
  def reveal_image_note?(participant)
    return false unless current_user
    return true if Event.team_for(current_user).exists?(id: @event.id)
    return true if EventPolicy.new(current_user, @event).update?
    participant.present? &&
      participant.status == "attending" &&
      (participant.payment_status.nil? || participant.payment_status == "succeeded")
  end

  # A group's admins hear about events created in their group by someone else —
  # the submission they may have to review, or at minimum didn't know about.
  # An admin creating their own event is not news to themselves.
  #
  # Direct membership, not GroupPolicy#manage?: a platform admin manages every
  # group but is a stranger to almost all of them, and their event is exactly
  # the kind that group's owners want to hear about.
  #
  # Drafts are excluded. A draft is visible to nobody but its owner and isn't
  # asking anything of a reviewer; it becomes news if and when it's published.
  def notify_group_admins_of_submission(event)
    return if event.group_id.blank? || event.status == "draft"
    return if current_user.memberships.active.exists?(group_id: event.group_id, role: %w[manager owner])

    EventSubmittedMailJob.perform_later(event_id: event.id)
  end

  # Email attendees an updated invite (bumped SEQUENCE) so their calendars update.
  def notify_attendees_of_update
    EventAttendeeMailJob.perform_later(event_id: @event.id, mailer_action: "updated")
  end

  # Only the fields that appear in the calendar entry warrant re-inviting people.
  CALENDAR_FIELDS = %w[start_time end_time timezone title content place_id venue_id meeting_url external_url status].freeze

  def calendar_relevant_change?
    (@event.saved_changes.keys & CALENDAR_FIELDS).any?
  end

  def event_params
    params.require(:event).permit(:title, :content, :notes, :image_url, :image_note, :pinned,
      :start_time, :end_time, :timezone, :city,
      :status, :visibility, :group_id, :place_id, :venue_id, :track_id, :meeting_url,
      :external_url, :max_participant, :require_approval, :category, :kind,
      tags: [], requirement_tags: [])
  end

  # `pinned` features an event on the homepage/carousel — a group-curation
  # decision, so only group managers may set it. Silently drop it for everyone
  # else (rather than 403) so a non-manager's ordinary save still succeeds.
  def gate_pinned!(attrs, group)
    return unless attrs.key?("pinned")
    attrs.delete("pinned") unless group && GroupPolicy.new(current_user, group).manage?
  end

  # Create co-hosts/speakers passed inline with the event. Guards item_type
  # before build so a bad value is a clean 422, not a polymorphic NameError.
  def create_nested_roles!(event, roles)
    Array(roles).each do |role|
      permitted = role.permit(:item_id, :item_type, :role, :email, :display_name, :image_url)
      unless %w(User Group).include?(permitted[:item_type])
        raise InvalidChild, "event_role item_type must be User or Group"
      end
      event.event_roles.create!(permitted)
    end
  end

  # `is_group_ticket_event` designates this event as the one whose tickets grant
  # group membership. It changes GROUP state, so unlike the rest of the event
  # payload it is manager-only (GroupPolicy#manage?) and simply ignored for
  # anyone else — mirroring how `pinned` is gated. Absent param = leave as is.
  def apply_group_ticket_designation!(event)
    designate = params[:is_group_ticket_event]
    return if designate.nil?
    return unless GroupPolicy.new(current_user, event.group).manage?

    result = Ticketing::DesignateGroupTicketEvent.call(
      event: event, group: event.group, designate: ActiveModel::Type::Boolean.new.cast(designate)
    )
    raise InvalidChild, result.error unless result.ok?
  end

  # Money always lands in the event owner's account, so a card payment method
  # may only name one of the owner's keys — same rule TicketsController
  # enforces on the standalone ticket endpoints.
  def nested_wechat_organizer_error(event, payment_methods)
    # `chains` too: PaymentMethod#fiat_chain reads either, so a method sent as
    # chains: ["wechat"] is a WeChat method that the chain-only test let past.
    wechat = Array(payment_methods).any? { |pm|
      (pm["chain"] || pm[:chain]) == "wechat" || Array(pm["chains"] || pm[:chains]).include?("wechat")
    }
    return unless wechat

    group_role = ->(user_id) { event.group.memberships.exists?(user_id: user_id, role: %w[manager owner]) }
    return "only a group manager or owner may set up a WeChat-paid ticket" unless group_role.call(current_user.id)
    return "the event owner must be a group manager or owner for a WeChat-paid ticket" unless event.owner_id.present? && group_role.call(event.owner_id)

    nil
  end

  def reject_foreign_stripe_settings!(event, payment_methods)
    ids = Array(payment_methods).filter_map { |pm| pm[:stripe_setting_id].presence }
    return if ids.empty?

    allowed = EventPolicy.new(current_user, event).selectable_stripe_settings.where(id: ids).pluck(:id)
    return if (ids.uniq - allowed).empty?

    raise ActiveRecord::RecordInvalid.new(event.tickets.new.tap { |t|
      t.errors.add(:stripe_setting_id, "is unavailable for this event")
    })
  end

  # Create tickets (and their payment methods) passed inline with the event.
  # group_id defaults to the event's group so group tickets resolve correctly.
  def create_nested_tickets!(event, tickets, group_id)
    Array(tickets).each do |ticket|
      permitted = ticket.permit(:title, :content, :check_badge_class_id, :quantity, :end_time,
        :need_approval, :status, :ticket_type, :group_id, :start_date, :end_date,
        days_allowed: [], tracks_allowed: [], check_group_ids: [],
        payment_methods_attributes: [:chain, :kind, :token_name, :token_address,
          :receiver_address, :price, :protocol, :stripe_setting_id, chains: []]).to_h
      permitted["group_id"] = group_id if permitted["group_id"].blank?
      reject_foreign_stripe_settings!(event, permitted["payment_methods_attributes"])
      # Same two refusals as TicketsController#wechat_organizer_rejected?. That
      # method reads params[:ticket] and renders, so it cannot run against this
      # array inside the event transaction. Raising rolls the event back.
      if (message = nested_wechat_organizer_error(event, permitted["payment_methods_attributes"]))
        raise InvalidChild, message
      end
      if (message = Ticketing::NewPaymentMethodRules.error(event: event, user: current_user,
                                                           attributes: permitted["payment_methods_attributes"]))
        raise InvalidChild, message
      end
      event.tickets.create!(permitted)
    end
  end

  # Interpret naive start/end time strings in the event's zone so "2026-07-16 14:00"
  # means 14:00 *there*, not 14:00 UTC. An explicit offset in the string still wins
  # (TimeZone#parse honors it). Zone = the request's timezone, else the event's
  # current one (update), else the group's. With no zone anywhere, times are left
  # untouched (ActiveRecord coerces them as UTC, as before).
  #
  # Also persists the resolved zone back onto attrs[:timezone] when the caller
  # didn't set one explicitly — Venue#check_availability (called via
  # reference_error, right after this) reads event.timezone as its one
  # canonical source. Leaving it nil would make that check silently re-derive
  # the group's *current* timezone every time instead of the zone actually
  # used to interpret this event's own start/end times — fine today, but it
  # would silently drift if the group's timezone setting ever changed after
  # the event was created.
  def normalize_times!(attrs, group:, current_tz: nil)
    tzid = attrs[:timezone].presence || current_tz.presence || group&.timezone.presence
    tzid = "Asia/Hong_Kong" if tzid == "Hongkong"
    zone = Time.find_zone(tzid)
    return unless zone

    attrs[:timezone] = zone.name if attrs[:timezone].blank? || attrs[:timezone] == "Hongkong"

    %i[start_time end_time].each do |key|
      next if attrs[key].blank?
      parsed = zone.parse(attrs[key].to_s)
      attrs[key] = parsed if parsed
    end
  end
end
