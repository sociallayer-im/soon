# Public discovery surfaces: the homepage payload and global search. Both only
# ever expose public, published content; search reads an optional token just to
# mark the events the viewer is going to or starred.
class Api::V1::DiscoverController < Api::BaseController
  skip_before_action :authenticate!
  before_action :authenticate_optional!, only: :search

  # GET /api/v1/discover
  # The homepage: featured communities, popup cities, and the next public events.
  #
  # "Popup cities" is a curated list, not "any group that happens to have
  # dates" — homepage curation is a deploy-side decision (see
  # GroupsController::PRIVILEGED_TAGS), matching sails' equivalent
  # `event/discover` (Group tagged "top", excluding "hidden", ordered by
  # start_date desc). The frontend further splits "featured" out of this same
  # list client-side by checking group_tags for "featured" — see
  # sola-sdk/popup_city.ts — so "featured" groups must also carry "top" to
  # appear in the popup-city carousel at all, same as sails.
  def index
    featured = Group.where(active: true).where("group_tags && ARRAY['featured','top']::varchar[]")
                    .order(:created_at).limit(20)
    popups = Group.where(active: true).where("group_tags && ARRAY['top']::varchar[]")
                  .where.not("group_tags && ARRAY['hidden']::varchar[]")
                  .order(start_date: :desc).limit(50)
    events = Event.publicly_discoverable.list_columns
                  .includes(:group, :place, :venue, :owner, :track, :event_roles, tickets: :payment_methods)
                  .with_track_access(nil).where(visibility: %w[normal open_registration], status: "published")
                  .where("events.end_time >= ?", Time.current).order(:start_time).limit(20)

    # The homepage's "社区" list: curated by the `pin` tag, capped at 40.
    #
    # A separate tag from `top`/`featured` because it answers a separate
    # question — those two drive the popup-city carousel and list, while `pin`
    # only decides what appears in the community grid. A group can be in either
    # without the other.
    #
    # The full, uncurated list lives at GroupsController#directory; this is
    # deliberately not "every group" so the homepage stays a fixed size no
    # matter how many groups exist.
    #
    # Ordered oldest-first, which is simply the order the API returns: the
    # frontend renders the list as given rather than re-sorting.
    communities = Group.where(active: true)
                       .where("group_tags && ARRAY['pin']::varchar[]")
                       .order(:created_at).limit(40)

    render json: {
      groups: GroupBlueprint.render_as_hash(featured),
      # :card, not the default view — the community card shows member and event
      # counts, and those two fields only exist there.
      communities: GroupBlueprint.render_as_hash(communities, view: :card),
      popup_cities: GroupBlueprint.render_as_hash(popups, view: :card),
      events: EventBlueprint.render_as_hash(events)
    }
  end

  # GET /api/v1/search?keyword=
  def search
    q = params[:keyword].to_s.strip
    return render json: { events: [], groups: [], users: [], badge_classes: [] } if q.empty?

    like = "%#{Event.sanitize_sql_like(q)}%"
    events = Event.publicly_discoverable.list_columns
                  .includes(:group, :place, :venue, :owner, :track, :event_roles, tickets: :payment_methods)
                  .with_track_access(nil).where(visibility: %w[normal open_registration], status: "published")
                  .where("events.title ILIKE ?", like).order(start_time: :desc).limit(10)
    groups = Group.where(active: true)
                  .where("name ILIKE :q OR nickname ILIKE :q", q: like).limit(10)
    users = User.publicly_discoverable
                .where("name ILIKE :q OR nickname ILIKE :q", q: like).limit(10)
    badge_classes = BadgeClass.where("name ILIKE :q OR title ILIKE :q", q: like).limit(10)

    render json: {
      events: EventBlueprint.render_as_hash(events, **personalization_options),
      groups: GroupBlueprint.render_as_hash(groups),
      users: UserBlueprint.render_as_hash(users),
      badge_classes: BadgeClassBlueprint.render_as_hash(badge_classes)
    }
  end
end
