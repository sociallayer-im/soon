# A client hint may contradict a session, never select between linked accounts.
class WechatSafetyIdentity
  class LoginRequired < StandardError; end

  def self.resolve(user:, session_appid:, header:, referer:)
    hints = [header.to_s.strip.presence, referer.to_s[WechatMiniprogramApps::REFERER, 1]].compact
    return if session_appid == false && hints.empty? # known non-mini-program login

    identities = user.wechat_miniprogram_identities.pluck(:appid, :openid).to_h
    default = WechatMiniprogramApps.default_appid
    identities[default] ||= user.wechat_openid if default && user.wechat_openid.present?

    # Pre-upgrade JWTs have no origin. Only a single identity is unambiguous.
    appid = session_appid.presence
    unless appid
      return if identities.empty? && hints.empty?
      raise LoginRequired unless identities.size == 1
      appid = identities.keys.first
    end
    raise LoginRequired unless hints.all? { |hint| hint == appid }
    raise LoginRequired unless WechatMiniprogramApps.configured?(appid) && identities[appid].present?

    new(appid, identities.fetch(appid))
  end

  attr_reader :appid, :openid

  def initialize(appid, openid)
    @appid = appid
    @openid = openid
  end
end
