# Append-only. A group row with both rates nil resumes the platform schedule.
class WechatFeeRule < ApplicationRecord
  Rates = Data.define(:wechat_bps, :platform_bps, :rule_id) do
    def net(amount) = amount * (10_000 - wechat_bps - platform_bps) / 10_000
    def percent = (wechat_bps + platform_bps) / 100.0
    def snapshot(amount)
      wechat = (amount * wechat_bps + 9999) / 10_000
      { wechat_fee_bps: wechat_bps, platform_fee_bps: platform_bps, fee_rule_id: rule_id,
        wechat_fee_cents: wechat, platform_fee_cents: amount - net(amount) - wechat, organizer_net_cents: net(amount) }
    end
  end
  ORIGINAL = Rates.new(100, 300, nil)
  scope :latest, -> { order(effective_at: :desc, created_at: :desc, id: :desc) }

  def self.current(group_id, at: Time.current)
    rows = where(group_id: [nil, group_id]).where(effective_at: ..at)
      .select("DISTINCT ON (group_id) wechat_fee_rules.*").order(:group_id).latest.to_a
    (rows.find { |row| row.group_id && row.wechat_bps } || rows.find { |row| !row.group_id })&.rates || ORIGINAL
  end

  def rates = Rates.new(wechat_bps, platform_bps, id)
end
