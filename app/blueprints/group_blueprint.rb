class GroupBlueprint < Blueprinter::Base
  identifier :id

  # Default view stays light — it's embedded in events, invites, tracks, etc.
  # group_tags travels with every embedded group so a schedule card can tell a
  # space from an organization without a second request.
  fields :name, :nickname, :image_url, :logo_url, :created_at, :group_tags
  # Who bears the service fee on a WeChat Pay refund (none | organizer |
  # buyer). On the default view because a group travels embedded in its
  # events, and both sides of a sale need it there: the buyer before paying,
  # the organizer when pricing a ticket. Read-only — see AdminRefundFeesController.
  field :wechat_refund_fee_mode
  field :wechat_refund_fee_percent do |_group|
    Ticketing::RefundTerms.fee_percent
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
    fields :bio, :location, :timezone, :start_date, :end_date, :active,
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
           :memberships_count, :events_count, :parent_id, :city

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
    association :active_venues, blueprint: VenueBlueprint, name: :venues
    # The plan itself (tens of KB) is GET /groups/:id/floor_plan.
    field :has_floor_plan do |group|
      group.floor_plan.present?
    end

    # No roster here: muShenzhen's 375 memberships were 109 KB of a 118 KB group
    # page. Pages that list members fetch GET /groups/:id/memberships; the rest
    # only need the viewer's own row, the owner and the counts below.
    field :managers_count do |group|
      group.memberships.where(role: "manager").count
    end
    association :owner, blueprint: UserBlueprint do |group|
      group.memberships.includes(:user).find_by(role: "owner")&.user
    end
    # The signed-in viewer's own row (role, expiry, admin_notification, teams);
    # null for a non-member, absent for an anonymous request.
    association :current_membership, blueprint: MembershipBlueprint,
      if: ->(_n, _g, options) { options[:viewer_id].present? } do |group, options|
      group.memberships.includes(user: :teams).find_by(user_id: options[:viewer_id])
    end
  end

  view :extended do
    association :members, blueprint: UserBlueprint, name: :users
  end
end
