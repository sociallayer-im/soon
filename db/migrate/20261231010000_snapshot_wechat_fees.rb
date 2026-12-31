class SnapshotWechatFees < ActiveRecord::Migration[8.1]
  def change
    create_table :wechat_fee_rules, id: :string do |t|
      t.string :group_id
      t.string :user_id, null: false
      t.integer :wechat_bps
      t.integer :platform_bps
      t.datetime :effective_at, null: false
      t.timestamps
      t.index [:group_id, :effective_at]
      t.check_constraint "(group_id IS NOT NULL AND wechat_bps IS NULL AND platform_bps IS NULL) OR
        (wechat_bps IS NOT NULL AND platform_bps IS NOT NULL AND wechat_bps >= 0 AND platform_bps >= 0 AND wechat_bps + platform_bps <= 10000)", name: "valid_wechat_rates"
    end
    change_table :ticket_items do |t|
      t.integer :wechat_fee_bps
      t.integer :platform_fee_bps
      t.integer :wechat_fee_cents
      t.integer :platform_fee_cents
      t.integer :organizer_net_cents
      t.string :fee_rule_id
      t.boolean :legacy_fee_pool, default: false, null: false
    end
    reversible { |dir| dir.up { backfill } }
  end

  def backfill
    # Old accounts settled on pooled net revenue. Preserve that rounding
    # even though each historical order now also has an indicative split.
    execute <<~SQL
      UPDATE ticket_items SET wechat_fee_bps=100, platform_fee_bps=300,
        wechat_fee_cents=ceil(amount::numeric / 100),
        platform_fee_cents=ceil(amount::numeric * 4 / 100) - ceil(amount::numeric / 100),
        organizer_net_cents=floor(amount::numeric * 96 / 100), legacy_fee_pool=true
      WHERE payment_provider='wechat' AND wechat_fee_bps IS NULL
    SQL
  end
end
