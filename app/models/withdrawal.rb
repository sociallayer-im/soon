# One request to settle a GROUP's WeChat Pay revenue out of the platform's
# merchant account (see WechatPaySetting — single-merchant mode means the
# money is sitting there, not in an account any organizer controls). There
# is no transfer API behind this: an operator pays the bank details by hand
# and flips `status`, so `amount` is a snapshot taken at request time, not a
# live balance.
#
# Balance is tracked per GROUP, not per requesting user — a group can have
# several managers, and any of them may request the group's withdrawal
# (TicketsController#wechat_organizer_rejected? requires both the actor and
# the event owner to be a manager/owner before a WeChat-paid ticket can even
# be created, so everyone who could touch this money already has to qualify
# for that role). `user_id` still records who made each individual request,
# for the audit trail — it is never part of the balance calculation.
class Withdrawal < ApplicationRecord
  belongs_to :user
  belongs_to :group
  belongs_to :processed_by, class_name: "User", optional: true
  # Set: a request against this person's own pool in the group — revenue of
  # events whose managers routed it to their organizer (Event#wechat_payee_id,
  # snapshotted per order as TicketItem#payee_id). Nil: the group's shared pool.
  belongs_to :payee, class_name: "User", optional: true

  STATUSES = %w(pending completed rejected).freeze
  validates :status, inclusion: { in: STATUSES }
  validates :amount, numericality: { only_integer: true, greater_than: 0 }
  validates :bank_name, :bank_account_number, :bank_account_name, presence: true
  # An operator types this into a transfer by hand, so store what the bank
  # expects rather than what was pasted: a card number copied as
  # "6222 0000 1234" loses its spaces. Deliberately no format rule beyond
  # that — managers also give non-bank accounts here (an Alipay login is an
  # email or a phone number), and the operator, not a regex, is the judge.
  before_validation :normalize_bank_details, on: :create

  # WeChat takes 1%, sola takes 3% of NET revenue (gross minus whatever was
  # refunded back to the buyer) — see WECHAT_MERCHANT_MATERIALS.md. Kept as
  # integer numerator/denominator, not a Float, because Float can't represent
  # 0.96 exactly and this decides how much money changes hands.
  NET_NUM = 96
  NET_DEN = 100

  # Groups this user organizes (owner/manager) — the groups whose WeChat
  # balance they may view/withdraw. Parent-group managers are deliberately
  # not expanded to child groups here (unlike GroupPolicy#manage? elsewhere)
  # — each group's own manager withdraws its own events' revenue. Revisit if
  # that turns out to be the wrong call for popup-city-style hierarchies.
  def self.manageable_groups(user)
    Group.where(id: Membership.where(user_id: user.id, role: %w[owner manager]).select(:group_id))
  end

  def self.may_manage?(user, group)
    Membership.exists?(user_id: user.id, group_id: group.id, role: %w[owner manager])
  end

  # Groups in which this user has a personal pool: some WeChat order was
  # routed to them. Only the payee themself may see or withdraw it — group
  # managers withdraw the group's pool, never this one.
  def self.personal_groups(user)
    order_groups = TicketItem.left_outer_joins(:event)
                             .where(payment_provider: "wechat", payee_id: user.id)
                             .select(Arel.sql("COALESCE(events.group_id, ticket_items.group_id)"))
    Group.where(id: order_groups)
  end

  def self.may_withdraw_personal?(user, group)
    personal_groups(user).exists?(id: group.id)
  end

  # A refund on a WeChat order can keep the service fee (see
  # Group#wechat_refund_fee_mode). Listed here because the balance arithmetic
  # below is where each mode ends up meaning something.
  REFUND_FEE_MODES = %w[none organizer buyer].freeze

  # Revenue becomes withdrawable when the thing it was paid for has happened:
  # an event's orders once the event has ended, and an order with no event
  # (a group pass, a membership card) this long after it was paid. Until then
  # the money stays in the pool, so a refund — the buyer cancelling, the
  # organizer calling the event off — is paid from the group's own takings
  # rather than from everyone else's.
  HOLD_WITHOUT_EVENT = 7.days

  SETTLED_SQL = <<~SQL.squish.freeze
    COALESCE(events.end_time, events.start_time) <= :now OR
    (events.id IS NULL AND COALESCE(ticket_items.paid_at, ticket_items.created_at) <= :cutoff)
  SQL

  # WeChat orders under this group. Left-joined to event (not inner) and
  # matched on either the order's own group_id (set today for ticket_type
  # == "group" rows) or its event's group_id (the common, ticket_type ==
  # "event" case) — an inner join alone would silently drop any order whose
  # event_id happens to be null.
  #
  # `payee` picks the pool: nil is the group's shared pool (orders routed to
  # nobody), a user is that person's own pool in this group.
  def self.wechat_orders(group, statuses:, currency: "cny", settled_only: false, payee: nil)
    scope = TicketItem.left_outer_joins(:event)
                      .where(payment_provider: "wechat", status: statuses, currency: currency)
                      .where("ticket_items.group_id = :gid OR events.group_id = :gid", gid: group.id)
                      .where(payee_id: payee&.id)
    return scope unless settled_only

    scope.where(SETTLED_SQL, now: Time.current, cutoff: HOLD_WITHOUT_EVENT.ago)
  end

  # Where a group's WeChat money stands, before withdrawals — over all its
  # orders, or only those whose revenue has settled (see HOLD_WITHOUT_EVENT).
  #
  # Per order of amount A, with refunds that paid the buyer P and kept fees F
  # (F_buyer withheld from the buyer, F_org charged to the group):
  #
  #   kept     = A − P − F_buyer          the part of the order not refunded
  #   group's  = kept × 96% − F_org
  #
  # A refund that keeps no fee (mode "none", and every refund made before the
  # modes existed) reduces to the old rule, 96% of what was not refunded.
  # Refunds count while pending as well as once succeeded: a pending one has
  # been sent to WeChat and leaves the merchant account within minutes.
  #
  # F_org is summed over fully refunded orders too. Such an order holds no
  # money, but in "organizer" mode the fee on it is still owed.
  def self.position(group, currency: "cny", settled_only: false, payee: nil)
    live = wechat_orders(group, statuses: %w[succeeded partially_refunded], currency: currency, settled_only: settled_only, payee: payee)
    every = wechat_orders(group, statuses: %w[succeeded partially_refunded refunded], currency: currency, settled_only: settled_only, payee: payee)
    counted = %w[succeeded pending]

    gross = live.sum(:amount)
    refunds = Refund.where(ticket_item_id: live.select(:id), status: counted)
    paid = refunds.group(:status).sum(:amount)
    buyer_fees = refunds.where(fee_bearer: "buyer").sum(:fee_amount)
    organizer_fees = Refund.where(ticket_item_id: every.select(:id), status: counted, fee_bearer: "organizer").sum(:fee_amount)

    kept = gross - paid.values.sum - buyer_fees
    after_fee = kept * NET_NUM / NET_DEN
    {
      gross: gross,
      refunded: paid["succeeded"].to_i,
      refunding: paid["pending"].to_i,
      # The fee on what was kept, plus what refunds withheld from buyers.
      service_fee: kept - after_fee + buyer_fees,
      refund_fees: organizer_fees,
      net: after_fee - organizer_fees
    }
  end

  # What the group has in the pool that no withdrawal has claimed — settled
  # or not. Negative when refunds (or their fees) have outrun what was left
  # after earlier withdrawals. A refund may not take this below zero: that
  # would be paying a buyer back with other groups' money.
  def self.unclaimed_funds(group, currency: "cny", payee: nil)
    position(group, currency: currency, payee: payee)[:net] - withdrawn_amount(group, currency: currency, payee: payee)
  end

  def self.withdrawn_amount(group, currency: "cny", payee: nil)
    where(group: group, payee_id: payee&.id, currency: currency, status: %w[pending completed]).sum(:amount)
  end

  # What's actually been settled and paid out, for the "cumulative
  # withdrawn" figure on the withdrawals page — pending requests aren't
  # money that has moved yet, so they don't belong in this total.
  def self.total_withdrawn(group, currency: "cny", payee: nil)
    where(group: group, payee_id: payee&.id, currency: currency, status: "completed").sum(:amount)
  end

  # Everything a manager needs to check the number they are about to withdraw:
  # what came in, what went back to buyers, what the fees were, what is still
  # held until its event ends, and what has already been asked for or paid.
  def self.breakdown(group, currency: "cny", payee: nil)
    total = position(group, currency: currency, payee: payee)
    settled = position(group, currency: currency, settled_only: true, payee: payee)
    by_status = where(group: group, payee_id: payee&.id, currency: currency, status: %w[pending completed]).group(:status).sum(:amount)
    pending = by_status["pending"].to_i
    completed = by_status["completed"].to_i
    # Never more than the group has overall: fees owed on a refunded upcoming
    # event come out of what has already settled.
    withdrawable = [ settled[:net], total[:net] ].min
    {
      currency: currency,
      gross_amount: total[:gross],
      refunded_amount: total[:refunded],
      refunding_amount: total[:refunding],
      fee_amount: total[:service_fee],
      fee_percent: Ticketing::RefundTerms.fee_percent,
      refund_fee_amount: total[:refund_fees],
      refund_fee_mode: group.wechat_refund_fee_mode,
      # Paid for events that have not ended yet (or passes bought in the last
      # few days): the group's, but not withdrawable until then.
      held_amount: [ total[:net] - withdrawable, 0 ].max,
      hold_days_without_event: HOLD_WITHOUT_EVENT.in_days.to_i,
      pending_amount: pending,
      total_withdrawn: completed,
      available_amount: [ withdrawable - pending - completed, 0 ].max,
      # Refunds, or the fees on them, that landed after the money had already
      # been withdrawn. The group's next sales make it up before anything
      # becomes withdrawable again.
      overdrawn_amount: [ pending + completed - total[:net], 0 ].max
    }
  end

  # What's left to withdraw right now: the group's share of its SETTLED WeChat
  # revenue, minus whatever has already been requested by ANY manager of this
  # group (pending counts too, so a second request — by the same or a
  # different manager — can't double-claim the same money while the first is
  # still awaiting settlement) or paid out.
  #
  # Callers that go on to CREATE a withdrawal from this number must call it
  # inside a `group.with_lock` block (see WithdrawalsController#create) —
  # read here, then insert elsewhere, races two managers' concurrent
  # requests onto the same balance exactly as a single user's two tabs would.
  def self.available_balance(group, currency: "cny", payee: nil)
    breakdown(group, currency: currency, payee: payee)[:available_amount]
  end

  private

  def normalize_bank_details
    self.bank_name = bank_name.to_s.strip
    self.bank_account_name = bank_account_name.to_s.strip
    number = bank_account_number.to_s.strip
    compact = number.gsub(/[\s-]+/, "")
    self.bank_account_number = compact.match?(/\A\d+\z/) ? compact : number
  end
end
