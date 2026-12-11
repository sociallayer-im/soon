class EventPolicy < ApplicationPolicy
  def index?  = true

  # Draft/archived events are visible only to the owner or a group manager.
  # normal/open_registration/unlisted are all visible to anyone who has the
  # event's URL — "unlisted" only means excluded from public listings (see
  # Event::VISIBILITIES), the same sense as an unlisted YouTube video, not a
  # membership gate. It used to be, back when this value was called "private";
  # the rename to "unlisted" wasn't matched here until 2026-08-24.
  def show?
    return owner?(record) if record.moderated_at.present?
    return false unless private_track_access?
    return update? || user&.platform_admin? if %w[draft pending archived].include?(record.status)
    true
  end

  # Whether the current user may join (become a participant in) this event.
  # Gated by the group's can_join_event (manager|member|ticket|everyone, default
  # everyone) — unless the event itself is marked open_registration, which
  # bypasses that restriction so a member-only group can still run one event
  # open to everyone.
  def join?
    return false if record.cancellation_started? || !private_track_access?

    return true if owner?(record) || group_admin?(record.group)
    return true if record.visibility == "open_registration"
    return group_pass_allows_join? if record.group.can_join_event == "ticket"

    case record.group.can_join_event
    when "member" then group_member?(record.group)
    when "manager" then false # only admins may join; already allowed above
    else true # "everyone", unset, or unrecognized — unrestricted
    end
  end

  def group_pass_required?
    record.track&.requires_private_pass? ||
      (record.group.can_join_event == "ticket" &&
        record.visibility != "open_registration" && !record.group_ticket_event?)
  end

  def group_passes
    return [] unless user

    @group_passes ||= TicketItem.active_group_passes(user.id, record.group_id).to_a
  end

  def private_track_access?(passes: nil, manager: nil)
    return true unless record.track&.requires_private_pass?
    return true if manager.nil? ? GroupPolicy.new(user, record.group).manage? : manager

    (passes || group_passes).any? do |pass|
      pass.private_track_ids.include?(record.track_id.to_s) && pass.check_permission(record)
    end
  end

  def group_pass_allows_join?
    return private_track_access? if record.track&.requires_private_pass?
    return true unless group_pass_required?
    return true if owner?(record) || group_admin?(record.group)

    group_passes.any? { |pass| pass.check_permission(record) }
  end

  # Mirrors the frontend's canPublishEvent logic (seastar-app src/utils/index.ts) —
  # the group's can_publish_event setting, not bare membership, decides who may
  # create an event. Previously this only checked group_member?, so a group set
  # to "everyone" silently 403'd any non-member who the UI told could publish.
  def create?
    return false unless record.group.review_status == "approved"
    return false unless private_track_access?

    case record.group.can_publish_event
    when "ticket" then group_admin?(record.group) || group_passes.any? { |pass| pass.check_permission(record) }
    when "everyone" then true
    when "member" then group_member?(record.group)
    else group_admin?(record.group) # "manager" or unset
    end
  end

  # Why create? said no, worded for the person who was refused — a bare
  # "Forbidden" after filling in the whole form gives them nothing to act on.
  # Api::BaseController's Pundit rescue renders this as the 403's error (the
  # frontend toasts `error`). nil for any query other than create?.
  def denial_message(query, locale: :en)
    return unless query.to_s == "create?" && record.group

    zh = locale.to_s == "zh"
    group = record.group.display_name.presence || "this group"
    track = record.track&.title

    unless private_track_access?
      return zh ? "「#{track}」是私密分区，需要持有包含该分区的 #{group} 通行证才能在这里创建活动。" :
                  "\"#{track}\" is a private track: creating events in it needs a #{group} pass that includes this track."
    end

    case record.group.can_publish_event
    when "ticket"
      passes = group_passes
      if passes.empty?
        zh ? "在 #{group} 只有管理员和持有有效 #{group} 通行证的人可以创建活动。你的账号下没有通行证；如果已经购买，请确认登录的是购买时使用的账号。" :
             "Only managers and #{group} pass holders can create events in #{group}. This account has no #{group} pass — if you bought one, check you're signed in with the account you bought it with."
      else
        covers = passes.map { |pass| pass_coverage(pass, zh) }.join(zh ? "；" : "; ")
        zh ? "你的 #{group} 通行证不包含这个活动的日期或分区（#{covers}）。请调整活动时间或分区，或联系 #{group} 管理员。" :
             "Your #{group} pass doesn't cover this event's dates or track (#{covers}). Change the date or track, or contact a #{group} manager."
      end
    when "member"
      zh ? "只有 #{group} 的成员可以在这里创建活动。" : "Only members of #{group} can create events in it."
    when "everyone"
      nil
    else
      zh ? "只有 #{group} 的管理员可以在这里创建活动。" : "Only #{group} managers can create events in it."
    end
  end

  # Anyone assigned an EventRole (co-host, speaker, custom host — matched by
  # account or by invite email) can edit the event, mirroring sails/ and the
  # frontend's isEventOperator check. An earlier version gated this on
  # role: "manager", a value that has never existed in the data, which
  # silently revoked every co-host's edit access.
  def update?  = private_track_access? && (owner?(record) || group_admin?(record.group) || event_co_host?(record))
  def destroy? = owner?(record) || group_admin?(record.group)
  # Mailing everyone registered is the organizer's or the group's voice —
  # co-hosts and speakers can edit the event but not write to its attendees.
  def email_attendees? = owner?(record) || group_admin?(record.group)

  # Tickets, coupons and the event's list of roles. Everyone who may edit the
  # event except a speaker: a speaker keeps the page they speak on up to date
  # (title, time, description) but does not price it — and, since changing
  # one's own role to co-host would be the way around that, does not decide
  # who holds which role either.
  def manage_tickets? = private_track_access? && (owner?(record) || group_admin?(record.group) || event_co_host?(record, TICKET_ROLES))
  def manage_roles?   = manage_tickets?
  # Registration form answers (and their CSV): the organizer side of the
  # event — owner, group admins, hosts and co-hosts; not speakers.
  def view_submissions? = owner?(record) || group_admin?(record.group) || event_co_host?(record, TICKET_ROLES)

  def view_activity_history?
    activity_history_categories.any?
  end

  def activity_history_categories
    return [] unless user && private_track_access?
    return %w[event registration ticket pricing order payment] if owner?(record) || group_admin?(record.group)
    return %w[event registration] if event_co_host?(record)

    []
  end

  # Publishing a pending event is a group-manager review action — owning the
  # event does not let you approve it yourself.
  def approve? = group_admin?(record.group)

  # The existing muShenzhen account is shared only within this group and
  # only with its active managers and owners.
  def selectable_stripe_settings
    settings = StripeSetting.where(user_id: record.owner_id)
    if record.group_id == "3mywjlvveoge2" && group_admin?(record.group)
      shared = StripeSetting.where(id: "3n32fr5ve6m3q", status: "active", mode: "live")
      settings = settings.or(shared)
    end
    settings
  end

  private

  # The roles that grant edit access. A whitelist rather than `where.not
  # judge` so the next role added defaults to no power: a judge is listed on
  # the event, not in charge of it (design/HACKATHON_MODULE.md §2.1).
  EDITOR_ROLES = %w[group_host custom_host co_host speaker].freeze
  TICKET_ROLES = (EDITOR_ROLES - %w[speaker]).freeze

  # "Full Pass: 2026-11-29 – 2026-12-18" — what a pass allows, for denial_message.
  def pass_coverage(pass, zh)
    ticket = pass.ticket
    parts = []
    if ticket.start_date && ticket.end_date
      parts << "#{ticket.start_date} – #{ticket.end_date}"
    elsif ticket.days_allowed.present?
      parts << Array(ticket.days_allowed).sort.join(", ")
    end
    if ticket.tracks_allowed.present?
      titles = Track.where(id: ticket.tracks_allowed).pluck(:title).presence || ticket.tracks_allowed
      parts << (zh ? "分区：" : "tracks: ") + titles.join(", ")
    end
    [ticket.title, parts.join(", ").presence].compact.join(zh ? "：" : ": ")
  end

  def event_co_host?(event, among = EDITOR_ROLES)
    return false unless user

    roles = event.event_roles.where(role: among)
    scope = roles.where(item_type: "User", item_id: user.id)
    scope = scope.or(roles.where(email: user.email)) if user.email.present?
    scope.exists?
  end
end
