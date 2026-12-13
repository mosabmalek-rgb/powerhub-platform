-- Uses actual draft RPC bodies against a synthetic extension of the repository invoice fixture.
BEGIN;
DO $test$
DECLARE t bigint; a bigint; n integer; row_data jsonb;
 attempt_a uuid:='00000000-0000-4000-8000-000000000001';
 attempt_b uuid:='00000000-0000-4000-8000-000000000002';
 occurrence text:='event:payment_received:test';
 op text;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'fixture only'; END IF;
 INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body) VALUES(10,'cba isolated payment','sms','payment_received','receipt') RETURNING id INTO t;
 INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type,schedule_type) VALUES(10,20,t,'cba isolated payment','payment_received','automatic','none') RETURNING id INTO a;
 INSERT INTO public.payments(id,tenant_id,site_id,subscriber_id,invoice_id,amount,status) VALUES(800001,10,20,101,502,10,'pending');
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(10,20,a,occurrence,0)) THEN RAISE EXCEPTION 'pending appeared'; END IF;
 UPDATE public.payments SET status='completed' WHERE id=800001;
 SELECT count(*) INTO n FROM public.powerhub_payment_completion_page_v2(10,20,a,occurrence,0);
 IF n<>1 THEN RAISE EXCEPTION 'completion not discovered'; END IF;
 -- A completed payout must never enter the payment-received audience.
 INSERT INTO public.payments(id,tenant_id,site_id,subscriber_id,invoice_id,amount,status,payment_purpose)
 VALUES(800099,10,20,101,NULL,25,'completed','security_deposit_refund');
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_events_v2 WHERE payment_id=800099)
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_targets_v2 WHERE payment_id=800099)
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(10,20,a,occurrence,0) WHERE id=800099)
 THEN RAISE EXCEPTION 'deposit refund misclassified as payment received'; END IF;
 RAISE NOTICE 'PR359_CBA_PAYMENT_RECEIVED_EXCLUDES_DEPOSIT_PAYOUT_PASS';
 IF NOT public.powerhub_claim_unified_automation_run_v2(10,20,a,occurrence,attempt_a) THEN RAISE EXCEPTION 'claim failed'; END IF;
 IF public.powerhub_claim_unified_automation_run_v2(10,20,a,occurrence,attempt_b) THEN RAISE EXCEPTION 'concurrent claim accepted'; END IF;
 UPDATE public.powerhub_message_automation_runs SET lease_until=clock_timestamp()-interval '1 second' WHERE automation_id=a;
 IF NOT public.powerhub_claim_unified_automation_run_v2(10,20,a,occurrence,attempt_b) THEN RAISE EXCEPTION 'reclaim failed'; END IF;
 BEGIN
  PERFORM public.powerhub_touch_unified_automation_run_v2(10,20,a,occurrence,attempt_a);
  RAISE EXCEPTION 'stale touch accepted';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'AUTOMATION_RUN_LEASE_LOST' THEN RAISE; END IF; END;
 op:=format('automation:%s:payment:800001',a);
 row_data:=jsonb_build_object('subscriber_id',101,'invoice_id',502,'payment_id',800001,'operation_key',op,'event_type','payment_received','template_id',t,'recipient',(SELECT phone FROM public.subscribers WHERE id=101),'scheduled_at',now(),'link_token_hash',repeat('a',64),'link_token_preview','ABCDEFGH','payload',jsonb_build_object('operationKey',op,'automationId',a,'occurrenceKey',occurrence,'renderedText','fixture receipt'));
 BEGIN
  PERFORM public.powerhub_queue_automation_page_v2(10,20,a,occurrence,attempt_a,1,jsonb_build_array(row_data));
  RAISE EXCEPTION 'stale queue accepted';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'AUTOMATION_RUN_LEASE_LOST' THEN RAISE; END IF; END;
 IF EXISTS(SELECT 1 FROM public.invoice_share_links WHERE token_hash=repeat('a',64)) THEN RAISE EXCEPTION 'stale attempt created link'; END IF;
 BEGIN
  PERFORM public.powerhub_finish_unified_automation_run_v2(10,20,a,occurrence,attempt_a,'completed',1,1,0,0,NULL);
  RAISE EXCEPTION 'stale finish accepted';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'AUTOMATION_RUN_LEASE_LOST' THEN RAISE; END IF; END;
 BEGIN
  PERFORM public.powerhub_queue_automation_page_v2(10,20,a,occurrence,attempt_b,1,jsonb_build_array(row_data||jsonb_build_object('link_token_hash',repeat('a',63))));
  RAISE EXCEPTION 'malformed link hash accepted';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'INVALID_SHARE_TOKEN' THEN RAISE; END IF; END;
 -- Inject a deterministic downstream failure with a fixture-only constraint.
 EXECUTE format('ALTER TABLE public.notification_messages ADD CONSTRAINT cba_fixture_reject_message CHECK(operation_key IS DISTINCT FROM %L) NOT VALID',op);
 BEGIN
  PERFORM public.powerhub_queue_automation_page_v2(10,20,a,occurrence,attempt_b,1,jsonb_build_array(row_data));
  RAISE EXCEPTION 'fault did not roll back';
 EXCEPTION WHEN check_violation THEN NULL; END;
 IF EXISTS(SELECT 1 FROM public.invoice_share_links WHERE token_hash=repeat('a',64)) OR EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_type='invoice_share_link') THEN RAISE EXCEPTION 'link or audit survived rollback'; END IF;
 ALTER TABLE public.notification_messages DROP CONSTRAINT cba_fixture_reject_message;
 PERFORM public.powerhub_queue_automation_page_v2(10,20,a,occurrence,attempt_b,1,jsonb_build_array(row_data));
 PERFORM public.powerhub_queue_automation_page_v2(10,20,a,occurrence,attempt_b,1,jsonb_build_array(row_data||jsonb_build_object('link_token_hash',repeat('b',64))));
 IF (SELECT count(*) FROM public.notification_messages WHERE tenant_id=10 AND operation_key=op)<>1 OR (SELECT count(*) FROM public.invoice_share_links WHERE token_hash IN (repeat('a',64),repeat('b',64)))<>1 OR (SELECT count(*) FROM public.audit_logs WHERE entity_type='invoice_share_link')<>1 THEN RAISE EXCEPTION 'replay produced duplicate effects'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(10,20,a,occurrence,attempt_b,'completed',1,1,0,0,NULL);
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(10,20,a,'next',0)) THEN RAISE EXCEPTION 'already queued payment rediscovered'; END IF;
 IF (SELECT count(*) FROM public.notification_messages WHERE tenant_id=10 AND operation_key=op AND payment_id=800001)<>1 THEN RAISE EXCEPTION 'durable payment identity mismatch'; END IF;
 RAISE NOTICE 'PR359_A2_ACTUAL_DRAFT_SYNTHETIC_FIXTURE_PASS';
