class GroupBlueprint < Blueprinter::Base
  identifier :id

  # Default view stays light — it's embedded in events, invites, tracks, etc.
  # group_tags travels with every embedded group so a schedule card can tell a
  # space from an organization without a second request.
  fields :review_status, :city, :name, :nickname, :image_url, :logo_url, :created_at, :group_tags
  # Who bears the service fee on a WeChat Pay refund (none | organizer |
  # buyer). On the default view because a group travels embedded in its
  # events, and both sides of a sale need it there: the buyer before paying,
  # the organizer when pricing a ticket. Read-only — see AdminRefundFeesController.
  field :wechat_refund_fee_mode
  field :wechat_refund_fee_percent do |group|
    WechatFeeRule.current(group.id).percent
  end

  # The admin list of refund-fee rules: just enough to recognise the group.
  view :refund_fee do
    excludes :image_url, :logo_url, :group_tags
  end

  # Every scalar a group page or popup-city card needs, and no sub-resources.
  # Use this for LISTS. :detail on a list embeds each group's whole membership
  # roster: the homepage's 21 popup cities carry 2407 memberships between them,
  # which is a 726KB response against sails' 16KB for the same page — and the
  # consumer (sola-sdk popup_city.ts toPopupCity) reads only scalars.
  view :card do
    fields :review_reason, :reviewed_at, :bio, :location, :latitude, :longitude, :timezone, :start_date, :end_date, :active,
           :home_banner, :home_banner_link, :banner_image_url, :banner_link_url, :banner_text, :featured_image_url,
           :social_links, :event_tag_list, :requirement_tag_list, :venue_tag_list,
           :can_publish_event, :can_join_event, :can_view_event, :require_event_approval, :self_service_ticket_refunds,
           # Whether this group shows discussion boards, and who may start a
           # topic. The frontend decides whether to draw the tab from the
           # first of these, so it has to travel with the group.
           :discussion_enabled, :can_post_topic,
           # Per-group opt-in for the Google Maps display (marker map, event
           # map, group-home map view) — the deployment-wide
           # NEXT_PUBLIC_ENABLE_GOOGLE_MAP flag is the other half of the gate.
           :map_enabled,
           # Same two-switch shape for polls (design/POLL_MODULE.md).
           :poll_enabled, :can_create_poll,
           # And for hackathons (design/HACKATHON_MODULE.md).
           :hackathon_enabled, :can_create_hackathon,
           :community_projects_enabled, :community_projects_intro,
           # Community profiles (design/SOCIAL_PROFILE.md).
           :social_profile_enabled, :can_view_social_profile, :social_profile_intro,
           # The one event whose tickets grant group membership. At most one
           # per group; nil until a manager designates one.
           :group_ticket_event_id,
           :memberships_count, :events_count, :city
    field :parent_id do |group|
      group.parent_id if !SurfGroupVisibility.group_ids || SurfGroupVisibility.group_ids.include?(group.parent_id)
    end

    # The homepage pop-up city request (PopupCityApplication): nil (never
    # asked), pending, approved (on the homepage) or rejected.
    field :popup_city_status do |group|
      PopupCityApplication.status(group)
    end
    field :popup_city_requested_at

    field :opening_hours do |group|
      group.data["opening_hours"]
    end
    field :address do |group|
      group.data["address"]
    end
    field :public_links do |group|
      group.data["public_links"]
    end
    field :allow_event_requests do |group|
      ActiveModel::Type::Boolean.new.cast(group.data["allow_event_requests"])
    end
    # Managers of this group, and platform admins, see the private contact.
    field :public_contact, if: ->(_name, group, options) {
      managed = options[:managed_group_ids]
      managed == :all || (managed.respond_to?(:include?) && managed.include?(group.id))
    } do |group|
      group.data["public_contact"]
    end
  end

  # Full group-page payload: the card fields plus sub-resources. Only ever
  # render this for a SINGLE group, and off Group.with_detail_summary —
  # the associations below are a per-record N+1 otherwise.
  view :detail do
    include_view :card
    field :review_history, if: ->(_field, group, options) { options[:review_history] } do |group|
      group.group_review_logs.includes(:reviewer).order(created_at: :desc).limit(50).map { |entry| {decision: entry.decision, reason: entry.reason, created_at: entry.created_at, reviewer: entry.reviewer&.slice(:id, :name, :nickname)} }
    end
    field :followers_count do |group|
      Follow.active.where(target_type: "Group", target_id: group.id).count
    end
    association :parent, blueprint: GroupBlueprint
    association :children, blueprint: GroupBlueprint
    association :tracks, blueprint: TrackBlueprint do |group, options|
      options[:visible_tracks] || group.tracks
    end
    # Source is active_venues (archived: false) but the key stays `venues` —
    # removed venues are soft-deleted and must not appear in any list.
    field :venues do |group, options|
      VenueBlueprint.render_as_hash(options[:compact] ? group.active_venues.includes(:place).order(:id).limit(5) : group.active_venues)
    end
    field :venue_next_page, if: ->(_field, _group, options) { options[:compact] } do |group|
      group.active_venues.count > 5 ? 2 : nil
    end

    # No roster here: pages that list members fetch GET /groups/:id/memberships.
    # The miniprogram's compact shape carries only the viewer's own row and a
    # five-member preview.
    field :memberships, if: ->(_field, _group, options) { options[:compact] } do |group, options|
      rows = group.memberships.active.where(user_id: options[:viewer]&.id).includes(user: :teams).to_a
      MembershipBlueprint.render_as_hash(rows, member_group_ids: options[:member_group_ids])
    end
    field :member_preview, if: ->(_field, _group, options) { options[:compact] } do |group, options|
      MembershipBlueprint.render_as_hash(group.memberships.active.includes(user: :teams).order(created_at: :asc, id: :asc).limit(5), member_group_ids: options[:member_group_ids])
    end

    field :managers_count do |group|
      group.memberships.where(role: "manager").count
    end
    association :owner, blueprint: UserBlueprint do |group|
      group.memberships.includes(:user).find_by(role: "owner")&.user
    end
    # The signed-in viewer's own row (role, expiry, admin_notification, teams);
    # null for a non-member, absent for an anonymous request.
    field :join_requested, if: ->(_n, _g, opts) { opts[:viewer_id].present? } do |group, opts|
      group.group_invites.where(receiver_id: opts[:viewer_id], status: "requesting")
        .where("expires_at IS NULL OR expires_at > ?", Time.current).exists?
    end
    association :current_membership, blueprint: MembershipBlueprint,
      if: ->(_n, _g, options) { options[:viewer_id].present? } do |group, options|
      group.memberships.includes(user: :teams).find_by(user_id: options[:viewer_id])
    end
  end

  view :extended do
    association :members, blueprint: UserBlueprint, name: :users
  end
end
