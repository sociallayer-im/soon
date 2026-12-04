class AddHomeBannerToGroups < ActiveRecord::Migration[8.1]
  def change
    add_column :groups, :home_banner, :string, if_not_exists: true
  end
end