END $test$;

-- Characterize the documented provisional eligibility policy on real draft
-- bodies: no provider invocation, no historical backfill, no release approval.
DO $payment_policy_test$
DECLARE t bigint; early_id bigint; disabled_id bigint; late_id bigint;
 occurrence text:='event:payment_received:policy-fixture';
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'fixture only'; END IF;
 INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body)
 VALUES(10,'cba payment policy fixture','sms','payment_received','receipt') RETURNING id INTO t;
 INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type,schedule_type)
 VALUES(10,20,t,'cba early eligible','payment_received','automatic','none') RETURNING id INTO early_id;
 INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type,schedule_type,enabled)
 VALUES(10,20,t,'cba initially disabled','payment_received','automatic','none',false) RETURNING id INTO disabled_id;
 INSERT INTO public.payments(id,tenant_id,site_id,subscriber_id,invoice_id,amount,status)
 VALUES(800002,10,20,101,502,12,'pending');
 UPDATE public.payments SET status='completed' WHERE id=800002;
 IF NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(10,20,early_id,occurrence,0) WHERE id=800002)
 THEN RAISE EXCEPTION 'first completion missing'; END IF;
 INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type,schedule_type)
 VALUES(10,20,t,'cba created after completion','payment_received','automatic','none') RETURNING id INTO late_id;
 UPDATE public.powerhub_message_automations SET enabled=true WHERE id=disabled_id;
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_targets_v2 WHERE payment_id=800002 AND automation_id IN(disabled_id,late_id))
 THEN RAISE EXCEPTION 'historical target unexpectedly added'; END IF;
 UPDATE public.powerhub_message_automations SET enabled=false WHERE id=early_id;
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(10,20,early_id,occurrence,0) WHERE id=800002)
 THEN RAISE EXCEPTION 'disabled automation discovered payment'; END IF;
 UPDATE public.powerhub_message_automations SET enabled=true WHERE id=early_id;
 IF NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(10,20,early_id,occurrence,0) WHERE id=800002)
 THEN RAISE EXCEPTION 'previously eligible automation lost backlog'; END IF;
 UPDATE public.payments SET status='refunded' WHERE id=800002;
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(10,20,early_id,occurrence,0) WHERE id=800002)
 THEN RAISE EXCEPTION 'refunded payment discovered'; END IF;
 UPDATE public.payments SET status='completed' WHERE id=800002;
 IF (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 WHERE payment_id=800002)<>1
    OR (SELECT count(*) FROM public.powerhub_payment_completion_targets_v2 WHERE payment_id=800002 AND automation_id=early_id)<>1
    OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_targets_v2 WHERE payment_id=800002 AND automation_id IN(disabled_id,late_id))
 THEN RAISE EXCEPTION 'recompletion changed first-event identity or target membership'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(10,20,early_id,occurrence,0) WHERE id=800002)
 THEN RAISE EXCEPTION 'recompleted payment missing for original eligible automation'; END IF;
 RAISE NOTICE 'PR359_CBA_A2_PAYMENT_POLICY_TRANSITIONS_FIXTURE_PASS';
