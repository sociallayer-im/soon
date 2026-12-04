class CreateEventActivities < ActiveRecord::Migration[8.1]
  def up
    # The baseline/backfill INSERTs below are one-time: run them only when this
    # migration creates event_activities, never against a pre-existing table.
    fresh = !table_exists?(:event_activities)
    unless table_exists?(:event_activities)
      create_table :event_activities do |t|
        t.string :event_id, null: false
        t.string :group_id, null: false
        t.string :category, null: false
        t.string :action, null: false
        t.string :subject_id, null: false
        t.string :ticket_id
        t.string :order_id
        t.string :actor_id
        t.string :actor_name
        t.string :source, null: false
        t.string :operation_id, null: false
        t.jsonb :before_values, null: false
        t.jsonb :after_values, null: false
        t.datetime :created_at, null: false
        t.datetime :recorded_at, null: false, default: -> { "clock_timestamp()" }
        t.index [:event_id, :created_at, :id]
      end
    end
    %i[stripe_events wechat_pay_events].each do |table|
      add_column table, :delivery_count, :integer, default: 1, null: false, if_not_exists: true
      add_column table, :matched_order_id, :string, if_not_exists: true
    end
    add_column :tickets, :pricing_version, :uuid, default: -> { "gen_random_uuid()" }, null: false, if_not_exists: true
    add_column :ticket_items, :pricing_version, :uuid, if_not_exists: true
    add_column :ticket_items, :pricing_reason, :string, if_not_exists: true
    %i[stripe_settings wechat_pay_settings].each do |table|
      add_column table, :credential_version, :uuid, default: -> { "gen_random_uuid()" }, null: false, if_not_exists: true
    end
    add_column :ticket_items, :credential_version, :uuid, if_not_exists: true
    execute Rails.root.join("db/audit/event_history_v1.sql").read
    execute <<~SQL if fresh
      INSERT INTO event_activities(event_id,group_id,category,action,subject_id,source,operation_id,before_values,after_values,created_at)
      SELECT id,group_id,'event','history.started',id,'baseline','initial','{}',
        jsonb_build_object('status',status,'title',title),CURRENT_TIMESTAMP FROM events
    SQL
    execute <<~SQL if fresh
      INSERT INTO event_activities(event_id,group_id,category,action,subject_id,actor_id,
        source,operation_id,before_values,after_values,created_at)
      SELECT e.id,e.group_id,'event',a.action,e.id,a.initiator_id,'backfill',a.id,'{}','{}',a.created_at
      FROM activities a JOIN events e ON a.item_type='Event' AND e.id=a.item_id
      WHERE a.action IN ('event/cancellation_requested','event/cancellation_recorded')
    SQL
    execute <<~SQL if fresh
      INSERT INTO event_activities(event_id,group_id,category,action,subject_id,actor_id,
        source,operation_id,before_values,after_values,created_at)
      SELECT e.id,e.group_id,'registration',a.action,a.item_id,a.initiator_id,'backfill',a.id,
        jsonb_build_object('status',a.payload->>'previous_status'),
        jsonb_build_object('user_id',a.payload->>'user_id','status',a.payload->>'status'),a.created_at
      FROM activities a JOIN events e ON e.id=a.payload->>'event_id'
      WHERE a.item_type='Participant' AND a.action IN ('registration/withdrawal_recorded','registration/removal_recorded')
    SQL
    # Preserve observed order events and their original actors. Source IDs
    # distinguish imported evidence from configuration observed at rollout.
    execute <<~SQL if fresh
      INSERT INTO event_activities(event_id,group_id,category,action,subject_id,ticket_id,order_id,
        actor_id,source,operation_id,before_values,after_values,created_at)
      SELECT e.id,e.group_id,'payment',a.action,a.id,i.ticket_id,i.id,a.actor_user_id,
        'backfill',a.id,jsonb_strip_nulls(jsonb_build_object('status',a.from_status)),
        jsonb_strip_nulls(jsonb_build_object('status',a.to_status,'source',a.source)),a.created_at
      FROM ticketing_activities a JOIN ticket_items i ON a.subject_type='TicketItem' AND i.id=a.subject_id
      JOIN events e ON e.id=i.event_id
    SQL
    execute <<~SQL if fresh
      INSERT INTO event_activities(event_id,group_id,category,action,subject_id,ticket_id,
        source,operation_id,before_values,after_values,created_at)
      SELECT t.event_id,e.group_id,'pricing','pricing.baseline',t.id,t.id,'baseline','initial','{}',
        jsonb_build_object('pricing_version',t.pricing_version,'methods',coalesce((
          SELECT jsonb_agg(jsonb_build_object('id',p.id,'price',p.price,'currency',p.currency,
            'stripe_setting_id',p.stripe_setting_id,'wechat_pay_setting_id',p.wechat_pay_setting_id))
          FROM payment_methods p WHERE p.item_type='Ticket' AND p.item_id=t.id),'[]'::jsonb)),CURRENT_TIMESTAMP
      FROM tickets t JOIN events e ON e.id=t.event_id
    SQL
  end

  def down
    execute "DROP FUNCTION event_history_free_price() CASCADE"
    execute "DROP FUNCTION event_history_rotate_key() CASCADE"
    remove_column :ticket_items, :credential_version
    %i[stripe_settings wechat_pay_settings].each { |table| remove_column table, :credential_version }
    execute "DROP FUNCTION event_history_capture() CASCADE"
    execute "DROP FUNCTION event_history_immutable() CASCADE"
    remove_columns :ticket_items, :pricing_reason, :pricing_version
    %i[stripe_events wechat_pay_events].each { |table| remove_columns table, :matched_order_id, :delivery_count }
    remove_column :tickets, :pricing_version
    drop_table :event_activities
  end
end
