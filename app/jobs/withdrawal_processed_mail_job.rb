# Tells the manager who asked for a withdrawal how it ended — settled or
# rejected, with the operator's note. Until this existed the only way to find
# out was to keep reopening the withdrawals page.
#
# A job for the same reason as WithdrawalRequestedMailJob: a mail failure must
# never fail (or roll back) the settlement that triggered it. Accounts with no
# email on file (WeChat / phone sign-ins) are simply skipped — the page still
# shows the outcome.
class WithdrawalProcessedMailJob < ApplicationJob
  queue_as :mailers

  def perform(withdrawal_id:)
    withdrawal = Withdrawal.find_by(id: withdrawal_id)
    return unless withdrawal && %w[completed rejected].include?(withdrawal.status)

    email = withdrawal.user&.email
    return if email.blank?

    GroupMailer.withdrawal_processed(withdrawal_id: withdrawal.id, recipient: email).deliver_later
  end
end