END $payment_policy_test$;


-- Exercise multiple full pages using the actual capture, discovery and queue
-- definitions on the isolated fixture. No real payment writer or delivery.
DO $payment_volume$
DECLARE
 template_id bigint; volume_automation_id bigint; page_size integer; cursor_id bigint:=0;
 page_ids bigint[]; all_ids bigint[]:=ARRAY[]::bigint[]; page_rows jsonb;
 occurrence text:='event:payment_received:volume-fixture';
 attempt uuid:='00000000-0000-4000-8000-000000000009';
 expected_sizes integer[]:=ARRAY[500,500,1];
 page_number integer:=0;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'fixture only'; END IF;
 INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body)
 VALUES(10,'cba volume receipt','sms','payment_received','receipt') RETURNING id INTO template_id;
 INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type,schedule_type)
 VALUES(10,20,template_id,'cba volume automation','payment_received','automatic','none') RETURNING id INTO volume_automation_id;
 INSERT INTO public.payments(id,tenant_id,site_id,subscriber_id,invoice_id,amount,status)
 SELECT 900000+g,10,20,101,502,10,'completed' FROM generate_series(1,1001) g;
 IF NOT public.powerhub_claim_unified_automation_run_v2(10,20,volume_automation_id,occurrence,attempt) THEN
  RAISE EXCEPTION 'CB_A_VOLUME_CLAIM_FAILED'; END IF;
 LOOP
  SELECT coalesce(array_agg(p.id ORDER BY p.id),ARRAY[]::bigint[]),
    coalesce(jsonb_agg(jsonb_build_object(
     'subscriber_id',p.subscriber_id,'invoice_id',p.invoice_id,'payment_id',p.id,
     'operation_key',format('automation:%s:payment:%s',volume_automation_id,p.id),
     'event_type','payment_received','template_id',template_id,
     'recipient',(SELECT phone FROM public.subscribers WHERE id=101),'scheduled_at',now(),
     'payload',jsonb_build_object('operationKey',format('automation:%s:payment:%s',volume_automation_id,p.id),
      'automationId',volume_automation_id,'occurrenceKey',occurrence,'renderedText','volume fixture receipt')
    ) ORDER BY p.id),'[]'::jsonb)
  INTO page_ids,page_rows
  FROM public.powerhub_payment_completion_page_v2(10,20,volume_automation_id,occurrence,cursor_id) p;
  page_size:=cardinality(page_ids);
  EXIT WHEN page_size=0;
  page_number:=page_number+1;
  IF page_number>3 OR page_size IS DISTINCT FROM expected_sizes[page_number]
   OR page_ids[1]<>900001+cardinality(all_ids)
   OR page_ids[page_size]<>900000+cardinality(all_ids)+page_size
   OR page_ids && all_ids
  THEN RAISE EXCEPTION 'CB_A_VOLUME_PAGE_MISMATCH'; END IF;
  PERFORM public.powerhub_queue_automation_page_v2(10,20,volume_automation_id,occurrence,attempt,1,page_rows);
  PERFORM public.powerhub_queue_automation_page_v2(10,20,volume_automation_id,occurrence,attempt,1,page_rows);
  all_ids:=all_ids||page_ids;
  cursor_id:=page_ids[page_size];
  IF NOT public.powerhub_touch_unified_automation_run_v2(10,20,volume_automation_id,occurrence,attempt) THEN
   RAISE EXCEPTION 'CB_A_VOLUME_HEARTBEAT_FAILED'; END IF;
 END LOOP;
 IF page_number<>3 OR cardinality(all_ids)<>1001
 OR (SELECT count(*) FROM public.notification_messages m WHERE m.automation_id=volume_automation_id)<>1001
 OR (SELECT count(DISTINCT m.operation_key) FROM public.notification_messages m WHERE m.automation_id=volume_automation_id)<>1001
 OR (SELECT count(DISTINCT m.payment_id) FROM public.notification_messages m WHERE m.automation_id=volume_automation_id)<>1001
 OR (SELECT count(*) FROM public.powerhub_payment_completion_targets_v2 t WHERE t.automation_id=volume_automation_id)<>1001
 THEN RAISE EXCEPTION 'CB_A_VOLUME_QUEUE_CARDINALITY'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(10,20,volume_automation_id,occurrence,attempt,'completed',1001,1001,0,0,NULL);
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(10,20,volume_automation_id,'event:payment_received:volume-next',0))
 THEN RAISE EXCEPTION 'CB_A_VOLUME_REDISCOVERY'; END IF;
 RAISE NOTICE 'PR359_CBA_A2_VOLUME_PAGINATION_PASS rows=1001 pages=500,500,1 duplicate_replays=0; isolated synthetic fixture';
