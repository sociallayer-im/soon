# Deployment switch for direct messages (design/DIRECT_MESSAGES.md):
# MESSAGES_ENABLED. 404 while off, so the module looks absent.
module DirectMessageGate
  extend ActiveSupport::Concern

  private

  def direct_messages_enabled? = ENV["MESSAGES_ENABLED"] == "true"

  def require_direct_messages_enabled!
    render_not_found unless direct_messages_enabled?
  end
end
