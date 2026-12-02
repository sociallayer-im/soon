CREATE OR REPLACE FUNCTION event_history_rotate_key() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE field text;
BEGIN
  FOREACH field IN ARRAY TG_ARGV LOOP
    IF to_jsonb(OLD)->field IS DISTINCT FROM to_jsonb(NEW)->field THEN
      NEW.credential_version := gen_random_uuid();
      EXIT;
    END IF;
  END LOOP;
  RETURN NEW;
END $$;
CREATE OR REPLACE TRIGGER event_history_key_version BEFORE UPDATE ON stripe_settings FOR EACH ROW EXECUTE FUNCTION event_history_rotate_key('secret_key','webhook_secret');
CREATE OR REPLACE TRIGGER event_history_key_version BEFORE UPDATE ON wechat_pay_settings FOR EACH ROW EXECUTE FUNCTION event_history_rotate_key('apiv3_key','private_key','public_key','public_key_id','cert_serial');

CREATE OR REPLACE FUNCTION event_history_capture() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  prior jsonb := '{}'::jsonb;
  following jsonb := '{}'::jsonb;
  row_data jsonb;
  field text;
  previous_values jsonb := '{}';
  next_values jsonb := '{}';
  target_event text;
  target_ticket text;
  target_order text;
  target_group text;
  action_name text := TG_TABLE_NAME || '.' || lower(TG_OP);
  ctx jsonb := coalesce(nullif(current_setting('sola.event_actor', true), ''), '{}')::jsonb;
  event_ids text[];
  key_field text;
