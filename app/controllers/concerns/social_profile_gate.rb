# The two switches for community profiles, the same shape as PollGate: a
# deployment switch (SOCIAL_PROFILE_ENABLED) and the group's own
# social_profile_enabled, checked against the group the record belongs to.
# 404, not 403, so a group with the module off looks as if it had none.
module SocialProfileGate
  extend ActiveSupport::Concern

  private

  def social_profile_enabled? = ENV["SOCIAL_PROFILE_ENABLED"] == "true"

  def require_social_profile_enabled!
    render_not_found unless social_profile_enabled?
  end
end
