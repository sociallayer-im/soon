# Indexes for the queries production spends its time on (pg_stat_user_tables,
# 2026-12-04: events had 1.13M sequential scans reading 20.7 billion rows).
# Each index names the query that needs it. Built concurrently so the boot-time
# db:prepare never locks a hot table; guarded because Surf shares this database
# and production's schema has run ahead of schema_migrations before.
class AddHotPathIndexes < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    # Upcoming lists, /discover and the follows feed filter on end_time with no
    # group filter (events#index collection=upcoming, discover#index, follows#feed).
    add_index :events, :end_time, algorithm: :concurrently, if_not_exists: true
    # Group event lists, the calendar and pending_approval: group_id + start_time order/range.
    add_index :events, %i[group_id start_time], algorithm: :concurrently, if_not_exists: true
    # Recurring series lookups (recurring#events, recurring updates).
    add_index :events, :recurring_id, where: "recurring_id IS NOT NULL",
      algorithm: :concurrently, if_not_exists: true
    # TicketingSweeperJob looks for status = 'cancelling' every 5 minutes; almost always empty.
    add_index :events, :id, name: "index_events_cancelling", where: "status = 'cancelling'",
      algorithm: :concurrently, if_not_exists: true

    # followers_count on /users/me (every signed-in page render) and on groups.
    add_index :follows, %i[target_type target_id], where: "status = 'active'",
      name: "index_follows_active_on_target", algorithm: :concurrently, if_not_exists: true

    # HandleName / UserMerger: Domain.where(item_type:, item_id:).
    add_index :domains, %i[item_type item_id], algorithm: :concurrently, if_not_exists: true

    # GroupInvite.pending_for_email / pending_for_phone (sign-in auto-accept,
    # the pending-invites check on every browser session).
    add_index :group_invites, "lower(btrim(receiver_address))", name: "index_group_invites_pending_email",
      where: "status = 'sending' AND receiver_address_type = 'email'",
      algorithm: :concurrently, if_not_exists: true
    add_index :group_invites, :receiver_address, name: "index_group_invites_pending_phone",
      where: "status = 'sending' AND receiver_address_type = 'phone'",
      algorithm: :concurrently, if_not_exists: true

    # activities#index: receiver's notices, newest first.
    add_index :activities, %i[receiver_id created_at], algorithm: :concurrently, if_not_exists: true

    add_title_trigram_index
  end

  def down
    remove_index :activities, %i[receiver_id created_at], if_exists: true
    remove_index :group_invites, name: "index_group_invites_pending_phone", if_exists: true
    remove_index :group_invites, name: "index_group_invites_pending_email", if_exists: true
    remove_index :domains, %i[item_type item_id], if_exists: true
    remove_index :follows, name: "index_follows_active_on_target", if_exists: true
    remove_index :events, name: "index_events_on_title_trgm", if_exists: true
    remove_index :events, name: "index_events_cancelling", if_exists: true
    remove_index :events, :recurring_id, if_exists: true
    remove_index :events, %i[group_id start_time], if_exists: true
    remove_index :events, :end_time, if_exists: true
  end

  private

  # Event search is ILIKE '%q%' (discover#search, events search_title). pg_trgm is a
  # trusted extension, but if the database role can't create it, search keeps
  # working without the index rather than failing the boot.
  def add_title_trigram_index
    execute "CREATE EXTENSION IF NOT EXISTS pg_trgm"
    add_index :events, :title, using: :gin, opclass: :gin_trgm_ops, name: "index_events_on_title_trgm",
      algorithm: :concurrently, if_not_exists: true
  rescue ActiveRecord::StatementInvalid => e
    say "skipping events.title trigram index: #{e.message.lines.first}"
  end
end
