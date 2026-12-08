# Who an organizer's email to an event's registrants reaches
# (EventsController#send_email). One definition, so the count the sender is
# shown and the list the job mails can't disagree.
module EventBroadcast
  # attending  — holds a seat; for a ticketed event only once paid (an unpaid
  #              order is not a registration yet).
  # pending    — applied, awaiting the organizer's approval.
  # waitlisted — on the event's waitlist.
  AUDIENCES = %w[attending pending waitlisted].freeze

  # [email, user_id] pairs, one per address, for active users with an email.
  def self.recipients(event, audiences)
    scopes = audiences.map do |audience|
      case audience
      when "attending" then event.participants.confirmed_public
      when "pending" then event.participants.where(status: "pending")
      when "waitlisted" then event.participants.where(status: "waitlisted")
      else raise ArgumentError, "unknown audience: #{audience}"
      end
    end
    return [] if scopes.empty?

    scopes.reduce(:or).joins(:user)
          .where(users: { active: true })
          .where.not(users: { email: [ nil, "" ] })
          .pluck(Arel.sql("users.email"), :user_id)
          .uniq { |email, _| email.downcase }
  end
end
