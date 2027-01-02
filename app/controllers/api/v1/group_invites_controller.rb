class Api::V1::GroupInvitesController < Api::BaseController
  before_action :set_group, except: %i[pending show]
  before_action :require_open_group, only: %i[create request_invite send_with_code accept accept_with_code accept_request]
  around_action :serialize_request, only: %i[request_invite create send_with_code]
  before_action :set_invite, only: %i[destroy accept accept_request revoke]

  rescue_from ActiveRecord::RecordInvalid do |e|
    render_error(e.record.errors.full_messages.join(", "))
  end

  INVITE_TTL = 30.days

  # GET /api/v1/groups/:group_id/group_invites
  def index
    authorize @group, :update?, policy_class: GroupPolicy
    render_collection @group.group_invites, blueprint: GroupInviteBlueprint
  end

  # GET /api/v1/group_invites/pending
  def pending
    roles = current_user.memberships.active.where(active: [true, nil]).pluck(:group_id, :role).to_h
    seen_groups = Set.new
    # Email invites to the signed-in address, and recipient-confirmed invites
    # addressed to this account directly.
    addressed = GroupInvite.where(status: "sending", receiver_id: current_user.id)
                           .where("expires_at IS NULL OR expires_at > ?", Time.current)
    invites = GroupInvite.pending_for_email(current_user.email).or(addressed).includes(:group, :sender)
                         .sort_by { |invite| [-GroupInvite::ROLE_RANK.fetch(invite.role), -invite.created_at.to_f, invite.id] }
                         .select do |invite|
      next false unless invite.available_for_membership?
      next true unless invite.membership_only?

      current_rank = GroupInvite::ROLE_RANK.fetch(roles[invite.group_id], -1)
      GroupInvite::ROLE_RANK.fetch(invite.role) > current_rank && seen_groups.add?(invite.group_id)
    end
    render json: GroupInviteBlueprint.render(invites)
  end

  # GET /api/v1/group_invites/:id
  #
  # Standalone lookup for the invite-preview page (/invite/:id), which has no
  # group_id in its URL. See GroupInvitePolicy#view? for who may see what.
  def show
    invite = GroupInvite.find(params[:id])
    authorize invite, :view?
    render json: GroupInviteBlueprint.render(invite)
  end

  # Admin-scoped member picker. Phone lookup is exact; no phone/email is exposed.
  def lookup
    authorize @group, :update?, policy_class: GroupPolicy
    keyword = params[:keyword].to_s.strip
    return render json: { users: [] } if keyword.length < 2
    phone = PhoneNumber.normalize(keyword)
    users = if phone
      User.where(active: true, phone: phone)
    else
      query = "%#{User.sanitize_sql_like(keyword)}%"
      User.where(active: true).where("name ILIKE :q OR nickname ILIKE :q", q: query)
    end
    render json: { users: users.order(:created_at).limit(10).map { |u|
      { id: u.id, name: u.name, nickname: u.nickname, image_url: u.image_url,
        already_member: @group.memberships.active.exists?(user_id: u.id) }
    } }
  end

  # POST /api/v1/groups/:group_id/group_invites
  #
  # Known users are added to the group directly (no invite record created).
  # Only email addresses with no matching user get a real GroupInvite.
  def create
    authorize @group, :update?, policy_class: GroupPolicy

    role = params[:role].presence || "member"
    if role == "owner"
      return render_error("群组仅允许一位群主，暂不支持交接", status: :forbidden)
    end
    receivers = params[:receivers]
    unless receivers.is_a?(Array) && receivers.present?
      return render_error("provide at least one recipient")
    end
    return render_error("maximum 50 receivers") if receivers.length > 50

    results = receivers.map { |address| send_invite_to(address, role) }
    render json: { results: results }
  end

  # DELETE /api/v1/groups/:group_id/group_invites/:id
  def destroy
    authorize @invite, :cancel?
    unless record_invite_end!("cancelled", from: %w[sending requesting])
      return render_error("该邀请或申请已处理，请刷新", status: :conflict)
    end
    head :no_content
  end

  # POST /api/v1/groups/:group_id/group_invites/:id/revoke
  def revoke
    authorize @invite, :revoke?
    record_invite_end!("revoked")
    render json: GroupInviteBlueprint.render(@invite)
  end

  # POST /api/v1/groups/:group_id/group_invites/:id/accept
  #
  # Recipient accepts an email invite.
  def accept
    @group.with_lock do
      @invite.reload(lock: true)
      return render_error("邀请已失效") if @invite.role == "owner" || !@group.active? || @group.review_status != "approved"
      unless @invite.accepted? && @invite.receiver_id == current_user.id
        recipient = @invite.receiver_id == current_user.id || @invite.email_recipient?(current_user.email)
        unless @invite.sending? && recipient
          return render_error("invite is not for this user or is no longer available")
        end
        return render_error("invite expired") if @invite.expired?

        @invite.accept!(current_user)
      end
      GroupInvite.clear_redundant_membership_invites!(@group, current_user)
      render json: GroupInviteBlueprint.render(@invite)
    end
  end

  # POST /api/v1/groups/:group_id/group_invites/:id/accept_request
  #
  # Manager approves a self-service join request. The member being granted is
  # whoever requested (@invite.receiver_id), not the approving manager.
  def accept_request
    authorize @group, :update?, policy_class: GroupPolicy
    @group.with_lock do
      @invite.reload(lock: true)
      return render_error("邀请已失效") if @invite.role == "owner" || !@group.active? || @group.review_status != "approved"
      return render_error("invite is not a pending request", status: :conflict) unless @invite.status == "requesting"
      return render_error("request expired") if @invite.expired?

      user = User.find(@invite.receiver_id)
      @invite.accept!(user)
      GroupInvite.clear_redundant_membership_invites!(@group, user)
    end
    render json: GroupInviteBlueprint.render(@invite)
  end

  # POST /api/v1/groups/:group_id/group_invites/request_invite
  #
  # Self-service join request.
  def request_invite
    if @group.memberships.active.exists?(user_id: current_user.id)
      return render_error("already a member")
    end
    pending = GroupInvite.find_by(group: @group, receiver_id: current_user.id, status: "requesting")
    if pending
      return render(json: GroupInviteBlueprint.render(pending)) unless pending.expired?
      pending.update(status: "cancelled")
    end

    invite = GroupInvite.create(group: @group, receiver_id: current_user.id, status: "requesting", role: "member",
      expires_at: INVITE_TTL.from_now)
    render json: GroupInviteBlueprint.render(invite), status: :created
  end

  # POST /api/v1/groups/:group_id/group_invites/send_with_code
  #
  # Manager generates a reusable invite code. Status never flips to accepted — it's reusable.
  def send_with_code
    authorize @group, :update?, policy_class: GroupPolicy

    role = params[:role].presence || "member"
    if role == "owner"
      return render_error("群组仅允许一位群主，暂不支持交接", status: :forbidden)
    end
    code = SecureRandom.alphanumeric(8).upcase
    invite = GroupInvite.create(
      group: @group, sender: current_user, role: role,
      receiver_address_type: "code", receiver_address: code,
      status: "sending", expires_at: INVITE_TTL.from_now, message: params[:message]
    )
    render json: GroupInviteBlueprint.render(invite), status: :created
  end

  # POST /api/v1/groups/:group_id/group_invites/accept_with_code
  def accept_with_code
    invite = @group.group_invites.find_by(receiver_address_type: "code", receiver_address: params[:code])
    return render_error("invalid code") unless invite
    # Codes are reusable and stay "sending" while live; revoke/destroy move them
    # to revoked/cancelled, and a code in any other state must stop working.
    return render_error("code revoked") unless invite.sending?
    return render_error("code expired") if invite.expired?

    @group.with_lock do
      return render_error("membership exists") if @group.memberships.exists?(user_id: current_user.id)

      return render_error("邀请已失效") if invite.role == "owner" || !@group.active? || @group.review_status != "approved"
      @group.add_member(current_user.id, invite.role)
      GroupInvite.clear_redundant_membership_invites!(@group, current_user)
    end
    Activity.create(item: invite, initiator: current_user, action: "group_invite/add_member",
      payload: { group_name: @group.name, group_display_name: @group.display_name })
    render json: GroupInviteBlueprint.render(invite)
  end

  private

  def serialize_request(&block)
    @group.with_lock do
      require_open_group
      block.call unless performed?
    end
  end

  def require_open_group
    render_error("群组尚未开放", status: :forbidden) unless @group.active? && @group.review_status == "approved"
  end

  # Returns false when `from` is given and the invite has already moved on.
  def record_invite_end!(status, from: nil)
    @invite.with_lock do
      next true if @invite.status == status
      next false if from && !from.include?(@invite.status)

      previous_status = @invite.status
      @invite.update!(status: status)
      Activity.create!(item: @invite, initiator: current_user, action: "group_invite/#{status}_recorded",
        payload: { group_id: @invite.group_id, previous_status: previous_status, status: status })
      true
    end
  end

  def group_owner?
    current_user.memberships.exists?(group: @group, role: "owner")
  end

  def set_group
    @group = Group.find(params[:group_id])
  end

  def set_invite
    @invite = @group.group_invites.find(params[:id])
  end

  def send_invite_to(address, role)
    unless address.is_a?(String) && address.strip.present?
      return { address: address, result: "error", message: "invalid receiver" }
    end

    original_address = address
    address = address.strip
    if address.include?("@")
      address = address.downcase
      local, domain = address.split("@", 2)
      valid_email = address.bytesize <= 254 && local.bytesize <= 64 &&
        !local.start_with?(".") && !local.end_with?(".") && !local.include?("..") &&
        address.match?(URI::MailTo::EMAIL_REGEXP) && domain.include?(".") &&
        domain.split(".").all? { |label| label.bytesize <= 63 }
      unless valid_email
        return { address: original_address, result: "error", message: "invalid email address" }
      end
    end
    # Normalized with the SAME rules sign-in uses (PhoneNumber ⊂ AuthController)
    # — the invite has to match users.phone verbatim for auto-join to find it.
    phone = PhoneNumber.normalize(address)
    # Phone match comes FIRST when the input reads as one: usernames may be
    # all digits, and a user NAMED "13800138000" must not intercept an invite
    # meant for whoever owns that number.
    user = User.find_by(phone: phone) if phone
    confirm = ActiveModel::Type::Boolean.new.cast(params[:require_confirmation])
    unless phone && confirm
      user ||= User.find_by(name: address) || User.find_by(email: address) || User.find_by(eth: address)
      user ||= User.find_by(id: address)
    end

    # Recipient-confirmed: the person is asked rather than added, and joins
    # when they accept (GroupInvite#accept!).
    if user && confirm
      return { address: address, result: "already_member" } if @group.memberships.active.exists?(user_id: user.id)
      invite = @group.group_invites.where(receiver_id: user.id, status: "sending").where("expires_at IS NULL OR expires_at > ?", Time.current).first
      unless invite
        invite = GroupInvite.create!(group: @group, sender: current_user, receiver: user,
          receiver_address_type: "user", receiver_address: user.id,
          status: "sending", role: role, expires_at: INVITE_TTL.from_now, message: params[:message])
        Activity.create!(item: invite, initiator: current_user, receiver: user, action: "group_invite/send",
          payload: { group_name: @group.name, group_display_name: @group.display_name })
      end
      return { address: address, result: "invited" }
    end

    if user
      membership = @group.memberships.find_by(user_id: user.id)
      if membership && membership.role == "member" && role != "member"
        membership.skip_site_notification = true # the Activity below already notifies this user
        membership.update!(role: role)
        Activity.create(item: membership, initiator: current_user, action: "group_invite/update_role", receiver: user,
          payload: { message: params[:message], group_name: @group.name, group_display_name: @group.display_name })
        return { address: address, result: "role_updated" }
      elsif membership
        return { address: address, result: "already_member" }
      else
        membership = @group.add_member(user.id, role)
        Activity.create(item: membership, initiator: current_user, action: "group_invite/send", receiver: user,
          payload: { message: params[:message], group_name: @group.name, group_display_name: @group.display_name })
        return { address: address, result: "added" }
      end
    elsif address.to_s.include?("@")
      @group.with_lock do
        existing = @group.group_invites.pending_for_email(address).where(ticket_id: nil, badge_id: nil, badge_class_id: nil).first
        return { address: address, result: "already_invited", role: existing.role } if existing

        invite = @group.group_invites.create!(
          sender: current_user, role: role,
          receiver_address_type: "email", receiver_address: address,
          status: "sending", expires_at: INVITE_TTL.from_now,
          message: params[:message]
        )
        GroupMailer.invite(invite_id: invite.id).deliver_later
      end
      return { address: address, result: "invited" }
    elsif phone
      if confirm
        return { address: address, result: "error", message: "no registered user with this phone number" }
      end
      # Re-importing a list that overlaps the last one is the normal case —
      # an existing pending invite for the number is success, not a duplicate.
      if @group.group_invites.pending_for_phone(phone).exists?
        return { address: address, result: "invited" }
      end
      # A member whitelist import. No mail exists to send and no SMS is sent
      # (invite templates aren't registered with the gateway) — the person
      # simply becomes a member the moment they sign in with, or bind, this
      # number (GroupInvite.auto_accept_phone_invites_for). No expiry for the
      # same reason: a whitelist isn't an offer that lapses, and the holder
      # gets no notification that would prompt them to hurry.
      GroupInvite.create!(
        group: @group, sender: current_user, role: role,
        receiver_address_type: "phone", receiver_address: phone,
        status: "sending", expires_at: nil,
        message: params[:message]
      )
      return { address: address, result: "invited" }
    else
      return { address: address, result: "error", message: "invalid receiver" }
    end
  rescue ActiveRecord::RecordInvalid => e
    { address: address, result: "error", message: e.record.errors.full_messages.join(", ") }
  end
end
