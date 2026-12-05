# Places (or re-places) the JSAPI order for one pending ticket item. Shared by
# the in-WeChat checkout on the site itself (TicketsController#wechat_prepay)
# and the hosted cashier (WechatCashierController), which differ only in where
# the payer's openid comes from and who is signed in.
class WechatPrepay
  class Refused < StandardError
    attr_reader :status

    def initialize(message, status: :unprocessable_entity)
      super(message)
      @status = status
    end
  end

  # Why this registration may not be paid for right now, as [message, status],
  # or nil when it may. The registration has to still be live and approved,
  # and a private track needs the buyer's pass.
  def self.payment_block(ticket_item, user)
    if ticket_item.event && !EventPolicy.new(user, ticket_item.event).private_track_access?
      return [ "a group pass valid for this private track is required", :forbidden ]
    end

    participant = ticket_item.participant
    return [ "registration is no longer active", :unprocessable_entity ] if participant&.status.in?(%w[declined cancelled])
    return [ "registration is awaiting approval — payment is not available until then", :unprocessable_entity ] if participant&.status == "pending"

    nil
  end

  # Returns the prepay_id. Raises Refused when the order stopped being payable
  # (or was never), and lets WechatPayGateway::Error through.
  def self.call(ticket_item, setting, openid:, actor:)
    prepay_id = nil
    ticket_item.with_lock do
      raise Refused, "ticket_item is no longer payable" if ticket_item.status != "pending" || ticket_item.event&.cancellation_started?
      if (block = payment_block(ticket_item, actor))
        raise Refused.new(block.first, status: block.last)
      end

      prepay_id = WechatPayGateway.create_jsapi_order(setting, ticket_item, payer_openid: openid)
      # Hold the seat until just past the point WeChat will still accept
      # payment, so the sweeper is never the thing that expires a payable order.
      # A second prepay on the same order is a retry — the buyer closed the
      # sheet and came back. It changes no status, so this row is the only
      # place it is ever visible.
      ticket_item.record_activity!(
        ticket_item.provider_ref.present? ? "payment_retried" : "prepay_created",
        source: "api", actor: actor, prepay_id: prepay_id, previous_ref: ticket_item.provider_ref,
        credential_version: setting.credential_version
      )
      ticket_item.update!(provider_ref: prepay_id, credential_version: setting.credential_version,
        reserved_until: WechatPayGateway::ORDER_TTL.from_now + 2.minutes)
    end
    prepay_id
  end
end
