# Emails people who have unread direct messages (design/DIRECT_MESSAGES.md §5).
# Runs every 30 minutes. A message is only mentioned once it has sat unread
# for 30 minutes, and each person gets at most one email a day. The email
# names who wrote but never what they wrote. Inbox only: requests, muted
# conversations and people the reader blocked never trigger mail.
class DirectMessageDigestJob < ApplicationJob
  queue_as :mailers

  GRACE = 30.minutes
  INTERVAL = 24.hours
  LOOKBACK = 7.days

  def perform
    return unless ENV["MESSAGES_ENABLED"] == "true"

    pending.each do |user_id, count|
      user = User.find_by(id: user_id)
      next unless user
      # The stamp is the claim: a concurrent run updating zero rows sends nothing.
      claimed = User.where(id: user_id)
                    .where("dm_digest_sent_at IS NULL OR dm_digest_sent_at < ?", INTERVAL.ago)
                    .update_all(dm_digest_sent_at: Time.current) == 1
      next unless claimed

      sender_ids = scope.where("cm.user_id = ?", user_id).group("messages.sender_id")
                        .order(Arel.sql("MAX(messages.created_at) DESC")).limit(3).pluck("messages.sender_id")
      DirectMessageMailer.digest(user_id: user.id, count: count, sender_ids: sender_ids).deliver_later
    rescue => e
      Rails.error.report(e, handled: true, context: { user_id: user_id })
    end
  end

  private

  def pending = scope.group("cm.user_id").count

  def scope
    Message.joins("JOIN conversation_members cm ON cm.conversation_id = messages.conversation_id")
           .joins("JOIN users u ON u.id = cm.user_id")
           .where("cm.status = 'inbox' AND cm.muted_at IS NULL")
           .where("messages.sender_id IS NOT NULL AND messages.sender_id <> cm.user_id")
           .where("messages.created_at > COALESCE(cm.last_read_at, '-infinity')")
           .where("messages.created_at > COALESCE(cm.cleared_at, '-infinity')")
           .where("messages.created_at > COALESCE(u.dm_digest_sent_at, '-infinity')")
           .where("messages.created_at BETWEEN ? AND ?", LOOKBACK.ago, GRACE.ago)
           .where("u.dm_email AND u.active AND u.email IS NOT NULL AND u.email <> ''")
           .where("u.dm_digest_sent_at IS NULL OR u.dm_digest_sent_at < ?", INTERVAL.ago)
           .where("NOT EXISTS (SELECT 1 FROM blocks b WHERE b.user_id = cm.user_id AND b.target_user_id = messages.sender_id)")
  end
end
