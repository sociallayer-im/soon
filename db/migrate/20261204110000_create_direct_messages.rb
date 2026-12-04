# One-to-one direct messages (design/DIRECT_MESSAGES.md). Guarded throughout:
# production's schema has run ahead of schema_migrations before, and Surf
# shares this database (it never reads these tables).
class CreateDirectMessages < ActiveRecord::Migration[8.1]
  def up
    # Who may start a conversation with me: everyone | community | following | nobody.
    add_column :users, :dm_policy, :string, null: false, default: "community", if_not_exists: true
    add_column :users, :dm_email, :boolean, null: false, default: true, if_not_exists: true
    add_column :users, :dm_digest_sent_at, :datetime, if_not_exists: true

    unless table_exists?(:conversations)
      create_table :conversations, id: :string do |t|
        # The pair, sorted, so each pair of people has exactly one conversation.
        t.string   :user_low_id,  null: false
        t.string   :user_high_id, null: false
        t.string   :created_by_id, null: false
        t.datetime :last_message_at
        t.timestamps
      end
      add_index :conversations, %i[user_low_id user_high_id], unique: true
      add_index :conversations, :user_high_id
      add_index :conversations, %i[created_by_id created_at]
    end

    unless table_exists?(:conversation_members)
      create_table :conversation_members, id: :string do |t|
        t.string   :conversation_id, null: false
        t.string   :user_id, null: false
        t.string   :status, null: false, default: "inbox", comment: "inbox | request"
        t.datetime :last_read_at
        # "Delete conversation": hides everything up to this moment, for me only.
        t.datetime :cleared_at
        t.datetime :muted_at
        t.timestamps
      end
      add_index :conversation_members, %i[conversation_id user_id], unique: true
      add_index :conversation_members, %i[user_id status]
      add_foreign_key :conversation_members, :conversations
      add_foreign_key :conversation_members, :users
    end

    unless table_exists?(:messages)
      create_table :messages, id: :string do |t|
        t.string :conversation_id, null: false
        # Nulled when the sender's account is deleted; the other side keeps the history.
        t.string :sender_id
        t.text   :body, null: false
        t.datetime :created_at, null: false
      end
      add_index :messages, %i[conversation_id created_at]
      add_index :messages, %i[sender_id created_at]
      add_foreign_key :messages, :conversations
      add_foreign_key :messages, :users, column: :sender_id, on_delete: :nullify
    end
  end

  def down
    drop_table :messages, if_exists: true
    drop_table :conversation_members, if_exists: true
    drop_table :conversations, if_exists: true
    remove_column :users, :dm_digest_sent_at, if_exists: true
    remove_column :users, :dm_email, if_exists: true
    remove_column :users, :dm_policy, if_exists: true
  end
end
