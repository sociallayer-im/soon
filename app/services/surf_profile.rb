module SurfProfile
  DEFAULT_NAME = /\A(?:(?:706|微信|WeChat|Surf|Sola|默认|未命名|匿名)(?:用户|user)|用户)[_-]*\d*\z/i

  def self.nickname(value)
    return unless value.is_a?(String)
    key = value.unicode_normalize(:nfkc).gsub(/[[:space:]\p{Cc}\p{Cf}\u034f\ufe00-\ufe0f]/, "")
    value unless key.empty? || DEFAULT_NAME.match?(key)
  end
end
