class TicketItemBlueprint < Blueprinter::Base
  identifier :id

  fields :status, :ticket_id, :user_id, :event_id, :chain, :txhash, :amount, :discount_value,
         :discount_data, :participant_id, :ticket_type, :group_id, :auth_type, :tracks_allowed,
         :payment_method_id, :coupon_id, :sender_address, :selector_type, :selector_address,
         :original_price, :protocol, :created_at, :group_pass_revoked_at,
         # As charged, not as currently configured — an order keeps the
         # currency it was taken in. nil on crypto orders.
         :currency, :reserved_until, :wechat_fee_bps, :platform_fee_bps, :wechat_fee_cents, :platform_fee_cents, :organizer_net_cents, :legacy_fee_pool

  view :with_profile do
    association :user, blueprint: UserBlueprint
  end

  # The organizer's order list: enough to reconstruct what happened to an
  # order without an audit table.
  #
  # There is no transitions log — status is a single current value — so the
  # history has to come from the timestamps that each transition writes plus
  # the refund rows, which are the only part of an order's life that keeps its
  # own record. That covers what an organizer actually needs to explain: when
  # it was ordered, when the money landed, and every refund with its outcome.
  # A real audit table (design/PAYMENTS_PLAN.md §3.6) would additionally
  # capture expiry and cancellation reasons; this does not.
  view :refund_application do
    field :can_request_refund do |item, options|
      RefundRequest.eligible?(item, options[:viewer]) && item.refund_requests.none? { |request| %w[requested processing].include?(request.status) }
    end
    field :refund_requests do |item, options|
      item.refund_requests.sort_by(&:created_at).reverse.map { |request| JSON.parse(RefundRequestBlueprint.render(request, viewer: options[:viewer])) }
    end
  end
  # A buyer's own order: enough to show and resume it (surf-mini#3).
  view :buyer_order do
    include_view :refund_application
    include_view :with_profile
    fields :payment_provider, :paid_at
    association :ticket, blueprint: TicketRefBlueprint
  end

  # …and its refunds, which the buyer asks for with include_refunds.
  view :buyer_detail do
    include_view :buyer_order
    field :refunds do |item|
      item.refunds.sort_by(&:created_at).map { |refund| refund.slice(:id, :amount, :currency, :status, :full_refund, :created_at) }
    end
  end

  view :order_detail do
    include_view :refund_application
    field :can_refund do |item, options|
      !!options[:viewer] && TicketItemPolicy.new(options[:viewer], item).refund?
    end
    include_view :with_profile

    fields :payment_provider, :provider_ref, :paid_at, :released_at, :reserved_until, :updated_at

    association :ticket, blueprint: TicketRefBlueprint

    # The terms a refund of THIS order would be made on right now: the group's
    # rule, already adjusted for the cases that override it (not a WeChat
    # order; the organizer cancelled the event). The refund dialog shows the
    # organizer what the buyer will receive before they confirm.
    field :refund_fee_mode do |item, _options|
      Ticketing::RefundTerms.mode_for(item)
    end
    field :refund_fee_percent do |item, _options|
      item.fee_rates.percent
    end

    # Ordered oldest-first so the client can render them as a timeline without
    # having to know to sort.
    association :refunds, blueprint: RefundBlueprint do |item, _options|
      item.refunds.order(:created_at)
    end

    # The recorded history. Supersedes deriving one from the timestamps above,
    # which could not see a retry, a rejected callback, or the difference
    # between a voluntary refund and a lost dispute.
    association :activities, blueprint: TicketingActivityBlueprint do |item, _options|
      item.ticketing_activities.oldest_first
    end
  end
end
