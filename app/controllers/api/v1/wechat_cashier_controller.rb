# POST /api/v1/wechat_cashier/prepay {t, code}
#
# Called by the hosted cashier page (see WechatCashier) from inside WeChat. No
# session: the signed token names the order and its buyer, and the 网页授权
# code — redeemed here with the official account's secret — proves the openid
# belongs to whoever is holding the phone. Everything after that is the same
# JSAPI order the site's own checkout places.
class Api::V1::WechatCashierController < Api::BaseController
  skip_before_action :authenticate!

  def prepay
    return render_not_found unless wechat_pay_enabled? && WechatCashier.enabled?

    ticket_item = WechatCashier.ticket_item_for(params[:t])
    return render json: { error: "payment link expired", code: "CASHIER_EXPIRED" }, status: :unprocessable_entity unless ticket_item
    return render_error("ticket_item is not for wechat") unless ticket_item.payment_provider == "wechat"
    return render json: { error: "ticket_item is not pending", code: "NOT_PENDING", return_url: WechatCashier.return_url(ticket_item) }, status: :unprocessable_entity unless ticket_item.status == "pending"

    setting = WechatPaySetting.find_by(id: ticket_item.wechat_pay_setting_id)
    return render_error("wechat pay is not configured for this ticket") unless setting&.status == "active"
    # openid is per-appid: the cashier's official account has to be the one
    # this merchant is bound to, or WeChat refuses the order.
    return render_error("wechat pay is not configured for this ticket") unless setting.app_id == WechatOauthCode.app_id

    openid = begin
      WechatOauthCode.openid_for(params[:code])
    rescue WechatOauthCode::Error => e
      Rails.logger.warn("[wechat_cashier] #{ticket_item.id}: #{e.message}")
      return render json: { error: "wechat authorization failed", code: "OAUTH_FAILED" }, status: :unprocessable_entity
    end

    prepay_id = WechatPrepay.call(ticket_item, setting, openid: openid, actor: ticket_item.user)
    render json: { result: "ok", pay_params: WechatPayGateway.pay_params(setting, prepay_id),
                   return_url: WechatCashier.return_url(ticket_item) }
  rescue WechatPrepay::Refused => e
    render_error(e.message, status: e.status)
  rescue WechatPayGateway::Error => e
    render_error("wechat pay error: #{e.message}")
  end
end
