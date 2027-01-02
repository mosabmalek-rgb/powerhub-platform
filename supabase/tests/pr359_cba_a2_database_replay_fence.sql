-- Executed only inside the isolated pre-cutover test transaction.
DO $replay$
DECLARE event text; persisted_event text; t bigint; a bigint; recipient text; msg bigint;
 payment bigint; sub bigint; invoice bigint; shown boolean; payload jsonb; row_data jsonb; op text;
 floor timestamptz:=transaction_timestamp();
 prior constant text:='fixture-prior'; next constant text:='fixture-next';
 attempt uuid; before_msg jsonb;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 THEN RAISE EXCEPTION 'disposable pre-cutover proof only'; END IF;
 INSERT INTO public.subscribers(id,tenant_id,site_id,full_name,subscriber_no,phone,created_at,service_status)
 VALUES(8106,10,20,'fixture reader','CB-A-8106','000',floor,'active');
 FOREACH event IN ARRAY ARRAY['payment_received','subscriber_created'] LOOP
  SELECT CASE WHEN event='payment_received' THEN 'payment_received' ELSE 'subscriber_reference' END,
    CASE WHEN event='payment_received' THEN 101 ELSE 8106 END,
    CASE WHEN event='payment_received' THEN 502 ELSE NULL END,
    CASE WHEN event='payment_received' THEN 800003 ELSE NULL END
  INTO persisted_event,sub,invoice,payment;
  SELECT s.phone INTO STRICT recipient FROM public.subscribers s WHERE s.id=sub;
  INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body)
  VALUES(10,'replay fence '||event,'sms',event,'fixture') RETURNING id INTO t;
  INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type,schedule_type,created_at)
  VALUES(10,20,t,'replay fence '||event,event,'automatic','none',floor) RETURNING id INTO a;
  IF payment IS NOT NULL THEN
   INSERT INTO public.payments(id,tenant_id,site_id,subscriber_id,invoice_id,amount,status)
   VALUES(payment,10,20,sub,invoice,7,'completed');
  END IF;
  op:=CASE WHEN payment IS NOT NULL THEN format('automation:%s:payment:%s',a,payment)
    ELSE format('automation:%s:subscriber:%s',a,sub) END;
  payload:=jsonb_build_object('operationKey',op,'automationId',a,'occurrenceKey',prior,'renderedText','fixture');
  INSERT INTO public.notification_messages(tenant_id,automation_id,subscriber_id,invoice_id,payment_id,template_id,channel,
   event_type,recipient,status,operation_key,payload)
  VALUES(10,a,sub,invoice,payment,t,'sms',persisted_event,recipient,'pending',op,payload) RETURNING id INTO msg;
  SELECT CASE WHEN payment IS NOT NULL THEN EXISTS (
   SELECT 1 FROM public.powerhub_payment_completion_page_v2(10,20,a,next,0) p WHERE p.id=payment
  ) ELSE EXISTS (
   SELECT 1 FROM public.powerhub_subscriber_creation_page_v2(10,20,a,next,floor,0) s WHERE s.id=sub
  ) END INTO shown;
  IF NOT shown THEN RAISE EXCEPTION 'CB_A_UNFENCED_LEGACY_ROW_HIDES_SOURCE: %',event; END IF;
  attempt:=gen_random_uuid();
  IF NOT public.powerhub_claim_unified_automation_run_v2(10,20,a,next,attempt) THEN
   RAISE EXCEPTION 'CB_A_REPLAY_FENCE_CLAIM_FAILED';
  END IF;
  row_data:=jsonb_build_object('subscriber_id',sub,'invoice_id',invoice,'payment_id',payment,'operation_key',op,
   'event_type',persisted_event,'template_id',t,'recipient',recipient,'scheduled_at',now(),
   'payload',payload||jsonb_build_object('occurrenceKey',next));
  SELECT to_jsonb(m) INTO STRICT before_msg FROM public.notification_messages m WHERE m.id=msg;
  BEGIN
   PERFORM public.powerhub_queue_automation_page_v2(10,20,a,next,attempt,1,jsonb_build_array(row_data));
   RAISE EXCEPTION 'CB_A_UNFENCED_LEGACY_REPLAY_ACCEPTED';
  EXCEPTION WHEN raise_exception THEN
   IF SQLERRM<>'AUTOMATION_OPERATION_MISMATCH' THEN RAISE; END IF;
  END;
  IF (SELECT to_jsonb(m) FROM public.notification_messages m WHERE m.id=msg) IS DISTINCT FROM before_msg
  THEN RAISE EXCEPTION 'CB_A_LEGACY_REPLAY_CHANGED_ROW'; END IF;
  -- Replace the legacy test input with a real committed V2 queue path under
  -- a valid attempt, then confirm later occurrences do not duplicate it.
  DELETE FROM public.notification_messages WHERE id=msg;
  PERFORM public.powerhub_queue_automation_page_v2(10,20,a,next,attempt,1,jsonb_build_array(row_data));
  IF NOT EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.tenant_id=10
     AND m.operation_key=op AND m.producer_attempt_id=attempt)
  THEN RAISE EXCEPTION 'CB_A_REPLAY_FENCE_V2_ROW_MISSING'; END IF;
  SELECT CASE WHEN payment IS NOT NULL THEN EXISTS (
   SELECT 1 FROM public.powerhub_payment_completion_page_v2(10,20,a,'fixture-later',0) p WHERE p.id=payment
  ) ELSE EXISTS (
   SELECT 1 FROM public.powerhub_subscriber_creation_page_v2(10,20,a,'fixture-later',floor,0) s WHERE s.id=sub
  ) END INTO shown;
  IF shown THEN RAISE EXCEPTION 'CB_A_VALID_V2_MESSAGE_DID_NOT_SUPPRESS_DUPLICATE: %',event; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_DATABASE_AUTOMATION_REPLAY_FENCE_PASS; two page readers; queue rejects legacy; fenced replay deduplicates; no delivery';
END $replay$;
