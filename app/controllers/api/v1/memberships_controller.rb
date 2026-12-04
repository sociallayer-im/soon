class Api::V1::MembershipsController < Api::BaseController
  # The member roster is public — group pages show members without login.
  skip_before_action :authenticate!, only: :index
  # Personalizes the team badges only; see MembershipBlueprint.
  before_action :authenticate_optional!, only: :index
  before_action :set_group
  around_action :lock_member_change, only: %i[update destroy]

  # GET /api/v1/groups/:group_id/memberships
  def index
    # Owner, managers, members; then oldest first, so pages are stable.
    roster = @group.memberships.includes(user: :teams)
      .order(Arel.sql("CASE memberships.role WHEN 'owner' THEN 0 WHEN 'manager' THEN 1 ELSE 2 END"), :created_at, :id)
    render_collection roster,
                      blueprint: MembershipBlueprint, member_group_ids: member_group_ids
  end

  # POST /api/v1/groups/:group_id/memberships/check
  def check
    response.headers["Cache-Control"] = "private, no-store"
    authorize @group, :manage?

    fields = %i[email phone].select { |field| params.key?(field) }
    return render_error("provide exactly one of email or phone") unless fields.one?

    field = fields.first
    value = params[field]
    return render_error("invalid #{field}") unless value.is_a?(String)

    value = value.strip
    if field == :email
      return render_error("invalid email") unless value.bytesize <= 254 && value.match?(URI::MailTo::EMAIL_REGEXP)
    else
      value = PhoneNumber.normalize(value)
      return render_error("invalid phone") unless value
    end

    user_ids = User.where(field => value).select(:id)
    zone = @group.timezone == "Hongkong" ? "Asia/Hong_Kong" : @group.timezone
    today = Time.current.in_time_zone(ActiveSupport::TimeZone[zone.presence || "UTC"] || "UTC").to_date
    ticket_valid = TicketItem.active_group_passes(user_ids, @group.id).any? do |item|
      item.ticket&.group_pass_covers_dates?(today..today)
    end

    render json: { member: @group.memberships.active.exists?(user_id: user_ids), ticket_valid: ticket_valid }
  end

  # POST /api/v1/groups/:group_id/memberships/lookup_emails
  def lookup_emails
    authorize @group, :manage?

    ids = params.fetch(:user_ids, [])
    names = params.fetch(:usernames, [])
    unless [ids, names].all? { |values| values.is_a?(Array) && values.all? { |value| value.is_a?(String) && value.strip.present? && value.length <= 255 } }
      return render_error("user_ids and usernames must be arrays of non-empty strings (up to 255 characters each)")
    end
    unless (ids.length + names.length).between?(1, 100)
      return render_error("provide between 1 and 100 user IDs and usernames combined")
    end

    members = User.where(id: @group.memberships.select(:user_id))
    matches = members.where(id: ids.map(&:strip)).or(members.where(name: names.map(&:strip)))
    response.headers["Cache-Control"] = "private, no-store"
    render json: { data: matches.order(:id).pluck(:id, :name, :email).map { |id, name, email|
      { id: id, username: name, email: email }
    } }
  end

  # POST /api/v1/groups/:group_id/memberships
  #
  # Admin-only direct add — membership can otherwise only be gained via GroupInvite
  # (see Api::V1::GroupInvitesController), not self-service.
  def create
    authorize @group, :manage?
    role = params[:role].presence || "member"
    return render_error("only an owner can grant the owner role", status: :forbidden) if role == "owner" && !group_owner?

    user = User.find(params[:user_id])
    if @group.memberships.exists?(user_id: user.id)
      return render_error("membership exists")
    end
    membership = @group.add_member(user.id, role)
    render json: MembershipBlueprint.render(membership), status: :created
  rescue ActiveRecord::RecordInvalid => e
    render_error(e.record.errors.full_messages.join(", "))
  end

  # PATCH /api/v1/groups/:group_id/memberships/:id
  #
  # Two independently-authorized attributes: `role` (a group admin acting on
  # someone) and `admin_notification` (an admin's own mail preference). They're
  # checked separately and only the ones actually sent are written, so toggling
  # a notification setting doesn't require role-change rights and doesn't
  # accidentally clear the role.
  def update
    membership = @group.memberships.find(params[:id])
    attrs = params[:membership] || ActionController::Parameters.new
    writes = {}

    if attrs.key?(:admin_notification)
      raise Pundit::NotAuthorizedError unless can_set_admin_notification?(membership)
      writes[:admin_notification] = ActiveModel::Type::Boolean.new.cast(attrs[:admin_notification])
    end

    if attrs.key?(:role)
      new_role = attrs[:role]
      raise Pundit::NotAuthorizedError unless can_change_role?(membership.role, new_role)

      # Only an owner may grant the owner role or modify an existing owner's role,
      # so an admin can't self-promote to owner or demote the owner.
      if (new_role == "owner" || membership.role == "owner") && !group_owner?
        return render_error("only an owner can change owner-level roles", status: :forbidden)
      end
      if membership.role == "owner" && membership.active? && membership.unexpired? && new_role != "owner" && @group.memberships.active.where(role: "owner").count <= 1
        return render_error("不能取消最后一位群主，请先指定另一位群主")
      end
      writes[:role] = new_role
    end

    return render_error("nothing to update") if writes.empty?

    if membership.update(writes)
      render json: MembershipBlueprint.render(membership)
    else
      render_error(membership.errors.full_messages.join(", "))
    end
  end

  # DELETE /api/v1/groups/:group_id/memberships/:id
  def destroy
    membership = @group.memberships.find(params[:id])
    raise Pundit::NotAuthorizedError unless can_remove?(membership)

    if membership.role == "owner" && membership.active? && membership.unexpired? && @group.memberships.active.where(role: "owner").count <= 1
      return render_error("cannot remove the last owner of a group")
    end

    membership.with_lock do
      Activity.create!(item: membership, initiator: current_user,
        action: membership.user_id == current_user.id ? "membership/leave_recorded" : "membership/removal_recorded",
        payload: { group_id: @group.id, user_id: membership.user_id, role: membership.role })
      membership.destroy!
    end
    head :no_content
  end

  private

  def lock_member_change(&block)
    @group.with_lock(&block)
  end

  def set_group
    @group = Group.resolve!(params[:group_id])
  end

  def can_remove?(membership)
    return true if membership.user_id == current_user.id  # self-leave
    return group_owner? if membership.role == "owner"     # only owners remove owners
    # A manager may not remove another manager, for the same reason they may
    # not demote one (can_change_role?): peers removing each other is how one
    # manager clears out the rest, and removal is strictly worse than demotion.
    # Owners and platform admins still can.
    return group_owner? || current_user.platform_admin? if membership.role == "manager"

    GroupPolicy.new(current_user, @group).manage?         # managers remove plain members
  end

  # Who may change whose role.
  #
  # An owner (or a platform admin) may set any role. A manager may only grow
  # the team: member → manager, never the reverse. Peers being able to strip
  # each other's role is how one manager removes the others; promotion is
  # additive and reversible by the owner, demotion is not something the person
  # losing it can undo.
  #
  # Demotion is the owner's alone — including for a parent group's manager,
  # whose 2026-07-29 grant reads as a two-way toggle
  # (GroupPolicy#can_assign_manager?) but is narrowed here to the promoting
  # half. One rule, stated once: nobody but an owner takes the manager role
  # away.
  def can_change_role?(current_role, new_role)
    policy = GroupPolicy.new(current_user, @group)
    return true if group_owner? || current_user.platform_admin?
    return false unless policy.manage? || policy.can_assign_manager?

    current_role == "member" && new_role == "manager"
  end

  # The setting only governs mail sent to owners and managers, so it is only
  # settable on such a row — flipping it on a plain member would silently do
  # nothing and read back as if it had worked. Otherwise it's the member's own
  # preference; a group admin may also set it for another admin, which is how
  # the member roster's toggle works for an owner tidying up notifications.
  def can_set_admin_notification?(membership)
    return false unless %w[owner manager].include?(membership.role)

    membership.user_id == current_user.id || GroupPolicy.new(current_user, @group).manage?
  end

  def group_owner?
    current_user.memberships.active.exists?(group: @group, role: "owner")
  end
end
