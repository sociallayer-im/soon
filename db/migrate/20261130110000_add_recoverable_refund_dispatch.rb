class AddRecoverableRefundDispatch < ActiveRecord::Migration[8.1]
  def change
    add_column :refunds, :dispatch_recoverable, :boolean, default: false, null: false
    add_column :refunds, :dispatch_started_at, :datetime
    add_index :refunds, :created_at, where: "dispatch_recoverable AND status = 'pending'",
      name: "index_refunds_on_pending_dispatch"
  end
end
