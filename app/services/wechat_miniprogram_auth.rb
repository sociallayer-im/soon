# Redeem wx.login's single-use code on the server. Never return session_key.
class WechatMiniprogramAuth
  class Unavailable < StandardError; end
  class InvalidCode < StandardError; end

  # `appid` picks the secret (WechatMiniprogramApps); nil is the original app.
  # An app this server is not configured for raises WechatMiniprogramApps::NotConfigured.
  def self.identity(code, appid: nil)
    appid, secret = WechatMiniprogramApps.credentials(appid)

    response = HTTPX.with(timeout: { operation_timeout: 10 }).get(
      "https://api.weixin.qq.com/sns/jscode2session",
      params: { appid: appid, secret: secret, js_code: code, grant_type: "authorization_code" }
    )
    raise Unavailable if response.is_a?(HTTPX::ErrorResponse) || response.status != 200

    data = JSON.parse(response.body.to_s)
    raise InvalidCode unless data.is_a?(Hash) && data["errcode"].to_i.zero? && data["openid"].present?

    { appid: appid, openid: data["openid"], unionid: data["unionid"] }
  rescue JSON::ParserError
    raise Unavailable
  end
end
