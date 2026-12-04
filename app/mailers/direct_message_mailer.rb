class DirectMessageMailer < ApplicationMailer
  # Sent by DirectMessageDigestJob. Names the senders, never the text.
  def digest(user_id:, count:, sender_ids:)
    @user = User.find(user_id)
    return if @user.email.blank?

    @count = count
    @senders = User.where(id: sender_ids).index_by(&:id).values_at(*sender_ids).compact
                   .map { |u| u.nickname.presence || u.name.presence || "Someone" }
    @messages_url = "#{WEB_URL}/messages"
    @settings_url = "#{WEB_URL}/messages/settings"
    mail(to: @user.email, subject: "你有 #{count} 条未读私信 · #{count} unread message#{'s' if count != 1}")
  end
end
