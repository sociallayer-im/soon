class SubscribeLegacyAdminsToEventMail < ActiveRecord::Migration[8.1]
  # admin_notification has defaulted to true since 2026-08-09, but the rows
  # imported from sails kept that system's default of false: 840 of 890
  # owners and managers were never mailed about an event waiting for them,
  # and none of them chose that. Rows last written before the column's
  # default changed are those imports; anything switched off since then was
  # switched off by a person and stays off.
  def up
    execute <<~SQL
      UPDATE memberships SET admin_notification = TRUE
      WHERE admin_notification = FALSE AND updated_at < '2026-08-09'
    SQL
  end

  def down
  end
end
