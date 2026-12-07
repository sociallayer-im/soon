# Community profiles ("社区名片", design/SOCIAL_PROFILE.md) and the OAuth
# scopes that let Sola Agent read and draft them. Guarded throughout:
# production's schema has run ahead of schema_migrations before, and Surf
# shares this database.
class CreateSocialProfiles < ActiveRecord::Migration[8.1]
  NEW_SCOPES = %w[events:write social_profile:read social_profile:write].freeze
  # OauthApplication::VALID_SCOPES as of this migration, copied so the
  # migration does not change meaning when the model does.
  ALL_SCOPES = %w[
    openid profile email phone wallet
    groups:read events:read badges:read tickets:read
    events:write social_profile:read social_profile:write
  ].freeze

  def up
    # Opt-in per group, as with polls and hackathons.
    add_column :groups, :social_profile_enabled, :boolean, null: false, default: false, if_not_exists: true
    add_column :groups, :can_view_social_profile, :string, default: "member",
      comment: "manager | member | everyone", if_not_exists: true
    add_column :groups, :social_profile_intro, :text, if_not_exists: true

    unless table_exists?(:social_profiles)
      create_table :social_profiles, id: :string do |t|
        t.string   :group_id, null: false
        t.string   :user_id,  null: false
        t.string   :headline
        t.text     :intro
        t.string   :role_tags,  array: true, null: false, default: []
        t.string   :field_tags, array: true, null: false, default: []
        t.text     :offering
        t.text     :seeking
        t.text     :want_to_meet
        t.jsonb    :links, null: false, default: {}
        t.string   :source, null: false, default: "page", comment: "page | agent"
        # Nullable timestamps rather than a status enum, as on topics/polls:
        # unpublished = draft, hidden = taken down by a group manager.
        t.datetime :published_at
        t.datetime :hidden_at
        t.string   :hidden_by_id
        t.timestamps
      end
      add_index :social_profiles, %i[group_id user_id], unique: true
      add_index :social_profiles, %i[group_id published_at]
      add_index :social_profiles, :user_id
      add_index :social_profiles, :role_tags, using: :gin
      add_index :social_profiles, :field_tags, using: :gin
      add_foreign_key :social_profiles, :groups
      add_foreign_key :social_profiles, :users
    end

    # Every registered app may request every scope (users still consent per
    # scope on the consent screen). Only appends what is missing, so
    # re-running is a no-op and nothing an owner set is removed.
    ALL_SCOPES.each do |scope|
      execute <<~SQL
        UPDATE oauth_applications SET allowed_scopes = array_append(allowed_scopes, #{connection.quote(scope)})
        WHERE NOT (#{connection.quote(scope)} = ANY(allowed_scopes))
      SQL
    end
  end

  def down
    drop_table :social_profiles, if_exists: true
    remove_column :groups, :social_profile_intro, if_exists: true
    remove_column :groups, :can_view_social_profile, if_exists: true
    remove_column :groups, :social_profile_enabled, if_exists: true
    # Only the scopes this migration introduced; the older ones it may have
    # added cannot be told apart from ones the owner chose.
    NEW_SCOPES.each do |scope|
      execute "UPDATE oauth_applications SET allowed_scopes = array_remove(allowed_scopes, #{connection.quote(scope)})"
    end
  end
end
