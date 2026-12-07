# A group asks to be shown among the homepage's pop-up cities by filling in its
# city and dates; a platform admin approves (which adds the `top` tag the
# homepage reads) or rejects. These columns hold the request, not the result:
# whether a group IS a homepage pop-up city is still the `top` tag.
#
# Guarded like the others: boot runs db:prepare, Surf shares this database,
# and the soda line applies migrations by hand.
class AddPopupCityApplicationToGroups < ActiveRecord::Migration[8.1]
  def change
    add_column :groups, :popup_city_status, :string, if_not_exists: true
    add_column :groups, :popup_city_requested_at, :datetime, if_not_exists: true
    add_column :groups, :popup_city_reviewed_at, :datetime, if_not_exists: true
    add_index :groups, :popup_city_status, where: "popup_city_status = 'pending'",
              name: "index_groups_on_pending_popup_city", if_not_exists: true
  end
end
