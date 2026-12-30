class Api::BaseController < ActionController::API
  include Pundit::Authorization
  include MiniProgramErrorText

  prepend_around_action :with_surf_group_visibility
  rescue_from WechatSafetyIdentity::LoginRequired do
    render json: { error: "微信登录身份不匹配，请重新登录", code: "WECHAT_LOGIN_REQUIRED" }, status: :unauthorized
  end

  def safety_identity
    return @safety_identity if defined?(@safety_identity)

    @safety_identity = WechatSafetyIdentity.resolve(user: current_user, session_appid: @session_appid,
      header: request.headers["X-Wechat-Appid"], referer: request.referer)
  end

  rescue_from FormBuilder::Conflict do
    render json: { code: "FORM_CONFLICT", error: "表单已变更或已有报名回答，请刷新后重试" }, status: :conflict
  end

  before_action :authenticate!
  before_action :require_public_nickname

  private def surf_request?
    SurfGroupVisibility.surf_request?(request)
  end

  private def require_public_nickname
    return unless current_user && surf_request? && (request.post? || request.patch? || request.put?)
    # Keep login, uploads, profile completion, account recovery and payment
    # callbacks usable while a legacy account is completing its profile.
    return unless %w[events groups topics replies event_discussions participants campaigns comments].include?(controller_name) ||
      (controller_name == "tickets" && action_name == "rsvp")
    return if SurfProfile.nickname(current_user.nickname)
    render json: { error: "请先填写昵称", code: "NICKNAME_REQUIRED", field: "nickname" }, status: :unprocessable_entity
  end
  around_action :with_notification_actor

  def with_notification_actor(&block)
    NotificationContext.set(actor: current_user, &block)
  end

  around_action :attribute_event_history, unless: -> { request.get? || request.head? }

  def attribute_event_history(&action)
    # A write made with a third-party app's OAuth token is recorded against
    # that app, so an event's history says which client changed it.
    source = @oauth_token ? "oauth:#{@oauth_token.application_id}" : "api"
    EventActivity.with_actor(source: source, operation_id: request.request_id, actor: current_user, &action)
  end

  # Third-party OAuth access tokens (design/SOCIAL_PROFILE.md §8.5).
  #
  # /api/v1 is otherwise reachable only with a sola session JWT. An action may
  # opt in to OAuth tokens by naming the scope that covers it:
  #
  #   oauth_scope "events:write", only: %i[create update destroy]
  #
  # A token on any action that did not opt in is refused exactly like a bad
  # JWT (401), so a token for one capability can never be spent on another —
  # profile edits, purchases, group administration. Once accepted, the token
  # stands for its user and Pundit decides as it would for that user.
  class_attribute :oauth_scope_rules, instance_writer: false, default: {}.freeze

  def self.oauth_scope(scope, only:)
    unless OauthApplication::VALID_SCOPES.include?(scope)
      raise ArgumentError, "unknown OAuth scope #{scope.inspect}"
    end
    self.oauth_scope_rules = oauth_scope_rules.merge(Array(only).to_h { |a| [ a.to_s, scope ] }).freeze
  end

  # A policy may explain a refusal (EventPolicy#denial_message): the frontend
  # shows `error` as-is, so that's the difference between a dead-end
  # "Forbidden" and telling someone they need a pass. Bare raises carry no
  # policy and keep the generic message.
  rescue_from Pundit::NotAuthorizedError do |e|
    message = (e.policy.denial_message(e.query, locale: request_locale) if e.policy.respond_to?(:denial_message))
    render json: { error: message.presence || "Forbidden" }, status: :forbidden
  end

  # Only what denial messages need: Chinese when the browser prefers it.
  private def request_locale
    request.headers["Accept-Language"].to_s.strip.downcase.start_with?("zh") ? :zh : :en
  end

  rescue_from ActiveRecord::RecordNotFound do
    render_not_found
  end

  PAGY_DEFAULT_LIMIT = 20
  # No caller-supplied ?limit needs to exceed this — the highest legitimate
  # frontend request is 400 (the schedule-grid view, which renders a whole
  # date-bounded range and can't paginate a visual calendar). Without a cap,
  # one oversized request can pull a group's entire event history (with full
  # nested associations) in one response; this bounds the damage regardless
  # of who's asking, with headroom above every current caller.
  PAGY_MAX_LIMIT = 500

  private

  def with_surf_group_visibility(&block)
    SurfGroupVisibility.set(group_ids: SurfGroupVisibility.for_request(request), &block)
  end

  # Deployment gate for the whole Stripe feature (design/PAYMENTS_PLAN.md
  # decision #13): SG sets STRIPE_ENABLED=true, CN leaves it unset. Gated
  # controllers 404 as if the routes didn't exist.
  def stripe_enabled? = ENV["STRIPE_ENABLED"] == "true"

  def require_stripe_enabled!
    render_not_found unless stripe_enabled?
  end

  # The mirror-image gate for WeChat Pay: CN sets WECHAT_PAY_ENABLED=true, SG
  # leaves it unset (design/WECHAT_INTEGRATION.md §3.1). Note this is only the
  # deployment switch — a deployment can have it on and still have no merchant
  # installed, which WechatPaySetting.platform_default is what answers.
  def wechat_pay_enabled? = ENV["WECHAT_PAY_ENABLED"] == "true"

  # Feature flag for SMS phone sign-in. Phone completion is a client flow,
  # not a prerequisite for API business operations or setting a username.
  def phone_login_enabled? = ENV["PHONE_LOGIN_ENABLED"] == "true"

  # The discussion boards are off unless a deployment turns them on. Gated
  # endpoints 404 rather than 403: a feature that has not shipped should look
  # like it does not exist, the same as the phone-auth routes.
  def discussion_enabled? = ENV["DISCUSSION_ENABLED"] == "true"

  def require_discussion_enabled!
    render_not_found unless discussion_enabled?
  end

  def require_wechat_pay_enabled!
    render_not_found unless wechat_pay_enabled?
  end

  # users.admin is settable in the database only; admin-only controllers gate
  # every action on it.
  def require_platform_admin!
    render json: { error: "Forbidden" }, status: :forbidden unless current_user&.platform_admin?
  end

  def authenticate!
    payload = JwtService.decode(bearer_token)
    @current_user = user_from_payload(payload) or raise ActiveRecord::RecordNotFound
  rescue JwtService::Error, ActiveRecord::RecordNotFound
    return if authenticate_oauth_token!

    render json: { error: "Unauthorized" }, status: :unauthorized unless performed?
  end

  # For public endpoints that personalize when a token IS present (e.g. event
  # lists with attendance flags): sets current_user on a valid token, stays
  # anonymous otherwise — never 401s. Pair with skip_before_action :authenticate!.
  def authenticate_optional!
    token = bearer_token
    return if token.blank?
    @current_user = user_from_payload(JwtService.decode(token))
  rescue JwtService::Error
    @current_user = nil
    # An optional-auth read (event list, event page) personalizes for an
    # OAuth caller too when the action opted in; a refused token falls back
    # to anonymous instead of 401, as an expired JWT does here.
    authenticate_oauth_token!(optional: true)
  end

  # True when the bearer is an active OAuth access token whose scopes cover
  # this action. Renders the refusal itself (when not optional) for a token
  # that is valid but lacks the scope, so the client learns which one.
  def authenticate_oauth_token!(optional: false)
    scope = oauth_scope_rules[action_name]
    return false if scope.nil?

    token = OauthAccessToken.find_by_token(bearer_token)
    return false unless token&.active? && token.oauth_application&.status == "active"
    # Surf's Wi-Fi admission tokens are minted on an email alone, with no
    # login, and must never stand for a signed-in user here.
    return false if token.scope?(Api::V1::OauthController::WIFI_ADMISSION_SCOPE)

    unless token.scope?(scope)
      return false if optional
      response.headers["WWW-Authenticate"] = %(Bearer error="insufficient_scope", scope="#{scope}")
      render json: { error: "insufficient_scope", scope: scope }, status: :forbidden
      return false
    end

    return false unless token.user&.active?

    @oauth_token = token
    @current_user = token.user
    true
  end

  attr_reader :oauth_token

  # The shared secret the frontend server sends as ?next_token when it asserts
  # something only it can know (a WeChat identity, a payment status).
  def next_token_ok?
    secret = ENV["NEXT_TOKEN"]
    # An unset NEXT_TOKEN must not authorize anyone — secure_compare("", "") is
    # true, so the blank case is guarded explicitly.
    secret.present? && ActiveSupport::SecurityUtils.secure_compare(params[:next_token].to_s, secret)
  end

  def bearer_token
    request.headers["Authorization"]&.split(" ")&.last
  end

  # The groups this caller belongs to, as a Set, resolved once. Blueprints use
  # it to decide whether to render a group's private team badges; doing it per
  # membership row would be one query per member.
  def member_group_ids
    @member_group_ids ||= if current_user.nil?
      Set.new
    elsif current_user.platform_admin?
      # Consistent with Category.visible_to, which returns everything to a
      # platform admin. Being the only surface that hides something from them
      # would be the surprise, not the other way round.
      :all
    else
      current_user.memberships.pluck(:group_id).to_set
    end
  end

  # The signed-in viewer's relation to each event in a list (EventBlueprint's
  # is_attending / is_starred / is_owner). Clients used to work these out by
  # fetching the viewer's own attended and starred lists on every page.
  # Viewer flags for EventBlueprint. is_attending is the viewer's own paid (or
  # free) registration; hosting or a linked role is reported separately as
  # is_event_team.
  def personalization_options
    return {} unless current_user
    {
      viewer_id: current_user.id,
      event_team_ids: Event.team_for(current_user).pluck(:id).to_set,
      attending_ids: current_user.participants.where(status: "attending", payment_status: [nil, "succeeded"]).pluck(:event_id).to_set,
      starred_ids: Comment.where(user_id: current_user.id, comment_type: "star", item_type: "Event", removed: false)
                          .pluck(:item_id).to_set
    }
  end

  # Standard HTTP caching (browser + any CDN in front, e.g. Cloudflare) for
  # public GETs that personalize when a token is present — NOT Next.js's own
  # fetch cache, which the frontend deliberately avoids relying on. Only sets
  # Cache-Control when the request is anonymous: an authenticated response
  # carries per-user fields (is_attending/is_starred/...) and a CDN cache is
  # shared across users, so caching it would leak one user's flags to another.
  def cache_when_anonymous!(max_age:)
    # The edge cache in front of the API keys on the URL plus Vary. Without
    # Authorization in Vary it handed the stored anonymous copy to signed-in
    # callers too, so they lost their viewer fields (current_membership,
    # is_attending, ...) — a group manager saw no edit button. Set on every
    # response, signed-in ones included: the stored copy's Vary is what the
    # cache checks.
    vary = response.headers["Vary"].to_s.split(",").map(&:strip).reject(&:empty?)
    response.headers["Vary"] = (vary | [ "Authorization" ]).join(", ")
    return if current_user

    response.headers["Cache-Control"] = "public, max-age=#{max_age}"
  end

  # soon mints {"user_id" => <tsid>}. The legacy sails backend minted
  # {"id" => <integer profile id>} with no `exp`, and those tokens are still in
  # users' browsers at cutover — without this fallback every signed-in user is
  # logged out the moment api.sola.day switches over. `users.ref_id` holds the
  # legacy integer id (populated by script/migrate_from_sails.rb) and carries a
  # partial index. Remove once legacy tokens have aged out.
  # A deactivated account (User#deprecate!, or absorbed by a merge) resolves
  # to nobody: the tokens it already holds stop working.
  def user_from_payload(payload)
    @session_appid = payload["wechat_appid"]
    if (id = payload["user_id"]).present?
      User.find_by(id: id, active: true)
    elsif (legacy_id = payload["id"]).present?
      User.find_by(ref_id: legacy_id.to_s, active: true)
    end
  end

  def current_user
    @current_user
  end

  # Opt-in keyset pagination. The timestamp and id are both required so rows
  # sharing a timestamp cannot be skipped. Existing page-based clients remain unchanged.
  def render_newest_cursor(scope, blueprint:, **blueprint_opts)
    limit = params.fetch(:limit, PAGY_DEFAULT_LIMIT).to_i.clamp(1, PAGY_MAX_LIMIT)
    cursor = params[:cursor].to_s
    unless cursor == "start"
      begin
        payload = JSON.parse(Base64.urlsafe_decode64(cursor))
        raise ArgumentError unless payload.is_a?(Hash) && payload["created_at"].is_a?(String)
        time = Time.iso8601(payload.fetch("created_at"))
        id = payload.fetch("id")
        raise ArgumentError unless id.is_a?(String) && id.length.between?(1, 128)
      rescue ArgumentError, KeyError, TypeError, JSON::ParserError
        return render_error("invalid cursor")
      end
      table = scope.klass.arel_table
      scope = scope.where(table[:created_at].lt(time).or(table[:created_at].eq(time).and(table[:id].lt(id))))
    end
    rows = scope.reorder(created_at: :desc, id: :desc).limit(limit + 1).to_a
    has_more = rows.length > limit
    records = rows.first(limit)
    last = records.last
    next_cursor = if has_more && last
      Base64.urlsafe_encode64({created_at: last.created_at.iso8601(6), id: last.id}.to_json, padding: false)
    end
    render json: {data: JSON.parse(blueprint.render(records, **blueprint_opts)), meta: {limit: limit, next_cursor: next_cursor}}
  end

  def render_collection(scope, blueprint:, **blueprint_opts)
    records, meta = paginate(scope)
    render json: { data: blueprint.render_as_hash(records, **blueprint_opts), meta: meta }
  end

  # The page of scope that ?page and ?limit ask for, and its meta block.
  def paginate(scope)
    limit = params.fetch(:limit, PAGY_DEFAULT_LIMIT).to_i
    limit = PAGY_DEFAULT_LIMIT if limit <= 0
    pagy = Pagy::Offset.new(
      count: scope.count(:all),
      page: params.fetch(:page, 1).to_i,
      limit: [ limit, PAGY_MAX_LIMIT ].min
    )
    [ pagy.records(scope), pagy_metadata(pagy) ]
  end

  def pagy_metadata(pagy)
    {
      page:        pagy.page,
      limit:       pagy.limit,
      total:       pagy.count,
      total_pages: pagy.last,
      next_page:   pagy.next,
      prev_page:   pagy.previous
    }
  end

  def render_error(message, status: :unprocessable_entity)
    render json: { error: mini_program_text(message) }, status: status
  end

  def render_not_found
    render json: { error: "Not found" }, status: :not_found
  end
end
