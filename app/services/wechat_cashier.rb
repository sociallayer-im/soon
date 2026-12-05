# The hosted JSAPI cashier: how a deployment whose domain is not registered
# with the WeChat official account (sola.day — not ICP-filed) still takes
# in-WeChat JSAPI payments. The page lives on a registered domain (soda.fan,
# WECHAT_CASHIER_URL); the order, the merchant, the callback and every refund
# stay here.
#
# The link carries a signed, short-lived token naming one order and its buyer.
# It is the only credential the cashier presents: the buyer's session token
# never leaves this site. Whoever holds the link can at most pay for that
# order — WeChat still shows the payer the amount and asks them to confirm.
module WechatCashier
  TTL = 10.minutes
  PURPOSE = "wechat_cashier".freeze

  def self.enabled?
    base_uri.present? && WechatOauthCode.configured?
  end

  # nil unless WECHAT_CASHIER_URL is a usable https (or, outside production,
  # http) URL — a typo must switch the cashier off, not 500 every checkout.
  def self.base_uri
    uri = URI.parse(ENV["WECHAT_CASHIER_URL"].to_s)
    uri if uri.host.present? && (uri.scheme == "https" || (uri.scheme == "http" && !Rails.env.production?))
  rescue URI::InvalidURIError
    nil
  end

  def self.url_for(ticket_item)
    uri = base_uri
    uri.query = [ uri.query.presence, URI.encode_www_form(t: token_for(ticket_item)) ].compact.join("&")
    uri.to_s
  end

  # Whether the cashier can actually pay this order: an active merchant bound
  # to the cashier's official account (openid is per-appid). Checked before a
  # link is handed out, so nobody scans a QR code that can only fail.
  def self.payable_with?(setting)
    setting&.status == "active" && setting.app_id.present? && setting.app_id == WechatOauthCode.app_id
  end

  def self.token_for(ticket_item)
    verifier.generate({ "ticket_item_id" => ticket_item.id, "user_id" => ticket_item.user_id },
                      purpose: PURPOSE, expires_in: TTL)
  end

  # The order the token names, still owned by the buyer it was issued to, or
  # nil for a forged, expired or reassigned one.
  def self.ticket_item_for(token)
    data = verifier.verified(token.to_s, purpose: PURPOSE)
    return unless data.is_a?(Hash)

    TicketItem.find_by(id: data["ticket_item_id"], user_id: data["user_id"])
  rescue ArgumentError
    nil
  end

  # Where the cashier sends the buyer afterwards: the event page on THIS site,
  # never a URL the request supplied. Same return shape as Stripe Checkout's
  # success_url, so the page's existing PaymentReturn waits for the callback.
  # An order that is no longer payable for any other reason (cancelled,
  # expired) goes back to the plain page: nothing will ever confirm it.
  def self.return_url(ticket_item, awaiting_payment: true)
    base = ENV.fetch("WEB_URL", "http://localhost:4001").chomp("/")
    path = ticket_item.event_id ? "/event/detail/#{ticket_item.event_id}" : "/"
    return "#{base}#{path}" unless awaiting_payment || ticket_item.status == "succeeded"

    "#{base}#{path}?#{URI.encode_www_form(payment: 'success', ticket_item: ticket_item.id)}"
  end

  def self.verifier = Rails.application.message_verifier("wechat-cashier")
end
