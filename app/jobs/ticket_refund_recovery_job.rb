class TicketRefundRecoveryJob < ApplicationJob
  queue_as :stripe

  def perform
    Refund.where(status: "pending", dispatch_recoverable: true)
          .where(created_at: ...2.minutes.ago).find_each do |refund|
      Ticketing::RefundDispatch.new(refund).recover
    rescue StandardError => error
      Rails.error.report(error, handled: true, context: { refund_id: refund.id })
    end
  end
end
