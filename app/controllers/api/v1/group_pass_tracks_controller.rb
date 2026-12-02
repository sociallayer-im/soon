class Api::V1::GroupPassTracksController < Api::BaseController
  BATCH_LIMIT = 100

  before_action :set_group

  # Find specific held passes before updating them. One email can match several
  # passes, so mutations take ticket item IDs.
  def lookup
    emails = params[:emails]
    unless emails.is_a?(Array) && emails.size.between?(1, BATCH_LIMIT) &&
        emails.all? { |email| email.is_a?(String) && email.strip.match?(URI::MailTo::EMAIL_REGEXP) }
      return render_error("provide between 1 and 100 valid email addresses")
    end

    emails = emails.map { |email| email.strip.downcase }.uniq
    users = User.where("LOWER(email) IN (?)", emails)
    items = TicketItem.active_group_passes(users.select(:id), @group.id).includes(:user).order(:id)
    by_email = items.group_by { |item| item.user.email.downcase }
    render json: { recipients: emails.map do |email|
      { email: email, passes: by_email.fetch(email, []).map { |item| pass_row(item) } }
    end }
  end

  def update
    ids = params[:ticket_item_ids]
    unless ids.is_a?(Array) && ids.size.between?(1, BATCH_LIMIT) && ids.all? { |id| id.is_a?(String) && id.present? }
      return render_error("provide between 1 and 100 ticket item IDs")
    end
    operation = params[:operation]
    return render_error("operation must be grant or revoke") unless %w[grant revoke].include?(operation)

    track = @group.tracks.private_tracks.find(params[:track_id])
    items = TicketItem.transaction do
      ids = ids.uniq
      passes = TicketItem.active_group_passes(User.select(:id), @group.id).where(id: ids).order(:id).lock.to_a
      return render_error("all ticket item IDs must identify active group passes in this group") unless passes.size == ids.size

      if operation == "grant" && passes.any? { |item| item.private_track_scope_ids.present? && !item.private_track_scope_ids.include?(track.id) }
        return render_error("one or more dedicated passes do not cover this private track")
      end

      passes.map do |item|
        updated_ids = operation == "grant" ? item.private_track_ids | [track.id] : item.private_track_ids - [track.id]
        changed = updated_ids != item.private_track_ids
        if changed
          item.update!(private_track_ids: updated_ids)
          audit!(item, "private_track_#{operation}", track_id: track.id)
        end
        pass_row(item).merge(changed: changed)
      end
    end
    if operation == "revoke" && items.any? { |item| item[:changed] }
      PrivateTrackPaymentClosureJob.perform_later(group_id: @group.id,
        user_ids: TicketItem.where(id: ids).distinct.pluck(:user_id))
    end
    render json: { passes: items }
  end

  # Defaults are copied when a new pass is issued, including invite claims
  # and checkout. Existing items can be changed with the batch endpoint.
  def configure
    ids = params[:private_track_ids]
    unless ids.is_a?(Array) && ids.size <= BATCH_LIMIT && ids.all? { |id| id.is_a?(String) && id.present? }
      return render_error("provide an array of private track IDs")
    end

    ticket = @group.tickets.where(event_id: @group.group_ticket_event_id, ticket_type: "group").find(params[:ticket_id])
    track_ids = @group.tracks.private_tracks.where(id: ids).pluck(:id).sort
    return render_error("all tracks must be private tracks in this group") unless track_ids == ids.uniq.sort

    import_only = params[:import_only]
    unless import_only.nil? || import_only == true
      return render_error("import_only must be true when provided")
    end

    ticket.with_lock do
      previous_tracks = ticket.private_track_ids
      previous_status = ticket.status
      ticket.private_track_ids = track_ids
      ticket.status = "hidden" if import_only && ticket.status != "inactive"
      if ticket.changed?
        ticket.save!
        audit!(ticket, "private_track_defaults_updated", previous_track_ids: previous_tracks,
          private_track_ids: track_ids, previous_status: previous_status, status: ticket.status)
      end
    end
    render json: { ticket_id: ticket.id, private_track_ids: ticket.private_track_ids, status: ticket.status }
  end

  private

  def set_group
    @group = Group.resolve!(params[:group_id])
    authorize @group, :manage?, policy_class: GroupPolicy
  end

  def pass_row(item)
    { ticket_item_id: item.id, ticket_id: item.ticket_id, title: item.ticket.title,
      private_track_ids: item.private_track_ids }
  end

  def audit!(subject, action, **metadata)
    Ticketing::Activity.create!(subject: subject, action: action, actor: current_user, source: "api", metadata: metadata)
  end
end
