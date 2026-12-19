# groups.events_count came over from the legacy backend and nothing kept it
# up to date, so every group showed 0. Event now maintains it; this fills in
# the existing rows. Safe to run again.
class BackfillGroupsEventsCount < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    execute <<~SQL
      UPDATE groups SET events_count = COALESCE(counts.n, 0)
      FROM groups g
      LEFT JOIN (
        SELECT group_id, COUNT(*) AS n FROM events
        WHERE moderated_at IS NULL
          AND (status IS NULL OR status NOT IN ('cancelled'))
          AND visibility IN ('normal', 'open_registration')
          AND status NOT IN ('draft', 'pending', 'archived')
        GROUP BY group_id
      ) counts ON counts.group_id = g.id
      WHERE groups.id = g.id AND groups.events_count IS DISTINCT FROM COALESCE(counts.n, 0)
    SQL
  end

  def down; end
end
