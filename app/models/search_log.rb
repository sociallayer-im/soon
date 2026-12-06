# One search a person ran on the search page, and what they clicked, with
# nothing that identifies them: no user, IP or user agent
# (design/SEARCH_PLAN.md §5). Kept RETENTION, then SearchLogCleanupJob drops it.
class SearchLog < ApplicationRecord
  RETENTION = 90.days
  TABS = %w[all event group user].freeze
  CLICK_TYPES = %w[event group user].freeze

  scope :expired, -> { where(created_at: ...RETENTION.ago) }

  # A search must never fail because its log line did; the id is what the
  # client sends back with a click, nil when nothing was written.
  def self.record(keyword:, tab:, result_counts:)
    create!(keyword: keyword.downcase.first(100), tab: tab, result_counts: result_counts).id
  rescue => e
    Rails.error.report(e, handled: true)
    nil
  end
end
