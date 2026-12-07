class AddRecoverableRefundDispatch < ActiveRecord::Migration[8.1]
  def change
    add_column :refunds, :dispatch_recoverable, :boolean, default: false, null: false, if_not_exists: true
    add_column :refunds, :dispatch_started_at, :datetime, if_not_exists: true
    add_index :refunds, :created_at, where: "dispatch_recoverable AND status = 'pending'",
      name: "index_refunds_on_pending_dispatch", if_not_exists: true
  end
end
