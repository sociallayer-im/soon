# Handle availability for the sign-up and group-creation screens.
class Api::V1::HandlesController < Api::BaseController
  skip_before_action :authenticate!
  before_action :authenticate_optional!

  # GET /api/v1/handles/check?name=alice-bob[&for=user]
  # => { name, available, reason, suggestions } — see HandleCheck. Public:
  # whether a handle exists is already public (every profile and group page
  # is). `for=user` with a signed-in caller treats the caller's own handle as
  # theirs rather than taken; group handles never change, so there is no
  # owner to exclude for them.
  def check
    owner = current_user if params[:for] == "user"
    render json: HandleCheck.call(params[:name].to_s.strip, owner:)
  end
end