BEGIN
  IF TG_OP <> 'INSERT' THEN prior := to_jsonb(OLD); END IF;
  IF TG_OP <> 'DELETE' THEN following := to_jsonb(NEW); END IF;
  row_data := CASE WHEN TG_OP = 'DELETE' THEN prior ELSE following END;
  FOREACH field IN ARRAY string_to_array(TG_ARGV[1], ' ') LOOP
    IF prior->field IS DISTINCT FROM following->field THEN
      IF prior ? field THEN previous_values := previous_values || jsonb_build_object(field,prior->field); END IF;
      IF following ? field THEN next_values := next_values || jsonb_build_object(field,following->field); END IF;
    END IF;
  END LOOP;
  IF TG_NARGS > 2 THEN
    FOREACH field IN ARRAY string_to_array(TG_ARGV[2], ' ') LOOP
      IF prior->>field IS DISTINCT FROM following->>field THEN
        IF TG_OP = 'DELETE' THEN
          previous_values := previous_values || jsonb_build_object(field || '_present', true);
        ELSIF TG_OP = 'INSERT' THEN
          next_values := next_values || jsonb_build_object(field || '_present', true);
        ELSE
          next_values := next_values || jsonb_build_object(field || '_changed', true);
        END IF;
      END IF;
    END LOOP;
  END IF;
  CASE TG_TABLE_NAME
  WHEN 'events' THEN
    target_event := row_data->>'id';
  WHEN 'tickets' THEN target_event := row_data->>'event_id'; target_ticket := row_data->>'id';
    IF TG_OP='INSERT' THEN next_values := next_values || jsonb_build_object('pricing_version',row_data->>'pricing_version'); END IF;
  WHEN 'payment_methods' THEN
    IF row_data->>'item_type' <> 'Ticket' THEN RETURN NULL; END IF;
    target_ticket := row_data->>'item_id';
    IF previous_values = '{}' AND next_values = '{}' THEN RETURN NULL; END IF;
    UPDATE tickets SET pricing_version = gen_random_uuid() WHERE id = target_ticket RETURNING event_id, pricing_version INTO target_event, field;
    IF target_event IS NULL THEN RETURN NULL; END IF;
    next_values := next_values || jsonb_build_object('pricing_version',field);
  WHEN 'form_fields' THEN
    SELECT array_agg(id) INTO event_ids FROM events WHERE form_id = row_data->>'form_id';
  WHEN 'stripe_settings','wechat_pay_settings' THEN
    key_field := CASE TG_TABLE_NAME WHEN 'stripe_settings' THEN 'stripe_setting_id' ELSE 'wechat_pay_setting_id' END;
    IF TG_OP = 'UPDATE' THEN
      FOREACH field IN ARRAY ARRAY['secret_key','webhook_secret','apiv3_key','private_key','public_key','public_key_id','cert_serial'] LOOP
        IF prior->field IS DISTINCT FROM following->field THEN
          next_values := next_values || jsonb_build_object(field || '_changed',true);
        END IF;
      END LOOP;
    END IF;
    SELECT array_agg(DISTINCT t.event_id) INTO event_ids FROM tickets t JOIN payment_methods p ON p.item_type='Ticket' AND p.item_id=t.id
      WHERE (key_field='stripe_setting_id' AND p.stripe_setting_id=row_data->>'id') OR (key_field='wechat_pay_setting_id' AND p.wechat_pay_setting_id=row_data->>'id');
  WHEN 'stripe_events','wechat_pay_events' THEN
    IF TG_OP <> 'UPDATE' OR prior->>'delivery_count' = following->>'delivery_count' THEN RETURN NULL; END IF;
    target_order := row_data->>'matched_order_id';
    SELECT event_id,ticket_id INTO target_event,target_ticket FROM ticket_items WHERE id=target_order;
    action_name := 'callback_redelivered';
  WHEN 'refunds','ticketing_activities' THEN
    IF TG_TABLE_NAME='ticketing_activities' AND row_data->>'subject_type' <> 'TicketItem' THEN RETURN NULL; END IF;
    target_order := coalesce(row_data->>'ticket_item_id',row_data->>'subject_id');
    SELECT event_id,ticket_id INTO target_event,target_ticket FROM ticket_items WHERE id=target_order;
    IF TG_TABLE_NAME='ticketing_activities' THEN
      action_name := row_data->>'action';
      IF action_name IN ('checkout_session_created','prepay_created','payment_retried') THEN
        next_values := next_values || jsonb_strip_nulls(jsonb_build_object(
          'credential_version',row_data->'metadata'->>'credential_version'));
      END IF;
      IF action_name='callback_processed' THEN
        next_values := next_values || jsonb_build_object('provider_event_id',row_data->'metadata'->>'provider_event_id',
          'delivery_count',row_data->'metadata'->'delivery_count',
          'channel_result',row_data->'metadata'->>'channel_result','outcome',row_data->'metadata'->>'outcome');
      END IF;
      ctx := ctx || jsonb_strip_nulls(jsonb_build_object('actor_id',row_data->>'actor_user_id'));
    END IF;
  ELSE
    target_event := row_data->>'event_id';
    target_ticket := row_data->>'ticket_id';
    IF TG_TABLE_NAME='ticket_items' THEN target_order := row_data->>'id'; END IF;
  END CASE;
  IF previous_values = '{}' AND next_values = '{}' THEN RETURN NULL; END IF;
  IF row_data->>'user_id' IS NOT NULL AND TG_TABLE_NAME IN ('participants','ticket_items','ticket_waitlist_entries') THEN
    next_values := next_values || jsonb_build_object('user_id',row_data->>'user_id');
  END IF;
  FOREACH target_event IN ARRAY coalesce(event_ids,ARRAY[target_event]) LOOP
    IF target_event IS NULL THEN CONTINUE; END IF;
    IF TG_TABLE_NAME='events' THEN target_group := row_data->>'group_id';
    ELSE SELECT group_id INTO target_group FROM events WHERE id=target_event; END IF;
    IF target_group IS NULL THEN CONTINUE; END IF;
    INSERT INTO event_activities(event_id,group_id,category,action,subject_id,ticket_id,order_id,actor_id,actor_name,source,operation_id,before_values,after_values,created_at)
    VALUES(target_event,target_group,TG_ARGV[0],action_name,row_data->>'id',target_ticket,target_order,ctx->>'actor_id',
      (SELECT name FROM users WHERE id=ctx->>'actor_id'),coalesce(ctx->>'source',row_data->>'source',session_user),
      coalesce(ctx->>'operation_id',txid_current()::text),previous_values,next_values,clock_timestamp());
  END LOOP;
  RETURN NULL;
END $$;
-- Only the final pricing version can become free. The deferred trigger sees
-- replacements and ticket deletion before any free transition is recorded.
CREATE OR REPLACE FUNCTION event_history_free_price() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF OLD.item_type <> 'Ticket' THEN RETURN NULL; END IF;

  INSERT INTO event_activities(event_id,group_id,category,action,subject_id,ticket_id,actor_id,actor_name,source,operation_id,before_values,after_values,created_at)
  SELECT a.event_id,a.group_id,'pricing','pricing.became_free',a.subject_id,a.ticket_id,a.actor_id,a.actor_name,
    a.source,a.operation_id,'{}',jsonb_build_object('pricing_mode','free','pricing_version',t.pricing_version),clock_timestamp()
  FROM tickets t
  JOIN event_activities a ON a.event_id=t.event_id AND a.ticket_id=t.id
    AND a.action='payment_methods.delete' AND a.subject_id=OLD.id
    AND a.after_values->>'pricing_version'=t.pricing_version::text
  WHERE t.id=OLD.item_id AND NOT EXISTS (
    SELECT FROM payment_methods WHERE item_type='Ticket' AND item_id=t.id
  );
  RETURN NULL;
