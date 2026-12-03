class AddHomeBannerLinkToGroups < ActiveRecord::Migration[8.1]
  def change
    add_column :groups, :home_banner_link, :string, if_not_exists: true
  end
end
