# Deletes search log rows past SearchLog::RETENTION (design/SEARCH_PLAN.md §5).
class SearchLogCleanupJob < ApplicationJob
  queue_as :default

  def perform
    SearchLog.expired.in_batches(of: 5000).delete_all
  end
end
