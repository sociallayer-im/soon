class AddTitleExplicitToTopics < ActiveRecord::Migration[8.1]
  def change
    add_column :topics, :title_explicit, :boolean
  end
end
