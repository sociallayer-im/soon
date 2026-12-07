# Platform-admin view over every WeChat withdrawal request, and the only
# place `status` moves out of "pending" — there is no transfer API behind
# Withdrawal (single-merchant WeChat Pay: see design/WECHAT_INTEGRATION.md
# §2.2), so an operator pays the bank details by hand and records the
# outcome here.
class Api::V1::AdminWithdrawalsController < Api::BaseController
  before_action :require_platform_admin!
  before_action :set_withdrawal, only: %i[show update]

  # GET /api/v1/admin/withdrawals?status=
  def index
    scope = Withdrawal.includes(:user, :group, :processed_by).order(created_at: :desc)
    scope = scope.where(status: params[:status]) if params[:status].present?
    render_collection(scope, blueprint: WithdrawalBlueprint, view: :admin)
  end

  # Exact notification target, including requests outside the first list page.
  def show
    render json: WithdrawalBlueprint.render_as_hash(@withdrawal, view: :admin)
  end

  # PATCH /api/v1/admin/withdrawals/:id — settle or reject a pending request.
  def update
    unless %w[completed rejected].include?(params[:status])
      return render_error("status must be completed or rejected")
    end
    # Serialize terminal status changes: two administrators must not settle
    # and reject the same request based on the same stale pending status.
    outcome = @withdrawal.group.with_lock do
      @withdrawal.with_lock do
        if @withdrawal.status != "pending"
          { error: "only a pending withdrawal can be settled or rejected" }
        # Refunds (and the fees kept on them) since the request was made may
        # have taken the money it asked for.
        elsif params[:status] == "completed" && Withdrawal.unclaimed_funds(@withdrawal.group, currency: @withdrawal.currency) < 0
          { error: "可结算余额不足，存在退款或余额变更，请重新核对并拒绝原申请后重新申请" }
        else
          attrs = { status: params[:status], processed_by: current_user, processed_at: Time.current }
          attrs[:note] = params[:note] if params[:note].present?
          @withdrawal.update(attrs) ? { ok: true } : { error: @withdrawal.errors.full_messages.join(", ") }
        end
      end
    end
    if outcome[:ok]
      WithdrawalProcessedMailJob.perform_later(withdrawal_id: @withdrawal.id)
      render json: WithdrawalBlueprint.render_as_hash(@withdrawal, view: :admin)
    else
      render_error(outcome[:error])
    end
  end

  private

  def set_withdrawal
    @withdrawal = Withdrawal.find(params[:id])
  end

  def require_platform_admin!
    render json: { error: "Forbidden" }, status: :forbidden unless current_user&.active? && current_user.platform_admin?
  end
end
