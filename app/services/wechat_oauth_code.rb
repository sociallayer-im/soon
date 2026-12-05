# Turns a WeChat 网页授权 (snsapi_base) code into the payer's openid, for the
# hosted JSAPI cashier (WechatCashierController).
#
# The cashier page runs on a domain registered with the official account
# (soda.fan) — sola.day is not, and is not ICP-filed — so the code is issued
# there and handed to this API to redeem. Redeeming it here, with the account's
# own AppSecret, is what makes the openid trustworthy: WeChat issues a code
# once, to whoever is inside that WeChat session, and only the secret's holder
# can exchange it. No secret has to be shared between the two sites.
#
# The appid must be the one the merchant is bound to (WechatPaySetting#app_id):
# openid is per-appid, and JSAPI rejects one from any other.
class WechatOauthCode
  ENDPOINT = "https://api.weixin.qq.com/sns/oauth2/access_token".freeze
  TIMEOUT = 5

  class Error < StandardError; end

  def self.configured?
    app_id.present? && ENV["WECHAT_OA_APP_SECRET"].present?
  end

  def self.app_id = ENV["WECHAT_OA_APP_ID"].presence

  # Returns the openid, or raises Error. Never logs the code or the token.
  def self.openid_for(code)
    raise Error, "wechat oauth is not configured" unless configured?
    raise Error, "code is required" if code.blank?

    query = URI.encode_www_form(appid: app_id, secret: ENV["WECHAT_OA_APP_SECRET"],
                                code: code.to_s, grant_type: "authorization_code")
    response = HTTPX.with(timeout: { connect_timeout: TIMEOUT, request_timeout: TIMEOUT },
                          headers: { "Accept-Encoding" => "identity" })
                    .get("#{ENDPOINT}?#{query}")
    raise Error, "could not reach WeChat" if response.is_a?(HTTPX::ErrorResponse)

    data = JSON.parse(response.body.to_s) rescue {}
    openid = data["openid"].presence
    raise Error, "WeChat rejected the code (#{data['errcode'] || response.status})" unless openid

    openid
  end
end
