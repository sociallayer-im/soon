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
    scope = if status == "attending" && !roster_manager
      # The Surf mini program asks for status=attending to draw the public
      # attendee avatars — the same people the unfiltered roster shows.
      @event.participants.confirmed_public
    elsif status
      return render_error("Forbidden", status: :forbidden) unless roster_manager
      unless %w[attending awaiting_payment pending declined maybe waitlisted].include?(status)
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
    opts.merge!(manager_review_options(scope)) if roster_manager
    render_collection scope.includes(:user), blueprint: ParticipantBlueprint, **opts
  end

  # GET /api/v1/registrations — the signed-in user's registrations.
  def mine
    return team_registrations if ActiveModel::Type::Boolean.new.cast(params[:team])

    registrations = current_user.participants.where.not(status: "cancelled")
    events = Event.where(id: registrations.select(:event_id)).with_track_access(current_user)
    scope = registrations.where(event_id: events.select(:id))
                         .includes(event: [ :group, :place, :venue, :owner, :track, :event_roles, { tickets: :payment_methods } ])
                         .order(Arel.sql("registered_at DESC NULLS LAST"), id: :desc)
    limit = params.fetch(:limit, PAGY_DEFAULT_LIMIT).to_i
    limit = PAGY_DEFAULT_LIMIT if limit <= 0
    pagy = Pagy::Offset.new(count: scope.count, page: params.fetch(:page, 1).to_i, limit: [ limit, PAGY_MAX_LIMIT ].min)
    data = pagy.records(scope).map { |participant| registration_payload(participant) }
    render json: { data: data, meta: pagy_metadata(pagy) }
  end

  # GET /api/v1/registrations/:id
  def registration
    participant = current_user.participants.includes(event: [ :group, :place, :venue, :owner, :track, :event_roles, { tickets: :payment_methods } ]).find(params[:id])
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
          return render_withdrawal_error(error)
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
  # participant record. Idempotent — re-checking-in by user re-stamps; a
  # rescanned pass keeps the first time.
  # Deliberately NOT registered_at, which is the RSVP timestamp: sharing one
  # column made every registrant look checked in.
  def check_in
    authorize @event, :update?
    # A waitlisted participant has not been assigned a seat.
    seated = @event.participants.active.where.not(status: "waitlisted")
    if params[:token].present?
      # A pass scanned at the door (GET ticket_pass). It names the participant
      # row and its registration time, so a pass from an earlier, withdrawn
      # registration stops working once they register again.
      data = Rails.application.message_verifier(TICKET_PASS_VERIFIER).verified(params[:token], purpose: "check_in")
      return render_error("无效或已过期的票券") unless data.is_a?(Hash) && data["event_id"] == @event.id
      return check_in_team!(data["team_user_id"]) if data["team_user_id"]

      participant = seated.find_by(id: data["participant_id"], registered_at: data["registered_at"])
      return render_error("报名未审核通过或已取消") unless participant
    else
      participant = seated.find_by(user_id: params[:user_id])
      return check_in_team!(params[:user_id]) if !participant && team_member?(params[:user_id])
    end
    return render_error("user is not a participant of this event") unless participant

    # Only a confirmed registration gets in: approved (not pending, declined
    # or "maybe") and paid, or free.
    participant.refresh_payment_status!
    return render_error("registration is not confirmed") unless participant.status == "attending"
    return render_error("ticket is unpaid or no longer valid") unless participant.confirmed_public?

    unless EventPolicy.new(participant.user, @event).private_track_access?
      return render_error("the participant needs a group pass valid for this private track")
    end

    # A pass scanned twice at the door keeps the first entry time.
    participant.update!(checked_in_at: Time.current) unless params[:token].present? && participant.checked_in_at
    render json: ParticipantBlueprint.render(participant)
  end

  TICKET_PASS_VERIFIER = "event-ticket".freeze
  TICKET_PASS_TTL = 15.minutes

  # GET /api/v1/events/:event_id/participants/ticket_pass
  #
  # The holder's short-lived, event-bound entry pass (the Surf mini program
  # renders it as a QR code; check_in redeems it). Only a confirmed public
  # attendee — seated and paid, or free — gets a token; anyone else gets
  # their registration and orders back with token: nil.
  def ticket_pass
    participant = @event.participants.active.find_by(user: current_user)
    if !participant&.confirmed_public? && team_member?(current_user.id)
      token = Rails.application.message_verifier(TICKET_PASS_VERIFIER).generate(
        { "event_id" => @event.id, "team_user_id" => current_user.id }, purpose: "check_in", expires_in: TICKET_PASS_TTL)
      stamp = EventTeamCheckIn.find_by(event: @event, user: current_user)&.checked_in_at
      return render json: { participant: { status: "attending", checked_in_at: stamp, user: UserBlueprint.render_as_hash(current_user) },
                            token: token, expires_in: TICKET_PASS_TTL.to_i, tickets: [], team: true }
    end
    return render_not_found unless participant

    participant.refresh_payment_status!
    eligible = participant.confirmed_public? && EventPolicy.new(current_user, @event).private_track_access?
    token = if eligible
      Rails.application.message_verifier(TICKET_PASS_VERIFIER).generate(
        { "event_id" => @event.id, "participant_id" => participant.id,
          "registered_at" => participant.registered_at&.iso8601(6) },
        purpose: "check_in", expires_in: TICKET_PASS_TTL)
    end
    render json: { participant: ParticipantBlueprint.render_as_hash(participant, own: true),
                   token: token, expires_in: eligible ? TICKET_PASS_TTL.to_i : 0,
                   tickets: TicketItemBlueprint.render_as_hash(participant.ticket_items.includes(:ticket, :user, :refunds, :refund_requests).order(:created_at), view: :buyer_detail, viewer: current_user) }
  end

  private

  # Co-hosts, speakers and other event-team members are admitted on their
  # role, not a ticket (EventTeamCheckIn), once the event is live.
  def team_member?(user_id)
    user = User.find_by(id: user_id)
    user.present? && @event.status.in?(%w[published closed]) && Event.team_for(user).exists?(id: @event.id)
  end

  def check_in_team!(user_id)
    return render_error("活动角色已移除或活动不可入场") unless team_member?(user_id)

    check_in = EventTeamCheckIn.create_or_find_by!(event: @event, user_id: user_id) do |record|
      record.checked_in_at = Time.current
    end
    render json: { status: "attending", checked_in_at: check_in.checked_in_at, team: true,
                   user: UserBlueprint.render_as_hash(User.find(user_id)) }
  end

  # GET /api/v1/registrations?team=true — events the user staffs (co-host,
  # speaker, ...), for the mini program's team admission list.
  def team_registrations
    scope = Event.team_for(current_user).visible_to(current_user).where(status: %w[published closed])
                 .includes(:group, :place, :venue, :owner, :track, :event_roles, { tickets: :payment_methods })
                 .order(start_time: :desc, id: :desc)
    render_collection scope, blueprint: EventBlueprint, event_team_ids: scope.pluck(:id).to_set, viewer_id: current_user.id
  end

  # Form answers and the orders behind each application, for the organizer
  # reviewing it. Only for the rows on this page.
  def manager_review_options(scope)
    # The same window render_collection is about to page out.
    limit = params.fetch(:limit, PAGY_DEFAULT_LIMIT).to_i
    limit = [ limit <= 0 ? PAGY_DEFAULT_LIMIT : limit, PAGY_MAX_LIMIT ].min
    page = [ params.fetch(:page, 1).to_i, 1 ].max
    user_ids = scope.limit(limit).offset((page - 1) * limit).pluck(:user_id)
    answers = {}
    if @event.form_id
      FormSubmission.where(form_id: @event.form_id, user_id: user_ids).includes(form_answers: :form_field).each do |submission|
        answers[submission.user_id] = submission.form_answers.reject { |a| a.form_field.for_admin }.map { |a| { label: a.form_field.label, value: a.value } }
      end
    end
    review_tickets = {}
    TicketItem.where(event_id: @event.id, user_id: user_ids).where.not(participant_id: nil).includes(:ticket).order(:created_at).each do |item|
      (review_tickets[item.participant_id] ||= []) << { id: item.id, title: item.ticket.title, amount: item.amount.to_i, currency: item.currency, status: item.status }
    end
    { manager: true, application_answers: answers, review_tickets: review_tickets }
  end

  # The Surf mini program routes a paid attendee to its refund-application
  # screen on this code; web requests keep main's message, which the web matches.
  def render_withdrawal_error(error)
    return render_error(error) unless error == "refund required before cancel"

    render json: { error: mini_program_text(error), code: "PAID_REFUND_REQUIRED" }, status: :unprocessable_entity
  end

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
      "participant" => ParticipantBlueprint.render_as_hash(participant, view: :with_message, own: true),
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
