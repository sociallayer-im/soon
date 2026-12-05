# The flag / unflag member actions for a Flaggable record. The including
# controller loads the record in a before_action and names it with
# #flaggable_record.
module FlagActions
  extend ActiveSupport::Concern

  def flag
    authorize flaggable_record, :flag?
    flaggable_record.flag!(by: current_user, reason: params[:reason])
    render json: { result: "ok" }
  end

  def unflag
    authorize flaggable_record, :flag?
    flaggable_record.unflag!
    render json: { result: "ok" }
  end
end