END $$;
DROP TRIGGER IF EXISTS event_history_free_price ON payment_methods;
CREATE CONSTRAINT TRIGGER event_history_free_price AFTER DELETE ON payment_methods
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION event_history_free_price();

CREATE OR REPLACE FUNCTION event_history_immutable() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN RAISE EXCEPTION 'Event history is append-only'; END $$;
CREATE OR REPLACE TRIGGER event_history AFTER INSERT OR UPDATE OR DELETE ON events FOR EACH ROW EXECUTE FUNCTION event_history_capture('event','title content external_url image_url city requirement_tags status group_id owner_id start_time end_time timezone max_participant require_approval venue_id place_id track_id visibility recurring_id form_id pinned category tags kind','notes image_note meeting_url');
CREATE OR REPLACE TRIGGER event_history AFTER INSERT OR UPDATE OR DELETE ON participants FOR EACH ROW EXECUTE FUNCTION event_history_capture('registration','user_id status registered_at cancelled_at waitlisted_at checked_in_at payment_status');
CREATE OR REPLACE TRIGGER event_history AFTER INSERT OR UPDATE OR DELETE ON tickets FOR EACH ROW EXECUTE FUNCTION event_history_capture('ticket','title content status quantity ticket_type need_approval start_time end_time start_date end_date days_allowed private_track_ids group_id tracks_allowed check_group_ids check_badge_class_id membership_duration_days');
CREATE OR REPLACE TRIGGER event_history AFTER INSERT OR UPDATE OR DELETE ON payment_methods FOR EACH ROW EXECUTE FUNCTION event_history_capture('pricing','price currency chain chains kind token_name protocol stripe_setting_id wechat_pay_setting_id','receiver_address token_address');
CREATE OR REPLACE TRIGGER event_history AFTER INSERT OR UPDATE OR DELETE ON stripe_settings FOR EACH ROW EXECUTE FUNCTION event_history_capture('pricing','name mode status credential_version');
CREATE OR REPLACE TRIGGER event_history AFTER INSERT OR UPDATE OR DELETE ON wechat_pay_settings FOR EACH ROW EXECUTE FUNCTION event_history_capture('pricing','name status credential_version');
CREATE OR REPLACE TRIGGER event_history AFTER INSERT OR UPDATE OR DELETE ON ticket_items FOR EACH ROW EXECUTE FUNCTION event_history_capture('order','user_id ticket_id status original_price amount currency payment_method_id payment_provider pricing_reason pricing_version credential_version stripe_setting_id wechat_pay_setting_id coupon_id');
CREATE OR REPLACE TRIGGER event_history AFTER INSERT OR UPDATE OR DELETE ON refunds FOR EACH ROW EXECUTE FUNCTION event_history_capture('payment','status amount requested_by_user_id');
CREATE OR REPLACE TRIGGER event_history AFTER INSERT OR UPDATE OR DELETE ON ticketing_activities FOR EACH ROW EXECUTE FUNCTION event_history_capture('payment','action from_status to_status source');
CREATE OR REPLACE TRIGGER event_history_guard BEFORE UPDATE OR DELETE OR TRUNCATE ON event_activities FOR EACH STATEMENT EXECUTE FUNCTION event_history_immutable();
CREATE OR REPLACE TRIGGER event_history AFTER UPDATE OF delivery_count ON stripe_events FOR EACH ROW EXECUTE FUNCTION event_history_capture('payment','delivery_count');
CREATE OR REPLACE TRIGGER event_history AFTER UPDATE OF delivery_count ON wechat_pay_events FOR EACH ROW EXECUTE FUNCTION event_history_capture('payment','delivery_count');
CREATE OR REPLACE TRIGGER event_history AFTER INSERT OR UPDATE OR DELETE ON event_roles FOR EACH ROW EXECUTE FUNCTION event_history_capture('event','role item_id item_type display_name','email image_url');
CREATE OR REPLACE TRIGGER event_history AFTER INSERT OR UPDATE OR DELETE ON coupons FOR EACH ROW EXECUTE FUNCTION event_history_capture('pricing','label discount discount_type expires_at max_allowed_usages per_user_limit min_order_amount applicable_ticket_ids removed selector_type','code receiver_address');
CREATE OR REPLACE TRIGGER event_history AFTER INSERT OR UPDATE OR DELETE ON form_fields FOR EACH ROW EXECUTE FUNCTION event_history_capture('event','form_id field_type required position for_admin','label options');
