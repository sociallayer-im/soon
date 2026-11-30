class AddWechatWebOpenidToUsers < ActiveRecord::Migration[8.1]
  def change
    add_column :users, :wechat_web_openid, :string
    add_index :users, :wechat_web_openid, unique: true, where: "wechat_web_openid IS NOT NULL"
  end
end
