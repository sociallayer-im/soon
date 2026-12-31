class Api::V1::AdminFeeSettingsController < Api::BaseController
  before_action :require_platform_admin!
  before_action :load_scope, except: :groups

  def groups
    pattern = "%#{Group.sanitize_sql_like(params[:q].to_s.strip)}%"
    rows = Group.where("nickname ILIKE :q OR name ILIKE :q OR id = :id", q: pattern, id: params[:q].to_s)
      .order(:name, :id).offset(([params[:page].to_i, 1].max - 1) * 30).limit(31).pluck(:id, :nickname, :name)
    render json: { groups: rows.first(30).map { |id, label, name| { id: id, name: label.presence || name } }, more: rows.size > 30 }
  end

  def show
    response.headers["Cache-Control"] = "private, no-store"
    at = Time.current
    rates = WechatFeeRule.current(@group&.id, at: at)
    history = @rules.order(created_at: :desc, id: :desc).limit(30)
    names = User.where(id: history.map(&:user_id)).pluck(:id, :nickname).to_h
    render json: { group_id: @group&.id, name: @group ? (@group.nickname.presence || @group.name) : "平台默认",
      revision: revision, inherited: @group.present? && !@rules.where(effective_at: ..at).latest.first&.wechat_bps,
      wechat_bps: rates.wechat_bps, platform_bps: rates.platform_bps,
      history: history.map { |rule| rule.attributes.slice("id", "wechat_bps", "platform_bps", "effective_at", "created_at", "user_id")
        .merge(operator: names[rule.user_id].presence || rule.user_id) } }
  end

  def update
    inherit = params[:inherit] == true
    if inherit
      return render_error("平台默认费率不能继承") unless @group
    else
      w, p = params.values_at(:wechat_bps, :platform_bps)
      unless [w, p].all? { |n| n.is_a?(Integer) && n.between?(0, 10_000) } && w + p <= 10_000
        return render_error("费率合计须在 0% 至 100% 之间，最多两位小数")
      end
    end
    if params[:effective_at].present?
      scheduled = Time.iso8601(params[:effective_at].to_s) rescue nil
      return render_error("请选择未来的生效时间") unless scheduled && scheduled > Time.current
    end

    WechatFeeRule.transaction do
      WechatFeeRule.connection.execute("SELECT pg_advisory_xact_lock(706, 3101)")
      return render_error("费率已变更，请刷新后再操作", status: :conflict) unless params[:revision] == revision

      @rules.create!(user_id: current_user.id, wechat_bps: w, platform_bps: p, effective_at: scheduled || Time.current)
    end
    show
  end

  private

  def load_scope
    return render_error("请选择费率范围") unless params[:group_id].is_a?(String) && params[:group_id].present?
    @group = Group.find(params[:group_id]) unless params[:group_id] == "global"
    @rules = WechatFeeRule.where(group_id: @group&.id)
  end

  def revision
    WechatFeeRule.where(group_id: [nil, @group&.id]).order(created_at: :desc, id: :desc).pick(:id) || "initial"
  end
end
