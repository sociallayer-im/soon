# Who pays the platform's service fee when a WeChat Pay order is refunded.
#
# - groups.wechat_refund_fee_mode: the group's rule, set by a platform admin.
#     none      — the fee is waived on refunded money (the behaviour until now)
#     organizer — the buyer is refunded in full; the fee on the refunded money
#                 stays owed by the group                       (the default)
#     buyer     — the buyer is refunded less the fee
# - refunds.fee_amount / fee_bearer: what a given refund actually did. The
#   rule is copied onto each refund when it is made, so changing a group's
#   mode never rewrites the balance history of refunds already issued — every
#   existing refund keeps fee_amount 0, i.e. "none".
#
# Additive and defaulted: code that predates these columns keeps working, so
# this can run before either backend line is deployed.
class AddRefundFeePolicy < ActiveRecord::Migration[8.1]
  def up
    add_column :groups, :wechat_refund_fee_mode, :string, default: "organizer", null: false, if_not_exists: true,
      comment: "none | organizer | buyer — who bears the service fee on a WeChat Pay refund"
    add_column :refunds, :fee_amount, :integer, default: 0, null: false, if_not_exists: true,
      comment: "minor units of service fee kept on this refund"
    add_column :refunds, :fee_bearer, :string, if_not_exists: true,
      comment: "organizer | buyer — who that fee was charged to; null when none was kept"
  end

  def down
    remove_column :refunds, :fee_bearer, if_exists: true
    remove_column :refunds, :fee_amount, if_exists: true
    remove_column :groups, :wechat_refund_fee_mode, if_exists: true
  end
end
