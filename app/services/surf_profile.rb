module SurfProfile
  DEFAULT_NAME = /\A(?:(?:706|微信|WeChat|Surf|Sola|默认|未命名|匿名)(?:用户|user)|用户)[_-]*\d*\z/i
  DEFAULT_IMAGE = %r{\A/(?:assets/(?:c8146\.png|defaults/.*)|images/default_avatar/.*)\z}i

  def self.nickname(value)
    return unless value.is_a?(String)
    key = value.unicode_normalize(:nfkc).gsub(/[[:space:]\p{Cc}\p{Cf}\u034f\ufe00-\ufe0f]/, "")
    value unless key.empty? || DEFAULT_NAME.match?(key)
  end

  def self.image?(value)
    uri = URI.parse(value.to_s.strip)
    uri.is_a?(URI::HTTP) && uri.host.present? && !DEFAULT_IMAGE.match?(uri.path)
  rescue URI::InvalidURIError
    false
  end
end