END $payment_volume$;

-- Distinguish subscriber ordering from invoice ordering, then reverse the
-- supplied page for an exact replay. This checks deterministic page order,
-- not the global lock graph of all application writers.
DO $page_order$
DECLARE v_order_template bigint; v_order_automation bigint; attempt uuid:=gen_random_uuid();
 occurrence text:='event:payment_received:page-order'; rows_desc jsonb; rows_asc jsonb;
 observed bigint[]; before_messages jsonb; after_messages jsonb;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'fixture only'; END IF;
 INSERT INTO public.subscribers(id,tenant_id,site_id,full_name,subscriber_no,phone)
 VALUES(102,10,20,'Second fixture subscriber','SUB-102','+970599000102');
 INSERT INTO public.invoices(id,tenant_id,site_id,subscriber_id,invoice_no,total_amount,balance_due)
 VALUES(499,10,20,102,'ORDER-499',10,10);
 INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body)
 VALUES(10,'cba ordering fixture','sms','payment_received','receipt') RETURNING id INTO v_order_template;
 INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type,schedule_type)
 VALUES(10,20,v_order_template,'cba ordering fixture','payment_received','automatic','none') RETURNING id INTO v_order_automation;
 INSERT INTO public.payments(id,tenant_id,site_id,subscriber_id,invoice_id,amount,status)
 VALUES(910001,10,20,101,502,10,'completed'),(910002,10,20,102,499,10,'completed');
 IF NOT public.powerhub_claim_unified_automation_run_v2(10,20,v_order_automation,occurrence,attempt)
 THEN RAISE EXCEPTION 'CB_A_PAGE_ORDER_CLAIM'; END IF;
 SELECT jsonb_agg(q.row_data ORDER BY q.subscriber_id DESC),jsonb_agg(q.row_data ORDER BY q.subscriber_id ASC)
 INTO rows_desc,rows_asc
 FROM (
 SELECT p.subscriber_id,jsonb_build_object('subscriber_id',p.subscriber_id,'invoice_id',p.invoice_id,
 'payment_id',p.id,'operation_key',format('automation:%s:payment:%s',v_order_automation,p.id),
 'event_type','payment_received','template_id',v_order_template,'recipient',s.phone,'scheduled_at',now(),
 'payload',jsonb_build_object('operationKey',format('automation:%s:payment:%s',v_order_automation,p.id),
 'automationId',v_order_automation,'occurrenceKey',occurrence,'renderedText','ordering fixture')) AS row_data
 FROM public.powerhub_payment_completion_page_v2(10,20,v_order_automation,occurrence,0) p
 JOIN public.subscribers s ON s.id=p.subscriber_id WHERE p.id IN(910001,910002)
 ) q;
 IF jsonb_array_length(rows_desc) IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'CB_A_PAGE_ORDER_INPUT'; END IF;
 PERFORM public.powerhub_queue_automation_page_v2(10,20,v_order_automation,occurrence,attempt,1,rows_desc);
 SELECT array_agg(m.subscriber_id ORDER BY m.id),jsonb_agg(to_jsonb(m) ORDER BY m.id)
 INTO observed,before_messages FROM public.notification_messages m WHERE m.automation_id=v_order_automation;
 IF observed IS DISTINCT FROM ARRAY[101,102]::bigint[] THEN RAISE EXCEPTION 'CB_A_PAGE_ORDER_MISMATCH'; END IF;
 IF (SELECT count(*) FROM public.notification_messages m
      JOIN public.powerhub_message_automations a ON a.id=m.automation_id AND a.tenant_id=m.tenant_id
      JOIN public.payments p ON p.id=m.payment_id AND p.tenant_id=m.tenant_id
      AND p.site_id=a.site_id AND p.subscriber_id=m.subscriber_id AND p.invoice_id=m.invoice_id
      WHERE m.automation_id=v_order_automation AND p.id IN(910001,910002))<>2
 THEN RAISE EXCEPTION 'CB_A_PAGE_ORDER_PAYMENT_IDENTITY_MISMATCH'; END IF;
 PERFORM public.powerhub_queue_automation_page_v2(10,20,v_order_automation,occurrence,attempt,1,rows_asc);
 SELECT jsonb_agg(to_jsonb(m) ORDER BY m.id) INTO after_messages
 FROM public.notification_messages m WHERE m.automation_id=v_order_automation;
 IF before_messages IS DISTINCT FROM after_messages THEN RAISE EXCEPTION 'CB_A_PAGE_ORDER_REPLAY_MUTATION'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(10,20,v_order_automation,occurrence,attempt,'completed',2,2,0,0,NULL);
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(10,20,v_order_automation,'event:payment_received:page-order-next',0) p
    WHERE p.id IN(910001,910002))
 THEN RAISE EXCEPTION 'CB_A_PAGE_ORDER_NEXT_OCCURRENCE_DUPLICATE'; END IF;
 RAISE NOTICE 'PR359_CBA_PAGE_SUBSCRIBER_ORDER_REPLAY_PASS';
