# Lets a group's managers route one event's WeChat Pay revenue to the event's
# organizer personally instead of the group's shared pool (Withdrawal).
#
#   events.wechat_payee_id       — set by a group manager; only ever the event
#                                  owner, or nil for "the group".
#   ticket_items.payee_id        — snapshotted from the event when an order is
#                                  placed, so re-pointing an event later never
#                                  moves money that was already collected.
#   withdrawals.payee_id         — nil: a request against the group's pool;
#                                  set: that person's own pool in the group.
#
# Guarded like the others: boot runs db:prepare, Surf shares this database,
# and the soda line applies migrations by hand.
class AddWechatPayee < ActiveRecord::Migration[8.1]
  def change
    add_column :events, :wechat_payee_id, :string, if_not_exists: true
    add_column :ticket_items, :payee_id, :string, if_not_exists: true
    add_column :withdrawals, :payee_id, :string, if_not_exists: true
    add_index :ticket_items, :payee_id, where: "payee_id IS NOT NULL", if_not_exists: true
    add_index :withdrawals, [ :group_id, :payee_id ], if_not_exists: true
  end
end
