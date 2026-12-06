# Direct messages (design/DIRECT_MESSAGES.md §4). Not real-time: clients poll.
#
#   GET    /conversations?box=inbox|requests&page=    my conversations
#   GET    /conversations/unread_count                { inbox, requests }
#   POST   /conversations  { to, body }               message someone (starts or continues)
#   GET    /conversations/:id                         one conversation, with can_send
#   GET    /conversations/:id/messages?before=|after= messages, oldest first
#   POST   /conversations/:id/messages  { body }
#   POST   /conversations/:id/read | accept | mute | unmute
#   DELETE /conversations/:id                         clear it, for me only
#   GET    /users/:user_id/dm_permission              may I message this person?
#   POST   /messages/:id/report  { reason }
#   GET    /messages/:id/context                      platform admins, reported messages only
#
# No OAuth scope: a third-party token is refused on every action (§9.5).
class Api::V1::ConversationsController < Api::BaseController
  include DirectMessageGate

  PAGE_SIZE = 20
  MESSAGE_PAGE_SIZE = 30
  PREVIEW_LENGTH = 140

  before_action :require_direct_messages_enabled!
  before_action :set_member, only: %i[show messages create_message read accept mute unmute destroy]

  def index
    box = params[:box] == "requests" ? "request" : "inbox"
    scope = visible_members.where(status: box)
    scope = scope.where.not(conversations: { id: blocked_conversation_ids }) if box == "request"

    page = [ params.fetch(:page, 1).to_i, 1 ].max
    total = scope.count
    members = scope.includes(:conversation).order("conversations.last_message_at DESC, conversations.id DESC")
                   .offset((page - 1) * PAGE_SIZE).limit(PAGE_SIZE).to_a
    render json: {
      data: summaries(members),
      meta: { page: page, limit: PAGE_SIZE, total: total, next_page: (page * PAGE_SIZE < total ? page + 1 : nil) }
    }
  end

  def unread_count
    inbox = unread_messages_for(visible_members.where(status: "inbox", muted_at: nil)).count
    requests = unread_messages_for(visible_members.where(status: "request")
                 .where.not(conversations: { id: blocked_conversation_ids }))
               .distinct.count(:conversation_id)
    render json: { inbox: inbox, requests: requests }
  end

  def create
    recipient = User.find_by(id: params[:to]) || User.find_by(name: params[:to])
    return render_not_found unless recipient

    message = DirectMessaging.deliver!(sender: current_user, recipient: recipient, body: params[:body])
    render json: { conversation_id: message.conversation_id, message: message_json(message) }, status: :created
  rescue DirectMessaging::Refused => e
    render json: { error: e.message, code: e.code }, status: e.status
  rescue ActiveRecord::RecordInvalid => e
    render_error(e.record.errors.full_messages.join(", "))
  end

  def show
    render json: summaries([ @member ]).first.merge(permission_json(other_user))
  end

  def messages
    scope = @member.visible_messages.order(created_at: :desc, id: :desc)
    if params[:after].present?
      anchor = @member.conversation.messages.find_by(id: params[:after])
      scope = scope.where("(messages.created_at, messages.id) > (?, ?)", anchor.created_at, anchor.id) if anchor
    elsif params[:before].present?
      anchor = @member.conversation.messages.find_by(id: params[:before])
      scope = scope.where("(messages.created_at, messages.id) < (?, ?)", anchor.created_at, anchor.id) if anchor
    end
    page = scope.limit(MESSAGE_PAGE_SIZE + 1).to_a
    has_more = page.size > MESSAGE_PAGE_SIZE
    render json: { data: page.first(MESSAGE_PAGE_SIZE).reverse.map { |m| message_json(m) }, has_more: has_more }
  end

  def create_message
    unless other_user
      return render json: { error: "this person cannot be messaged", code: "unavailable" }, status: :forbidden
    end

    message = DirectMessaging.deliver!(sender: current_user, recipient: other_user,
                                       body: params[:body], conversation: @member.conversation)
    render json: message_json(message), status: :created
  rescue DirectMessaging::Refused => e
    render json: { error: e.message, code: e.code }, status: e.status
  rescue ActiveRecord::RecordInvalid => e
    render_error(e.record.errors.full_messages.join(", "))
  end

  def read
    latest = @member.conversation.last_message_at
    @member.update!(last_read_at: [ latest, @member.last_read_at ].compact.max || Time.current)
    render json: { result: "ok" }
  end

  def accept
    @member.update!(status: "inbox")
    render json: { result: "ok" }
  end

  def mute
    @member.update!(muted_at: @member.muted_at || Time.current)
    render json: { result: "ok" }
  end

  def unmute
    @member.update!(muted_at: nil)
    render json: { result: "ok" }
  end

  # Hides the history for me. The other side keeps theirs; a new message
  # brings the conversation back (a request stays a request).
  def destroy
    now = Time.current
    @member.update!(cleared_at: now, last_read_at: now)
    head :no_content
  end

  def permission
    user = User.find_by(id: params[:user_id]) || User.find_by(name: params[:user_id])
    return render_not_found unless user

    render json: permission_json(user).merge(conversation_id: Conversation.between(current_user, user)&.id)
  end

  def report
    message = Message.find(params[:id])
    member = ConversationMember.find_by(conversation_id: message.conversation_id, user_id: current_user.id)
    return render_not_found unless member
    return render_error("you cannot report your own message") if message.sender_id == current_user.id

    report = current_user.reports.create!(target_type: "Message", target_id: message.id,
                                          reason: params[:reason].to_s.strip.presence || "direct message")
    render json: ReportBlueprint.render(report), status: :created
  end

  # What a platform admin may read: a reported message and the 20 before it
  # in that conversation — never a conversation nobody reported (§9.6).
  def context
    return render_error("Forbidden", status: :forbidden) unless current_user.platform_admin?

    message = Message.find(params[:id])
    return render_not_found unless Report.exists?(target_type: "Message", target_id: message.id)

    earlier = message.conversation.messages.where("(created_at, id) < (?, ?)", message.created_at, message.id)
                     .order(created_at: :desc, id: :desc).limit(20).to_a.reverse
    users = User.where(id: message.conversation.user_ids).index_by(&:id)
    render json: {
      message: message_json(message),
      earlier: earlier.map { |m| message_json(m) },
      users: message.conversation.user_ids.map { |id| users[id] && JSON.parse(UserBlueprint.render(users[id])) }.compact
    }
  end

  private

  def set_member
    @member = ConversationMember.includes(:conversation).find_by(conversation_id: params[:id], user_id: current_user.id)
    render_not_found unless @member
  end

  def other_user
    @other_user ||= User.find_by(id: @member.conversation.other_user_id(current_user))
  end

  # My memberships whose conversation has a message I can still see.
  def visible_members
    current_user.conversation_members.joins(:conversation)
                .where.not(conversations: { last_message_at: nil })
                .where("conversation_members.cleared_at IS NULL OR conversations.last_message_at > conversation_members.cleared_at")
  end

  def unread_messages_for(members)
    Message.joins("JOIN conversation_members cm ON cm.conversation_id = messages.conversation_id")
           .where(cm: { id: members.select(:id) })
           .where("messages.sender_id IS DISTINCT FROM cm.user_id")
           .where("messages.created_at > COALESCE(cm.last_read_at, '-infinity')")
           .where("messages.created_at > COALESCE(cm.cleared_at, '-infinity')")
  end

  def blocked_conversation_ids
    blocked = Block.where(user_id: current_user.id).pluck(:target_user_id) |
              Block.where(target_user_id: current_user.id).pluck(:user_id)
    return [] if blocked.empty?

    Conversation.where(user_low_id: current_user.id, user_high_id: blocked)
                .or(Conversation.where(user_high_id: current_user.id, user_low_id: blocked)).pluck(:id)
  end

  def summaries(members)
    return [] if members.empty?

    conversations = members.map(&:conversation)
    others = User.where(id: conversations.map { |c| c.other_user_id(current_user) }).index_by(&:id)
    unread = unread_messages_for(ConversationMember.where(id: members.map(&:id))).group("messages.conversation_id").count
    last = Message.where(conversation_id: conversations.map(&:id))
                  .select("DISTINCT ON (conversation_id) messages.*")
                  .order(:conversation_id, created_at: :desc, id: :desc).index_by(&:conversation_id)
    i_blocked = Block.where(user_id: current_user.id, target_user_id: others.keys).pluck(:target_user_id)

    members.map do |m|
      c = m.conversation
      other = others[c.other_user_id(current_user)]
      last_message = last[c.id]
      visible_last = last_message && (m.cleared_at.nil? || last_message.created_at > m.cleared_at) ? last_message : nil
      {
        id: c.id,
        status: m.status,
        muted: m.muted?,
        blocked: other.present? && i_blocked.include?(other.id),
        other_user: other ? JSON.parse(UserBlueprint.render(other)) : nil,
        last_message: visible_last && message_json(visible_last, preview: true),
        last_message_at: c.last_message_at,
        unread_count: unread[c.id] || 0,
        last_read_at: m.last_read_at
      }
    end
  end

  def permission_json(user)
    return { can_send: false, reason: "unavailable" } unless user

    refused = DirectMessaging.refusal(current_user, user)
    { can_send: refused.nil?, reason: refused&.code }
  end

  def message_json(message, preview: false)
    body = preview ? message.body.truncate(PREVIEW_LENGTH) : message.body
    { id: message.id, conversation_id: message.conversation_id, sender_id: message.sender_id,
      body: body, created_at: message.created_at, mine: message.sender_id == current_user.id }
  end
end
