# Verifies a Google OAuth access token and returns the verified email, or nil
# if Google doesn't vouch for it. This used to live in the Next.js frontend
# (behind the NEXT_TOKEN shared secret); verifying here means no secret exists
# that can mint a session for an arbitrary email.
#
# The token goes to Google's tokeninfo endpoint, not userinfo: userinfo answers
# for ANY valid access token, so it would accept a token another site obtained
# from its own "Sign in with Google" and replay here — account takeover for
# anyone who ever used that site. tokeninfo reports which OAuth client the
# token was issued to (aud/azp), and only tokens minted for one of our own
# client IDs (GOOGLE_CLIENT_ID, comma-separated if web and other clients share
# this backend) are accepted. With GOOGLE_CLIENT_ID unset nothing is accepted.
#
# httpx for the same reasons as WeChatPayGateway: it neither asks for gzip it
# won't inflate nor silently routes through http_proxy from the environment.
class GoogleAuth
  TOKENINFO_URL = "https://oauth2.googleapis.com/tokeninfo".freeze

  def self.client_ids
    ENV["GOOGLE_CLIENT_ID"].to_s.split(",").map(&:strip).reject(&:blank?)
  end

  def self.verified_email(access_token)
    return nil if access_token.blank?

    allowed = client_ids
    if allowed.empty?
      Rails.logger.error("GoogleAuth: GOOGLE_CLIENT_ID is not set; rejecting Google sign-in")
      return nil
    end

    info = fetch_token_info(access_token)
    return nil unless info.is_a?(Hash)

    audience = [info["aud"], info["azp"]].compact.map(&:to_s)
    return nil unless audience.any? { |id| allowed.include?(id) }
    return nil if info["exp"].present? && info["exp"].to_i <= Time.now.to_i

    email = info["email"].to_s.strip.downcase
    return nil if email.blank? || info["email_verified"].to_s != "true"

    email
  end

  # Returns Google's parsed tokeninfo hash, or nil for an invalid token,
  # network failure, or unparseable body.
  def self.fetch_token_info(access_token)
    response = HTTPX.get(TOKENINFO_URL, params: { access_token: access_token },
      headers: { "Accept" => "application/json" })
    return nil if response.is_a?(HTTPX::ErrorResponse) || response.status != 200

    JSON.parse(response.body.to_s)
  rescue JSON::ParserError
    nil
  end
  private_class_method :fetch_token_info
end
