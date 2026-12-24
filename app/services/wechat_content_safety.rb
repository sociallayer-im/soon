# Synchronous text gate: never publish unchecked text when the gateway fails.
class WechatContentSafety
  class Rejected < StandardError; end
  class RejectedImage < StandardError; end
  class Unavailable < StandardError; end

  def self.enabled?
    ENV.fetch("WECHAT_CONTENT_SAFETY_ENABLED", "true") != "false"
  end

  def self.check!(identity:, content:, scene: 2)
    return if content.blank?
    appid, openid = identity&.appid, identity&.openid
    client, token, key = gateway(appid)
    # v2 requires an identity issued by the app whose token checks it.
    # Email/SMS-only accounts use the identity-independent text endpoint;
    # never trust a client openid.
    body = { content: content }
    body.merge!(version: 2, scene: scene, openid: openid) if openid.present?
    data = parse(client.post("https://api.weixin.qq.com/wxa/msg_sec_check",
      params: { access_token: token }, json: body))
    raise WechatSafetyIdentity::LoginRequired if identity && [40003, 61010].include?(data["errcode"].to_i)
    if [40001, 40014, 42001].include?(data["errcode"].to_i)
      Rails.cache.delete(key)
      raise Unavailable
    end
    raise Rejected if data["errcode"] == 87014
    raise Unavailable unless data["errcode"] == 0
    if body[:version] == 2
      suggestion = data.dig("result", "suggest")
      raise Unavailable if suggestion.blank?
      raise Rejected unless suggestion == "pass"
    end
    true
  rescue JSON::ParserError, HTTPX::Error
    raise Unavailable
  end

  def self.check_image!(bytes, appid: nil)
    client, token, key = gateway(appid)
    require "tempfile"
    Tempfile.create(["safety-image", ".jpg"]) do |file|
      file.binmode
      file.write(bytes)
      file.rewind
      data = parse(client.post("https://api.weixin.qq.com/wxa/img_sec_check",
        params: { access_token: token }, form: { media: file }))
      if [40001, 40014, 42001].include?(data["errcode"].to_i)
        Rails.cache.delete(key)
        raise Unavailable
      end
      raise Rejected if data["errcode"] == 87014
      raise Unavailable unless data["errcode"] == 0
    end
    true
  rescue JSON::ParserError, HTTPX::Error
    raise Unavailable
  end

  def self.gateway(appid = nil)
    client = HTTPX.with(timeout: { operation_timeout: 10 })
    token = WechatMiniprogramApps.access_token(appid, client) do |response|
      data = parse(response)
      raise Unavailable if data["access_token"].blank?
      data["access_token"]
    end
    [client, token, WechatMiniprogramApps.token_cache_key(appid || WechatMiniprogramApps.default_appid)]
  rescue WechatMiniprogramApps::NotConfigured
    raise Unavailable
  end
  private_class_method :gateway

  def self.parse(response)
    raise Unavailable if response.is_a?(HTTPX::ErrorResponse) || response.status != 200
    data = JSON.parse(response.body.to_s)
    raise Unavailable unless data.is_a?(Hash)
    data
  end
  private_class_method :parse
end
