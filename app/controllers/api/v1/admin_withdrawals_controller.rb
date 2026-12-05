# Platform-admin view over every WeChat withdrawal request, and the only
# place `status` moves out of "pending" — there is no transfer API behind
# Withdrawal (single-merchant WeChat Pay: see design/WECHAT_INTEGRATION.md
# §2.2), so an operator pays the bank details by hand and records the
# outcome here.
class Api::V1::AdminWithdrawalsController < Api::BaseController
  before_action :require_platform_admin!
  before_action :set_withdrawal, only: %i[update]

  # GET /api/v1/admin/withdrawals?status=
  def index
    scope = Withdrawal.includes(:user, :group, :processed_by).order(created_at: :desc)
    scope = scope.where(status: params[:status]) if params[:status].present?
    render_collection(scope, blueprint: WithdrawalBlueprint, view: :admin)
  end

  # PATCH /api/v1/admin/withdrawals/:id — settle or reject a pending request.
  def update
    unless %w[completed rejected].include?(params[:status])
      return render_error("status must be completed or rejected")
    end
    # Locked: two operators settling the same request, or one settling while
    # another rejects, must not both succeed — a rejected request hands the
    # money back to the pool, and a settled one says it was already paid.
    # The group is locked first, so this cannot interleave with a refund being
    # checked against the same pool (TicketsController#request_refund).
    Withdrawal.transaction do
      @withdrawal.group.lock!
      @withdrawal.lock!
      unless @withdrawal.status == "pending"
        return render_error("only a pending withdrawal can be settled or rejected")
      end
      # Refunds since the request was made may have taken the money it asked
      # for. Paying it now would be paying out other groups' takings: reject
      # this request and let the group ask again for what is actually there.
      if params[:status] == "completed" && Withdrawal.unclaimed_funds(@withdrawal.group, currency: @withdrawal.currency) < 0
        return render json: { code: "INSUFFICIENT_GROUP_BALANCE",
          error: "the group's balance no longer covers this withdrawal (refunds since it was requested) — " \
                 "reject it so the group can request the current balance" }, status: :unprocessable_entity
      end

      attrs = { status: params[:status], processed_by: current_user, processed_at: Time.current }
      attrs[:note] = params[:note] if params[:note].present?

      unless @withdrawal.update(attrs)
        return render_error(@withdrawal.errors.full_messages.join(", "))
      end
    end

    WithdrawalProcessedMailJob.perform_later(withdrawal_id: @withdrawal.id)
    render json: WithdrawalBlueprint.render_as_hash(@withdrawal, view: :admin)
  end

  private

  def set_withdrawal
    @withdrawal = Withdrawal.find(params[:id])
  end

  def require_platform_admin!
    render json: { error: "Forbidden" }, status: :forbidden unless current_user&.platform_admin?
  end
end
