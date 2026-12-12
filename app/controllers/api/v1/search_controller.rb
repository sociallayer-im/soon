# Global search (design/SEARCH_PLAN.md). Only public, published content; an
# optional token just marks the events the viewer is going to or starred.
#
#   GET  /search?keyword=              legacy shape: events, groups, users,
#                                      badge_classes, 10 each (pickers and the
#                                      old search page)
#   GET  /search?keyword=&type=all     the top few of each type, capped counts,
#                                      and a search_id; the one request a new
#                                      search logs (&tab= says which tab it opened on)
#   GET  /search?keyword=&type=event   one type, paged, with meta (also group,
#                                      user); not logged
#   GET  /search/suggest?keyword=      header typeahead, 5 of each, minimal fields
#   POST /search/click                 which result a search led to
class Api::V1::SearchController < Api::BaseController
  skip_before_action :authenticate!
  before_action :authenticate_optional!, only: :index

  TYPES = %w[event group user].freeze
  LEGACY_LIMIT = 10
  ALL_LIMIT = 5
  PAGE_LIMIT = 20
  MAX_LIMIT = 50
  SUGGEST_LIMIT = 5

  # GET /api/v1/search
  def index
    search = SiteSearch.new(params[:keyword])
    case (type = params[:type].presence)
    when nil then legacy(search)
    when "all" then all(search)
    when *TYPES then one_type(search, type)
    else render_error("type must be one of all, #{TYPES.join(', ')}", status: :bad_request)
    end
  end

  # GET /api/v1/search/suggest
  def suggest
    search = SiteSearch.new(params[:keyword])
    return render json: { events: [], groups: [], users: [] } unless search.searchable?

    cache_when_anonymous!(max_age: 60)
    events = search.events(event_scope, limit: SUGGEST_LIMIT)
    render json: {
      events: ordered(Event.select(:id, :title, :start_time, :end_time, :timezone, :image_url), events.ids)
        .map { |e| e.slice(:id, :title, :start_time, :end_time, :timezone, :image_url).merge(recurring_count: events.extras[e.id]) },
      groups: ordered(Group.select(:id, :name, :nickname, :image_url), search.groups(limit: SUGGEST_LIMIT).ids)
        .map { |g| g.slice(:id, :name, :nickname, :image_url) },
      users: ordered(User.select(:id, :name, :nickname, :image_url), search.users(limit: SUGGEST_LIMIT).ids)
        .map { |u| u.slice(:id, :name, :nickname, :image_url) }
    }
  end

  # POST /api/v1/search/click { search_id, type, position }
  # Records the first result a search led to; later clicks are ignored.
  def click
    position = Integer(params[:position], exception: false)
    unless SearchLog::CLICK_TYPES.include?(params[:type]) && position&.between?(0, SiteSearch::COUNT_CAP)
      return render_error("type and position are required", status: :bad_request)
    end

    SearchLog.where(id: params[:search_id].to_s, clicked_type: nil)
             .update_all(clicked_type: params[:type], clicked_position: position)
    head :no_content
  end

  private

  # The mini program still calls this shape and searches single characters
  # (one Chinese character is a word), so any keyword goes here.
  def legacy(search)
    if search.keyword.empty?
      return render json: { events: [], groups: [], users: [], badge_classes: [] }
    end

    cache_when_anonymous!(max_age: 60)
    like = "%#{BadgeClass.sanitize_sql_like(search.keyword)}%"
    results = TYPES.to_h { |type| [ :"#{type}s", type_page(search, type, limit: LEGACY_LIMIT).first ] }
    render json: results.merge(
      badge_classes: BadgeClassBlueprint.render_as_hash(
        BadgeClass.where("name ILIKE :q OR title ILIKE :q", q: like).limit(LEGACY_LIMIT)
      )
    )
  end

  def all(search)
    unless search.searchable?
      return render json: { events: [], groups: [], users: [], counts: { events: 0, groups: 0, users: 0 }, search_id: nil }
    end

    pages = TYPES.to_h { |type| [ :"#{type}s", type_page(search, type, limit: requested_limit(ALL_LIMIT)) ] }
    counts = pages.transform_values(&:second)
    render json: pages.transform_values(&:first).merge(
      counts: counts,
      # One log row per search: the page sends the tab it opened on, and every
      # click in any tab reports back to this id.
      search_id: SearchLog.record(keyword: search.keyword, tab: logged_tab, result_counts: counts)
    )
  end

  def one_type(search, type)
    page = params.fetch(:page, 1).to_i.clamp(1, SiteSearch::COUNT_CAP)
    limit = requested_limit(PAGE_LIMIT)
    key = :"#{type}s"
    unless search.searchable?
      return render json: { key => [], meta: page_meta(page, limit, 0) }
    end

    cache_when_anonymous!(max_age: 60)
    found, total, split = type_page(search, type, limit: limit, offset: (page - 1) * limit)
    render json: { key => found, meta: page_meta(page, limit, total).merge(split || {}) }
  end

  def logged_tab
    SearchLog::TABS.include?(params[:tab]) ? params[:tab] : "all"
  end

  # [rendered page of one type, its capped total, for events how it splits
  # into upcoming and ended]
  def type_page(search, type, limit:, offset: 0)
    case type
    when "event"
      page = search.events(event_scope, limit: limit, offset: offset)
      records = ordered(Event.list_columns.includes(:group, :place, { venue: :place }, :owner, :track, :event_roles, tickets: :payment_methods), page.ids)
      [ EventBlueprint.render_as_hash(records, recurring_counts: page.extras, **personalization_options), page.total,
        { upcoming: page.upcoming, ended: page.ended } ]
    when "group"
      page = search.groups(limit: limit, offset: offset)
      [ GroupBlueprint.render_as_hash(ordered(Group.all, page.ids), view: :card), page.total ]
    when "user"
      page = search.users(limit: limit, offset: offset)
      [ UserBlueprint.render_as_hash(ordered(User.all, page.ids), view: :card), page.total ]
    end
  end

  # Published events anyone may see. SiteSearch adds the title match.
  def event_scope
    Event.publicly_discoverable.with_track_access(nil)
  end

  def ordered(scope, ids)
    scope.where(id: ids).index_by(&:id).values_at(*ids).compact
  end

  def requested_limit(default)
    value = params.fetch(:limit, default).to_i
    value.positive? ? [ value, MAX_LIMIT ].min : default
  end

  # total is capped at SiteSearch::COUNT_CAP, so next_page stops there too.
  def page_meta(page, limit, total)
    { page: page, limit: limit, total: total, next_page: page * limit < total ? page + 1 : nil }
  end
end
