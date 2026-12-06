# Search (design/SEARCH_PLAN.md): trigram indexes for the group and user name
# matches, which were sequential scans, and the anonymous search log.
# Concurrent and guarded like AddHotPathIndexes: boot runs db:prepare, Surf
# shares this database, and the soda line applies migrations by hand.
class AddSearchIndexesAndLogs < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  TRIGRAM_INDEXES = {
    groups: %i[name nickname],
    users: %i[name nickname]
  }.freeze

  def up
    create_table :search_logs, id: :string, if_not_exists: true do |t|
      t.string :keyword, null: false
      t.string :tab, null: false
      t.jsonb :result_counts, null: false, default: {}
      t.string :clicked_type
      t.integer :clicked_position
      t.datetime :created_at, null: false
    end
    add_index :search_logs, :created_at, algorithm: :concurrently, if_not_exists: true

    add_trigram_indexes
  end

  def down
    TRIGRAM_INDEXES.each do |table, columns|
      columns.each { |column| remove_index table, name: trigram_index_name(table, column), if_exists: true }
    end
    drop_table :search_logs, if_exists: true
  end

  private

  # If the role cannot create pg_trgm, search still works, just unindexed.
  def add_trigram_indexes
    execute "CREATE EXTENSION IF NOT EXISTS pg_trgm"
    TRIGRAM_INDEXES.each do |table, columns|
      columns.each do |column|
        add_index table, column, using: :gin, opclass: :gin_trgm_ops, name: trigram_index_name(table, column),
          algorithm: :concurrently, if_not_exists: true
      end
    end
  rescue ActiveRecord::StatementInvalid => e
    say "skipping search trigram indexes: #{e.message.lines.first}"
  end

  def trigram_index_name(table, column)
    "index_#{table}_on_#{column}_trgm"
  end
end
