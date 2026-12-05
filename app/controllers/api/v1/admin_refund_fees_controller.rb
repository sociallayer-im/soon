# Platform-admin control over each group's WeChat refund-fee rule
# (Group#wechat_refund_fee_mode, Ticketing::RefundTerms).
#
# Admin-only by design: the rule decides whether the platform keeps its
# service fee on refunded money and who that fee comes from, so it is not a
# group manager's to set. Managers and buyers only ever read it.
class Api::V1::AdminRefundFeesController < Api::BaseController
  before_action :require_platform_admin!

  # GET /api/v1/admin/refund_fees?q=
  #
  # Groups that take WeChat Pay — the only ones the rule means anything for —
  # or, with q, any group whose handle or name matches.
  def index
    scope = if params[:q].present?
      term = "%#{Group.sanitize_sql_like(params[:q].to_s.strip)}%"
      Group.where("name ILIKE :t OR nickname ILIKE :t", t: term)
    else
      wechat = TicketItem.where(payment_provider: "wechat")
      Group.where(id: wechat.where.not(group_id: nil).select(:group_id))
           .or(Group.where(id: Event.where(id: wechat.where.not(event_id: nil).select(:event_id)).select(:group_id)))
    end
    render_collection(scope.order(:name), blueprint: GroupBlueprint, view: :refund_fee)
  end

  # PATCH /api/v1/admin/refund_fees/:id  {mode: none|organizer|buyer}
  #
  # Applies to refunds made from now on. Each refund records the terms it was
  # made on, so earlier ones — and the balances built on them — do not move.
  def update
    group = Group.find(params[:id])
    unless Withdrawal::REFUND_FEE_MODES.include?(params[:mode])
      return render_error("mode must be one of: #{Withdrawal::REFUND_FEE_MODES.join(', ')}")
    end

    previous = group.wechat_refund_fee_mode
    group.update!(wechat_refund_fee_mode: params[:mode])
    Rails.logger.info("[refund_fee] group #{group.id}: #{previous} -> #{params[:mode]} by user #{current_user.id}")
    render json: GroupBlueprint.render_as_hash(group, view: :refund_fee)
  end

  private

  def require_platform_admin!
    render json: { error: "Forbidden" }, status: :forbidden unless current_user&.platform_admin?
  end
end
