class SurfGroupVisibility < ActiveSupport::CurrentAttributes
  attribute :group_ids

  def self.cache_key
    group_ids ? "surf-#{group_ids.join(',')}" : "main"
  end

  def self.surf_request?(request)
    return true if OauthConfig.provider == "surf"
    return false unless request
    hosts = [request.get_header("HTTP_HOST").to_s.split(":").first, request.host]
    hosts.any? { |host| host.to_s.downcase.delete_suffix(".") == "surf.soda.fan" }
  end

  def self.for_request(request)
    return unless surf_request?(request)
    raw = ENV.fetch("SURF_GROUP_IDS", "")
    # "*": Surf has a database of its own (since 2026-12), so every group in
    # it is Surf's. Unset still fails closed, which is what a Surf host
    # sharing Sola's database needs.
    return if raw.strip == "*"

    raw.split(/[\s,]+/).reject(&:empty?).uniq.sort
  end
end