END $page_order$;

DO $subscriber_creation$
DECLARE t bigint; a bigint; floor timestamptz:=clock_timestamp(); attempt uuid:=gen_random_uuid();
 occ text:='subscriber-creation-fixture'; op text; row_data jsonb; observed bigint[];
BEGIN
 INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body)
 VALUES(10,'cba subscriber creation','sms','subscriber_created','fixture') RETURNING id INTO t;
 INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type,created_at,audience)
 VALUES(10,20,t,'cba subscriber creation','subscriber_created','automatic',floor,
 '{"subscriberIds":[8101,8102,8103,8104],"serviceStatus":"active"}') RETURNING id INTO a;
 INSERT INTO public.subscribers(id,tenant_id,site_id,full_name,subscriber_no,phone,created_at,service_status)
 VALUES(8101,10,20,'late fixture','SC1','000',floor,'active'),
 (8102,10,20,'fresh fixture','SC2','000',floor,'active'),
 (8103,10,20,'before activation','SC3','000',floor-interval '1 second','active'),
 (8104,10,20,'suspended fixture','SC4','000',floor,'suspended'),
 (8105,10,20,'outside audience','SC5','000',floor,'active');
 SELECT array_agg(id ORDER BY id) INTO observed FROM public.powerhub_subscriber_creation_page_v2(10,20,a,occ,floor,8101);
 IF observed IS DISTINCT FROM ARRAY[8102]::bigint[] THEN RAISE EXCEPTION 'subscriber creation scope mismatch'; END IF;
 IF NOT public.powerhub_claim_unified_automation_run_v2(10,20,a,occ,attempt) THEN RAISE EXCEPTION 'subscriber claim failed'; END IF;
 op:=format('automation:%s:subscriber:8102',a);
 row_data:=jsonb_build_object('subscriber_id',8102,'operation_key',op,'event_type','subscriber_reference',
 'template_id',t,'recipient','000','scheduled_at',now(),'payload',jsonb_build_object(
 'operationKey',op,'automationId',a,'occurrenceKey',occ,'renderedText','fixture'));
 PERFORM public.powerhub_queue_automation_page_v2(10,20,a,occ,attempt,1,jsonb_build_array(row_data));
 IF NOT EXISTS(SELECT 1 FROM public.powerhub_subscriber_creation_page_v2(10,20,a,occ,floor,0) WHERE id=8102)
 THEN RAISE EXCEPTION 'same occurrence replay missing'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(10,20,a,occ,attempt,'completed',1,1,0,0,NULL);
 SELECT array_agg(id ORDER BY id) INTO observed FROM public.powerhub_subscriber_creation_page_v2(10,20,a,'next',floor,0);
 IF observed IS DISTINCT FROM ARRAY[8101]::bigint[] THEN RAISE EXCEPTION 'subscriber next occurrence discovery mismatch'; END IF;
 RAISE NOTICE 'PR359_CBA_SUBSCRIBER_CREATION_PAGE_PASS; activation floor, audience, replay and restart cursor';
END $subscriber_creation$;
ROLLBACK;
