# A refund request against a paid ticket_item. Written as `pending` when the
# organizer or eligible buyer initiates it. A provider callback or
# reconciliation finalizes it after confirming the outcome.
# Full refunds release the seat/coupon/membership; partial refunds move money
# only (design/PAYMENTS_PLAN.md decision #10).
class Refund < ApplicationRecord
  surf_visible_by(:ticket_item_id) { TicketItem.select(:id) }
  include SiteNotifiable
  has_one :refund_request
  belongs_to :ticket_item
  belongs_to :requested_by, class_name: "User", foreign_key: :requested_by_user_id

  validates :amount, numericality: { greater_than: 0 }
  validates :status, inclusion: { in: %w(pending succeeded failed) }

  def apply_stripe_result!(result, source:)
    return unless (dispatch_recoverable? || self_service?) && result["amount"].to_i == amount &&
      result["currency"].to_s.casecmp?(currency)

    ticket_item.with_lock do
      reload
      next if status == "succeeded" || (provider_ref.present? && provider_ref != result["id"])

      update!(provider_ref: result["id"]) if provider_ref.blank?
      case result["status"]
      when "succeeded"
        ticket_item.apply_refund_success!(self, source: source)
      when "failed", "canceled"
        next unless status == "pending"

        reason = result["failure_reason"].presence || "Stripe reported refund #{result['status']}"
        mark_provider_failure!(reason, source: source)
      end
    end
  end

  def mark_provider_failure!(reason, source:)
    ticket_item.with_lock do
      next unless reload.status == "pending"

      update!(status: "failed", error: reason)
      ticket_item.record_activity!("refund_failed", source: source, reason: reason, refund_id: id)
    end
  end
end
