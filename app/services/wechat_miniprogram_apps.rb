# The WeChat mini programs this API signs users into. They share one user
# database: an AppID only selects which secret redeems a code, and every
# identity is stored as (appid, openid).
#
#   WECHAT_MINIPROGRAM_APP_ID / _APP_SECRET  the original app; also the app a
#                                            request that names none belongs to
#   WECHAT_MINIPROGRAM_APPS                  more apps, "appid:secret,appid:secret"
#
# Secrets stay in the server's environment and are never rendered.
module WechatMiniprogramApps
  class NotConfigured < StandardError; end

  # WeChat sets every mini-program request's Referer to
  # https://servicewechat.com/<appid>/<version>/page-frame.html and the client
  # cannot change it. A forged one gains nothing: a code only redeems with the
  # secret of the app that issued it.
  REFERER = %r{\Ahttps://servicewechat\.com/(wx[0-9a-f]{16})/}

  def self.default_appid
    ENV["WECHAT_MINIPROGRAM_APP_ID"].to_s.strip.presence
  end

  def self.secrets
    apps = {}
    ENV["WECHAT_MINIPROGRAM_APPS"].to_s.split(/[\s,]+/).each do |pair|
      appid, secret = pair.split(":", 2).map(&:strip)
      apps[appid] = secret if appid.present? && secret.present?
    end
    default_secret = ENV["WECHAT_MINIPROGRAM_APP_SECRET"].to_s.strip
    apps[default_appid] = default_secret if default_appid && default_secret.present?
    apps
  end

  def self.configured?(appid)
    secrets.key?(appid.to_s)
  end

  # The app a request comes from: an explicit `appid` parameter, else the
  # Referer WeChat sets, else the original app (older builds send neither
  # outside WeChat's own request path, e.g. in tests and DevTools proxies).
  def self.for_request(appid_param, referer)
    appid_param.to_s.strip.presence || referer.to_s[REFERER, 1] || default_appid
  end

  # [appid, secret]; raises NotConfigured for an app this server does not serve.
  def self.credentials(appid = nil)
    appid = appid.to_s.strip.presence || default_appid
    secret = secrets[appid] if appid
    raise NotConfigured, appid.to_s if secret.blank?
    [appid, secret]
  end

  # Server access_token per app, cached per app (they are independent).
  def self.access_token(appid, client)
    appid, secret = credentials(appid)
    Rails.cache.fetch(token_cache_key(appid), expires_in: 100.minutes) do
      yield client.post("https://api.weixin.qq.com/cgi-bin/stable_token",
        json: { grant_type: "client_credential", appid: appid, secret: secret, force_refresh: false })
    end
  end

  def self.token_cache_key(appid)
    "wechat-mini-access-token:#{appid}"
  end
end
