class Api::V1::ParticipantsController < Api::BaseController
  # Reading the attendee list is as public as reading the event: the same list
  # has always been embedded in GET /events/:id, which anonymous visitors may
  # call. Now that the detail page can ask for the event without it, that page
  # has to be able to fetch it separately — including for a signed-out visitor,
  # who could see it before.
  skip_before_action :authenticate!, only: %i[index]
  before_action :authenticate_optional!, only: %i[index]
  before_action :set_event, except: %i[mine registration]

  # Registration, review and check-in for third-party apps (design/
  # SOCIAL_PROFILE.md §8.5). Paid tickets stay on sola.day: create already
  # refuses ticketed events, and destroy refuses a withdrawal that would
  # release orders.
  oauth_scope "events:read",  only: %i[index]
  oauth_scope "events:write", only: %i[create update destroy approve reject check_in]

  # GET /api/v1/events/:event_id/participants
  #
  # Withdrawn participants are soft-deleted (status "cancelled") and must not
  # appear in the attendee list — before the soft delete they were removed
  # outright, so nothing downstream expects to see them.
  def index
    # Gate on the EVENT, which this action never did: a token was required but
    # nothing checked it against the event, so any signed-in user could list
    # the attendees of a draft or private one. Matching EventPolicy#show? ties
    # the list to the same visibility rule as the event that owns it.
    authorize @event, :show?
    roster_manager = roster_manager?
    include_email = params[:include_email] == "true"
    return render_error("Forbidden", status: :forbidden) if include_email && !roster_manager

    status = params[:status].presence
    scope = if status
      return render_error("Forbidden", status: :forbidden) unless roster_manager
      unless %w[pending declined maybe waitlisted].include?(status)
        return render_error("unknown participant status")
      end
      matches = @event.participants.where(status: status)
      status == "waitlisted" ? matches.order(:waitlisted_at, :id) : matches
    else
      @event.participants.confirmed_public
    end
    opts = {}
    opts[:view] = :with_message if roster_manager
    opts[:view] = :roster_export if include_email
    render_collection scope.includes(:user), blueprint: ParticipantBlueprint, **opts
  end

  # GET /api/v1/registrations — the signed-in user's registrations.
  def mine
    registrations = current_user.participants.where.not(status: "cancelled")
    events = Event.where(id: registrations.select(:event_id)).with_track_access(current_user)
    scope = registrations.where(event_id: events.select(:id))
                         .includes(event: [ :group, :place, :venue, :owner, :track, { tickets: :payment_methods } ])
                         .order(Arel.sql("registered_at DESC NULLS LAST"), id: :desc)
    limit = params.fetch(:limit, PAGY_DEFAULT_LIMIT).to_i
    limit = PAGY_DEFAULT_LIMIT if limit <= 0
    pagy = Pagy::Offset.new(count: scope.count, page: params.fetch(:page, 1).to_i, limit: [ limit, PAGY_MAX_LIMIT ].min)
    data = pagy.records(scope).map { |participant| registration_payload(participant) }
    render json: { data: data, meta: pagy_metadata(pagy) }
  end

  # GET /api/v1/registrations/:id
  def registration
    participant = current_user.participants.includes(event: [ :group, :place, :venue, :owner, :track, { tickets: :payment_methods } ]).find(params[:id])
    return render_not_found unless EventPolicy.new(current_user, participant.event).private_track_access?

    render json: registration_payload(participant, detail: true)
  end

  # POST /api/v1/events/:event_id/participants
  def create
    authorize @event, :join?
    @event.with_lock do
      return render_error("register through an event ticket") if @event.tickets.exists?


      return render_error("registration is closed") if @event.registration_closed?

      if @event.form_id && FormBuilder.missing_required_answers?(@event.form.form_fields, params[:form_answers])
        return render_error("missing required form fields")
      end

      is_manager = current_user.memberships.exists?(group: @event.group, role: %w[manager owner])
      status = params.dig(:participant, :status) || "attending"
      return render_error("invalid registration status") unless %w[attending pending maybe].include?(status)

      # Only require_approval puts a join up for review. An application form
      # just collects answers; it does not imply approval on its own.
      status = "pending" if @event.require_approval && !is_manager

      existing = @event.participants.find_by(user_id: current_user.id)
      # Re-joining after withdrawing REUSES the soft-deleted row — (user_id,
      # event_id) is unique, so a second insert would fail. A rejected applicant
      # may re-apply for the same reason a withdrawn one may re-join: neither
      # holds a seat, and "declined" is not meant to be a permanent ban — the
      # transition table has allowed declined → pending/attending all along, it
      # was only this guard that made it unreachable. Anything else that already
      # exists is still a duplicate join and rejected as before.
      if existing&.status == "waitlisted"
        return render json: ParticipantBlueprint.render(existing, view: :with_message)
      end

      if existing && !existing.cancelled? && existing.status != "declined"
        return render_error("User can only participate once per event")
      end

      # registered_at is re-stamped on reuse: they signed up again, and the old
      # value would misreport when. It is set on this path at all because the
      # ticket flow always stamped it and the free/direct join never did,
      # leaving the signup time blank for exactly the events that have no
      # tickets.
      participant = existing || @event.participants.new(user: current_user)

      # Only a status that counts toward capacity needs the check — a "pending"
      # join (awaiting approval) doesn't occupy a seat yet, matching sails/'s
      # "only count confirmed attendees; pending waits until approval". A
      # cancelled row occupies nothing, so re-joining takes a seat like a first
      # join does.
      if status == "attending"
        @event.promote_waitlist!(initiator: current_user)
        if (error = @event.participant_capacity_error)
          return render_error(error) unless @event.waitlist_enabled?

          status = "waitlisted"
        end
      end

      now = Time.current
      participant.assign_attributes(status: status, registered_at: now, cancelled_at: nil, checked_in_at: nil,
                                    waitlisted_at: status == "waitlisted" ? now : nil)
      if params[:participant].respond_to?(:key?) && params[:participant].key?(:message)
        participant.message = params[:participant][:message]
      end

      participant.save!
      @event.increment!(:participant_count) if status == "attending"

      if @event.form_id
        # The submission's status has to follow the application's, or the
        # organizer's list keeps showing the old verdict. This matters now that
        # a REJECTED applicant may apply again: without it their submission
        # would still read "rejected" while the participant is back to
        # "pending", and the two views of one application would disagree.
        #
        # A submission is only created when there are answers, though — an
        # empty row for a form nobody filled in is not a response.
        submission = FormSubmission.find_by(form_id: @event.form_id, user_id: current_user.id)
        if params[:form_answers].present?
          submission ||= FormSubmission.new(form_id: @event.form_id, user_id: current_user.id)
          submission.submitted_at = Time.current
        end

        if submission
          # Answers only await review when the participant does; on an event
          # without approval nobody will ever decide them, so they are final.
          submission.status = participant.status == "pending" ? "pending" : "approved"
          submission.save!
          if params[:form_answers].present?
            FormBuilder.record_answers!(submission, params[:form_answers],
                                        FormField.where(form_id: @event.form_id).pluck(:id))
          end
        end
      end

      participant.notify_registration!(initiator: current_user)
      render json: ParticipantBlueprint.render(participant, view: :with_message), status: :created
    end
  rescue ActiveRecord::RecordInvalid => e
    render_error(e.record.errors.full_messages.join(", "))
  end

  # PATCH /api/v1/events/:event_id/participants/:id
  def update
    return destroy if params.dig(:participant, :status) == "cancelled"

    @event.with_lock do
      participant = @event.participants.find(params[:id])
      return render_error("Forbidden", status: :forbidden) unless participant.user_id == current_user.id

      participant.event = @event
      new_status = params.dig(:participant, :status)
      return render_error("invalid registration status") if new_status == "waitlisted"
      if participant.seated? && new_status.present? && new_status != "attending"
        if (error = ticket_withdrawal_error(participant.ticket_items))
          return render_error(error)
        end
      end
      if %w[attending pending].include?(new_status) && participant.status != new_status && @event.tickets.exists?
        return render_error("register through an event ticket; pending registrations require organizer approval")
      end
      if new_status == "pending" && @event.waitlist_enabled?
        return render_error("submit a new application to register")
      end
      if participant.status == "waitlisted" && new_status != "cancelled"
        return render_error("waitlisted participants must wait for an available seat")
      end

      was_seated = participant.seated?
      if new_status == "attending" && !was_seated
        return render_error("registration is closed") if @event.registration_closed?
        # Now that a form no longer forces approval, re-joining through here
        # must not skip its required questions: those are answered via create
        # (or the ticket rsvp), which records the submission this checks for.
        if application_form_unanswered?
          return render_error("submit the application form to register")
        end
        authorize @event, :join? if @event.group.can_join_event == "ticket"
        if @event.waitlist_enabled?
          if @event.require_approval
            return render_error("registration requires approval; submit an application")
          end
          authorize @event, :join? unless @event.group.can_join_event == "ticket"

          @event.promote_waitlist!(initiator: current_user)
          new_status = "waitlisted" if @event.participant_capacity_error
        elsif (error = @event.participant_capacity_error)
          return render_error(error)
        end
      end

      restart = %w[declined cancelled].include?(participant.status) && %w[attending waitlisted].include?(new_status)
      attrs = restart ? { registered_at: Time.current, checked_in_at: nil } : {}
      participant.transition!(new_status, **attrs)
      @event.promote_waitlist!(initiator: current_user) if was_seated && !participant.seated?
      render json: ParticipantBlueprint.render(participant)
    end
  rescue Participant::InvalidTransition => e
    render_error(e.message)
  rescue ActiveRecord::RecordInvalid => e
    render_error(e.record.errors.full_messages.join(", "))
  rescue ActiveRecord::RecordNotFound
    render_not_found
  end

  # DELETE /api/v1/events/:event_id/participants/:id
  #
  # A SOFT delete: the row is marked cancelled, never removed. Hard-deleting
  # it destroyed history, and ticket_items.participant_id is a foreign key —
  # so it also raised InvalidForeignKey on every ticketed event (free RSVPs
  # create an order too). Keeping the row preserves the audit trail and lets
  # a later refund still reach the participant.
  def destroy
    if oauth_token && @event.participants.find_by(id: params[:id])&.ticket_items&.exists?
      return render_error("tickets and payments can only be managed on sola.day", status: :forbidden)
    end

    if @event.waitlist_enabled?
      handled = @event.with_lock do
        next false unless @event.waitlist_enabled?

        participant = @event.participants.find(params[:id])
        return render_error("Forbidden", status: :forbidden) unless participant.user_id == current_user.id || roster_manager?

        next false if participant.ticket_items.exists?

        participant.event = @event
        was_seated = participant.seated?
        unless participant.cancelled?
          previous_status = participant.status
          participant.transition!(:cancelled)
          record_withdrawal!(participant, previous_status)
        end
        @event.promote_waitlist!(initiator: current_user) if was_seated
        true
      end
      return head :no_content if handled
    end

    participant = @event.participants.find(params[:id])
    unless participant.user_id == current_user.id || roster_manager?
      return render json: { error: "Forbidden" }, status: :forbidden
    end
    return head :no_content if participant.status == "cancelled" # idempotent

    ActiveRecord::Base.transaction do
      orders = participant.ticket_items.order(:id).lock.to_a
      @event.lock!
      participant.lock!
      next if participant.cancelled?

      previous_status = participant.status
      if participant.user_id == current_user.id
        if (error = ticket_withdrawal_error(orders, confirmed: participant.seated?))
          return render_error(error)
        end
      end

      release_orders!(orders)
      # Cancelling the last live order already withdraws the participant
      # (TicketItem#settle_participant!), so only transition if it didn't.
      # Either way the seat is given back exactly once, by whichever
      # transition! actually ran.
      participant.reload
      participant.transition!(:cancelled) unless participant.cancelled?
      record_withdrawal!(participant, previous_status)
    end
    head :no_content
  rescue TicketItem::PaymentStillOpen => e
    render_error(e.message)
  rescue Participant::InvalidTransition
    # Two withdrawals in flight at once — a double-click on the cancel button,
    # which is a thing people do to a button that reloads the page. The other
    # request already did it, so this one has nothing to report but success.
    head :no_content
  rescue ActiveRecord::RecordNotFound
    render_not_found
  end

  # POST /api/v1/events/:event_id/participants/:id/approve
  #
  # Event owner or group admin/owner moves a pending (requires-approval) participant to attending.
  def approve
    authorize @event, :update?
    with_review_locks do |participant, review_orders|
      return render_error("participant is not pending") unless participant.status == "pending"
      unless EventPolicy.new(participant.user, @event).group_pass_allows_join?
        return render_error("the participant needs a group pass valid for this event")
      end

      return render_error("registration is closed") if @event.registration_closed?

      status = "attending"
      if @event.waitlist_enabled?
        @event.promote_waitlist!(initiator: current_user)
        status = "waitlisted" if @event.participant_capacity_error
      elsif (error = @event.participant_capacity_error(excluding_participant: participant))
        return render_error(error)
      end
      participant.transition!(status)
      deadline = Api::V1::TicketsController::RESERVATION_TTL.from_now
      review_orders.select { |order| order.status == "pending" }.each { |order| order.update!(reserved_until: deadline) }
      sync_form_submission!(participant, "approved")
      if participant.seated?
        participant.notify_registration!(initiator: current_user)
        EventMailer.participant_approved(participant_id: participant.id).deliver_later
      end
      render json: ParticipantBlueprint.render(participant)
    end
  rescue ActiveRecord::RecordNotFound
    render_not_found
  end

  # POST /api/v1/events/:event_id/participants/:id/reject
  #
  # Event owner or group admin/owner declines a pending applicant.
  def reject
    authorize @event, :update?
    with_review_locks do |participant, review_orders|
      return render_error("participant is not pending or waitlisted") unless %w[pending waitlisted].include?(participant.status)

      previous_status = participant.status
      participant.transition!(:declined)
      review_orders.each do |order|
        if order.status == "pending"
          order.cancel(actor: current_user)
        elsif order.status == "succeeded" && order.amount.to_i.zero?
          order.transition!(:cancelled, source: "api", actor: current_user)
          order.release_resources!
        end
      end
      participant.refresh_payment_status! if review_orders.any?
      Activity.create!(item: participant, initiator: current_user, action: "registration/rejection_recorded",
        payload: { event_id: @event.id, user_id: participant.user_id, previous_status: previous_status, status: participant.status })
      sync_form_submission!(participant, "rejected")
      EventMailer.participant_rejected(participant_id: participant.id).deliver_later
      render json: ParticipantBlueprint.render(participant)
    end
  rescue TicketItem::PaymentStillOpen => e
    render_error(e.message)
  rescue ActiveRecord::RecordNotFound
    render_not_found
  end

  private def with_review_locks
    participant = @event.participants.find(params[:id])
    orders = @event.ticket_items.awaiting_registration_approval.where(participant_id: participant.id)
    # Payment and expiry lock orders before the event. If a concurrently
    # submitted ticket changed the set, release the locks and try that set.
    loop do
      stable = Event.transaction(requires_new: true) do
        ids = orders.order(:id).pluck(:id)
        locked = TicketItem.where(id: ids).order(:id).lock.to_a
        @event.lock!
        unless orders.order(:id).pluck(:id) == ids
          raise ActiveRecord::Rollback
        end

        participant.reload
        participant.event = @event
        yield participant, locked
        true
      end
      break if stable
    end
  end

  # POST /api/v1/events/:event_id/participants/check_in
  #
  # Manager scans an attendee at the door: stamps checked_in_at on their
  # participant record. Idempotent — re-checking-in just re-stamps.
  # Deliberately NOT registered_at, which is the RSVP timestamp: sharing one
  # column made every registrant look checked in.
  def check_in
    authorize @event, :update?
    # A waitlisted participant has not been assigned a seat.
    participant = @event.participants.active.where.not(status: "waitlisted").find_by(user_id: params[:user_id])
    return render_error("user is not a participant of this event") unless participant

    unless EventPolicy.new(participant.user, @event).private_track_access?
      return render_error("the participant needs a group pass valid for this private track")
    end

    participant.update!(checked_in_at: Time.current)
    render json: ParticipantBlueprint.render(participant)
  end

  private

  # True when the event's form has required questions this user never
  # submitted answers to.
  def application_form_unanswered?
    return false unless @event.form_id
    return false unless @event.form.form_fields.where(required: true, for_admin: false).exists?

    !FormSubmission.where(form_id: @event.form_id, user_id: current_user.id).where.not(submitted_at: nil).exists?
  end

  # The approval decision lives on the participant; the application form's
  # submission carried its own status that nobody ever advanced, so a decided
  # applicant still read as "pending" in the submissions list.
  def sync_form_submission!(participant, status)
    return unless @event.form_id

    FormSubmission.where(form_id: @event.form_id, user_id: participant.user_id)
                  .update_all(status: status, updated_at: Time.current)
  end

  # Hands back the ticket units and coupon usage the withdrawing participant
  # was holding. The seat is not this method's business — it follows the
  # participant's own status (Participant#sync_event_seat!).
  #
  # A PAID order deliberately stays `succeeded` and keeps its money: an
  # attendee withdrawing is not a refund, and the event owner must still be
  # able to refund it afterwards from the order list — which is why the
  # participant link is left intact too.
  def ticket_withdrawal_error(orders, confirmed: true)
    return "refund required before cancel" if orders.any? { |order| refundable_charge?(order) }
    if confirmed && @event.group&.self_service_ticket_refunds? && orders.any? { |order| order.ticket_type == "event" && order.status == "succeeded" }
      return "manage confirmed tickets on the event page"
    end
  end

  def refundable_charge?(order)
    order.amount.to_i.positive? && order.status.in?(%w[succeeded partially_refunded disputed])
  end

  def record_withdrawal!(participant, previous_status)
    action = participant.user_id == current_user.id ? "registration/withdrawal_recorded" : "registration/removal_recorded"
    Activity.create!(item: participant, initiator: current_user, action: action,
      payload: { event_id: @event.id, user_id: participant.user_id, previous_status: previous_status, status: participant.status })
  end

  def release_orders!(orders)
    orders.each do |item|
      case item.status
      when "pending"
        item.cancel(actor: current_user) # marks cancelled and releases the hold
      when "succeeded"
        # Free/comped: nothing to refund, so retire the order outright. Paid:
        # leave it succeeded and refundable.
        item.transition!(:cancelled, source: "api", actor: current_user) if item.amount.to_i.zero?
        item.release_resources!
      end
    end
  end

  def roster_manager?
    return false unless current_user

    EventPolicy.new(current_user, @event).update? || @event.owner_id == current_user.id
  end

  def registration_payload(participant, detail: false)
    event = participant.event
    rendered = if detail
      EventBlueprint.render_as_hash(
        event,
        view: :extended,
        include_participants: false,
        current_participant: participant,
        reveal_image_note: participant.confirmed_public? || EventPolicy.new(current_user, event).update?
      )
    else
      EventBlueprint.render_as_hash(event)
    end
    payload = {
      "participant" => ParticipantBlueprint.render_as_hash(participant, view: :with_message),
      "event" => rendered
    }
    if detail
      payload["pending_ticket_item_id"] = TicketItem.where(participant_id: participant.id, status: "pending").order(created_at: :desc).pick(:id)
    end
    payload
  end

  def set_event
    @event = Event.find(params[:event_id])
  rescue ActiveRecord::RecordNotFound
    render_not_found
  end

end
