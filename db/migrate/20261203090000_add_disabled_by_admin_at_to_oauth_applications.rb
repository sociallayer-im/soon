class AddDisabledByAdminAtToOauthApplications < ActiveRecord::Migration[8.1]
  def change
    # Set when a platform admin disables an app. While present the owner can no
    # longer change the app's status, so an admin takedown can't be undone by
    # the owner simply PATCHing status back to "active".
    add_column :oauth_applications, :disabled_by_admin_at, :datetime, if_not_exists: true
  end
end
