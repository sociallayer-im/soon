class ScopeImageReceiptsToWechatApp < ActiveRecord::Migration[8.1]
  def change
    add_column :content_safety_images, :wechat_appid, :string, default: "", null: false
    add_index :content_safety_images, [:url, :wechat_appid], unique: true
    remove_index :content_safety_images, :url, unique: true
  end
end
