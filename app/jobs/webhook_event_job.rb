# The part StripeWebhookJob and WechatPayWebhookJob share: apply one persisted
# provider delivery exactly once, under its row lock, and record on the order
# it matched what the delivery did. Subclasses implement #handle and set
# @matched_order when they resolve an order.
class WebhookEventJob < ApplicationJob
  private

  def process_event(record)
    record.with_lock do
      return if record.processed_at

      @matched_order = nil
      begin
        handle(record)
      rescue TicketItem::InvalidTransition => error
        record.update!(error: error.message)
      end
      if @matched_order
        @matched_order.record_activity!("callback_processed", source: "webhook",
          provider_event_id: record.id, delivery_count: record.delivery_count, channel_result: record.event_type,
          outcome: record.error.present? ? "rejected" : @matched_order.reload.status)
      end
      record.update!(processed_at: Time.current, matched_order_id: @matched_order&.id)
    end
  end
end
