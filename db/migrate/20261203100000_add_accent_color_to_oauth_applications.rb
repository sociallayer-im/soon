class AddAccentColorToOauthApplications < ActiveRecord::Migration[8.1]
  # Added by Surf (soon-surf-integration), which shares this database; kept
  # here so Sola's schema matches it. A no-op where Surf already applied it.
  # The one OAuth client whose sign-in page has its own look today: WiConnect's
  # Wi-Fi login (706 and muShenzhen). Its venue portal is #4f2fcc.
  WICONNECT_CLIENT_ID = "sola_10040fb62794e6a699b9c007e2ff2f27".freeze

  def up
    # Optional per-client accent for the hosted sign-in pages; nil means the
    # Surf default. Guarded like every migration here, since production's
    # schema can be ahead of schema_migrations.
    add_column :oauth_applications, :accent_color, :string, if_not_exists: true
    # Only fills an unset value, so re-running never overrides an owner's choice.
    execute <<~SQL
      UPDATE oauth_applications SET accent_color = '#4f2fcc'
      WHERE client_id = '#{WICONNECT_CLIENT_ID}' AND accent_color IS NULL
    SQL
  end

  def down
    remove_column :oauth_applications, :accent_color, if_exists: true
  end
end
