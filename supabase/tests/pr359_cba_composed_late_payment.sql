-- Event-discovery characterization on the composed schema. Pending source is
-- a synthetic local row; this does NOT assert financial approval/GL acceptance.
BEGIN;
DO $seed$
DECLARE tenant bigint; site bigint; subscriber bigint; actor bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable late payment fixture only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-a2-late-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-late@example.invalid';
 SELECT s.id INTO STRICT subscriber FROM public.subscribers s WHERE s.tenant_id=tenant AND s.site_id=site AND s.phone='0000000122';
 -- A synthetic unallocated receipt must still satisfy the amount-allocation
 -- check for every status. This row is not evidence of actual cash/GL posting.
 INSERT INTO public.payments(tenant_id,site_id,subscriber_id,payment_no,amount,payment_method,status,collected_by_user_id,paid_at,created_at,
   payment_purpose,invoice_applied_amount,subscriber_credit_amount)
 VALUES(tenant,site,subscriber,'CBA-LATE-PENDING',25,'cash','pending',actor,now()-interval '1 day',now()-interval '1 day',
   'subscriber_credit',0,25);
END $seed$;
COMMIT;
BEGIN;
SET LOCAL ROLE service_role;
DO $newer$
DECLARE tenant bigint; site bigint; actor bigint; account bigint; subscriber bigint; automation bigint; old_id bigint; p record;
BEGIN
 SELECT t.id,s.id,a.id INTO STRICT tenant,site,automation FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id WHERE t.slug='cba-a2-late-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-late@example.invalid';
 SELECT a.id INTO STRICT account FROM public.company_accounts a WHERE a.tenant_id=tenant AND a.name='CB-A receipt cash';
 SELECT s.id INTO STRICT subscriber FROM public.subscribers s WHERE s.tenant_id=tenant AND s.site_id=site AND s.phone='0000000123';
 SELECT id INTO STRICT old_id FROM public.payments WHERE tenant_id=tenant AND payment_no='CBA-LATE-PENDING';
 SELECT * INTO STRICT p FROM public.powerhub_create_payment(tenant,site,actor,subscriber,NULL,'CBA-LATE-NEWER',25,'cash',account,NULL,NULL,NULL,NULL,NULL,NULL,gen_random_uuid());
 IF p.payment_id<=old_id OR p.replayed IS DISTINCT FROM false
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_events_v2 e WHERE e.payment_id=old_id)
 OR (SELECT count(*) FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-late-first',0))<>1
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-late-first',0) q WHERE q.id=p.payment_id)
 THEN RAISE EXCEPTION 'CB_A_LATE_CURSOR_SETUP_MISMATCH'; END IF;
END $newer$;
COMMIT;
-- Complete the first occurrence using only the REAL newer payment, without
-- provider calls. The synthetic old payment is never enqueued or delivered.
BEGIN;
SET LOCAL ROLE service_role;
DO $queue_newer$
DECLARE tenant bigint; site bigint; automation bigint; template bigint; actor bigint;
 payment bigint; subscriber bigint; phone text; op text; page jsonb; attempt uuid:=gen_random_uuid();
 occurrence text:='cba-late-first';
BEGIN
 SELECT t.id,s.id,a.id,a.template_id INTO STRICT tenant,site,automation,template
 FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id WHERE t.slug='cba-a2-late-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-late-queue@example.invalid' AND role='admin' AND platform_role='platform_admin' AND account_status='active';
 SELECT p.id,p.subscriber_id,s.phone INTO STRICT payment,subscriber,phone
 FROM public.payments p JOIN public.subscribers s ON s.id=p.subscriber_id AND s.tenant_id=p.tenant_id AND s.site_id=p.site_id
 WHERE p.tenant_id=tenant AND p.site_id=site AND p.payment_no='CBA-LATE-NEWER' AND p.status='completed';
 IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,occurrence,attempt) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_LATE_FIRST_CLAIM'; END IF;
 op:=format('automation:%s:payment:%s',automation,payment);
 page:=jsonb_build_array(jsonb_build_object('subscriber_id',subscriber,'payment_id',payment,
 'operation_key',op,'event_type','payment_received','template_id',template,'recipient',phone,
 'scheduled_at',now(),'payload',jsonb_build_object('operationKey',op,'automationId',automation,
 'occurrenceKey',occurrence,'renderedText','Disposable newer receipt')));
 PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,occurrence,attempt,actor,page);
 IF (SELECT count(*) FROM public.notification_messages m WHERE m.tenant_id=tenant AND m.operation_key=op)<>1
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,occurrence,0) q WHERE q.id=payment)
 THEN RAISE EXCEPTION 'CB_A_LATE_FIRST_QUEUE'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,occurrence,attempt,'completed',1,1,0,0,NULL);
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-late-second',0))
 THEN RAISE EXCEPTION 'CB_A_LATE_PREMATURE_NEXT_PAGE'; END IF;
END $queue_newer$;
COMMIT;
-- Characterize the actual installed trigger, with no privilege or trigger changes.
-- A rolled-back transition must not leave an event.
BEGIN;
SET LOCAL ROLE service_role;
UPDATE public.payments SET status='completed' WHERE payment_no='CBA-LATE-PENDING' AND tenant_id=(SELECT id FROM public.tenants WHERE slug='cba-a2-late-fixture');
ROLLBACK;
BEGIN;
SET LOCAL ROLE service_role;
DO $before$
DECLARE tenant bigint; old_id bigint;
BEGIN
 SELECT id INTO STRICT tenant FROM public.tenants WHERE slug='cba-a2-late-fixture';
 SELECT p.id INTO STRICT old_id FROM public.payments p WHERE p.tenant_id=tenant AND p.payment_no='CBA-LATE-PENDING' AND p.status='pending';
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_events_v2 e WHERE e.payment_id=old_id)
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_targets_v2 t WHERE t.payment_id=old_id)
 THEN RAISE EXCEPTION 'CB_A_LATE_ROLLBACK_LEAK'; END IF;
 UPDATE public.payments SET status='completed' WHERE id=old_id AND tenant_id=tenant;
 IF NOT FOUND THEN RAISE EXCEPTION 'CB_A_LATE_TRANSITION_MISSING'; END IF;
END $before$;
COMMIT;
BEGIN;
SET LOCAL ROLE service_role;
DO $rediscover$
DECLARE tenant bigint; site bigint; automation bigint; old_id bigint; new_id bigint; observed timestamptz;
BEGIN
 SELECT t.id,s.id,a.id INTO STRICT tenant,site,automation FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id WHERE t.slug='cba-a2-late-fixture';
 SELECT p.id INTO STRICT old_id FROM public.payments p WHERE p.tenant_id=tenant AND p.payment_no='CBA-LATE-PENDING' AND p.status='completed';
 SELECT p.id INTO STRICT new_id FROM public.payments p WHERE p.tenant_id=tenant AND p.payment_no='CBA-LATE-NEWER';
 IF old_id>=new_id
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-late-first',new_id) q WHERE q.id=old_id)
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-late-second',0) q WHERE q.id=old_id)
 OR (SELECT count(*) FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-late-second',0))<>1
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-late-second',0) q WHERE q.id=new_id)
 OR (SELECT count(*) FROM public.notification_messages m WHERE m.tenant_id=tenant AND m.operation_key=format('automation:%s:payment:%s',automation,new_id))<>1
 OR EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.tenant_id=tenant AND m.operation_key=format('automation:%s:payment:%s',automation,old_id))
 OR (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 e WHERE e.payment_id=old_id AND e.tenant_id=tenant AND e.site_id=site)<>1
 OR (SELECT count(*) FROM public.powerhub_payment_completion_targets_v2 x WHERE x.payment_id=old_id AND x.tenant_id=tenant AND x.site_id=site AND x.automation_id=automation)<>1
 THEN RAISE EXCEPTION 'CB_A_LATE_REDISCOVERY_MISMATCH'; END IF;
 SELECT e.observed_at INTO STRICT observed FROM public.powerhub_payment_completion_events_v2 e WHERE e.payment_id=old_id;
 UPDATE public.payments SET status='completed' WHERE id=old_id AND tenant_id=tenant;
 IF (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 e WHERE e.payment_id=old_id)<>1
 OR (SELECT count(*) FROM public.powerhub_payment_completion_targets_v2 x WHERE x.payment_id=old_id)<>1
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_events_v2 e WHERE e.payment_id=old_id AND e.observed_at=observed)
 THEN RAISE EXCEPTION 'CB_A_LATE_REPLAY_DUPLICATE'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A2_LATE_STATUS_REDISCOVERY_PASS; synthetic pending source, real newer payment RPC, committed transition, next occurrence reset; financial approval not accepted';
 RAISE NOTICE 'PR359_CBA_COMPOSED_A2_LATE_ONLY_NEXT_OCCURRENCE_PASS; real newer payment already queued, old source discovered without duplicate newer message';
END $rediscover$;
ROLLBACK;

-- Real delayed documentation backlog, independent of the synthetic status
-- transition above. All rows below are disposable and rolled back together.
-- The requests predate a newer collection; payment identities are assigned
-- at approval, so this is NOT an older-payment-ID transition test.
BEGIN;
DO $backlog_fixture$
DECLARE tenant bigint; site bigint; actor bigint; account bigint; sub record; n integer; template bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable documentation backlog only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-a2-late-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-late@example.invalid';
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active,allow_payment_documentation)
 VALUES(tenant,'CB-A backlog cash','cash',0,'#64748b',true,true) RETURNING id INTO account;
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(tenant,account,site);
 -- Separate occurrence targets: the earlier synthetic source remains
 -- unqueued by design and must not enter the real-documentation batch.
 INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body)
 VALUES(tenant,'CB-A backlog payment template','sms','payment_received','Disposable backlog receipt') RETURNING id INTO template;
 INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type)
 VALUES(tenant,site,template,'CB-A backlog payment automation','payment_received','automatic');
 FOR n IN 1..3 LOOP
  SELECT * INTO STRICT sub FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A backlog subscriber '||n,'000000013'||n,NULL,NULL,'residential',gen_random_uuid(),9999);
  IF sub.subscriber_id IS NULL OR sub.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_LATE_REDISCOVERY_MISMATCH: backlog seed'; END IF;
  INSERT INTO public.invoices(tenant_id,site_id,subscriber_id,invoice_no,billing_period,due_date,previous_reading,current_reading,consumption_kwh,price_per_kwh,total_amount,paid_amount,balance_due,status,created_by_user_id)
  VALUES(tenant,site,sub.subscriber_id,'CBA-BACKLOG-'||n,to_char(now(),'YYYY-MM'),now()+interval '10 days',10,20,10,5,50,0,50,'issued',actor);
 END LOOP;
END $backlog_fixture$;
SET LOCAL ROLE service_role;
DO $backlog$
DECLARE tenant bigint; site bigint; automation bigint; template bigint; actor bigint; queue_actor bigint; account bigint;
 item record; req record; paid record; retry record; newer record; payment_row record;
 ids bigint[]:=ARRAY[]::bigint[]; payment_ids bigint[]:=ARRAY[]::bigint[];
 invoice_ids bigint[]:=ARRAY[]::bigint[]; request_id bigint; subscriber bigint;
 event_before bigint; message_before bigint; op text; page jsonb:='[]'::jsonb;
 first_occ text:='cba-backlog-newer'; next_occ text:='cba-backlog-approved';
 attempt uuid:=gen_random_uuid(); next_attempt uuid:=gen_random_uuid();
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role' THEN RAISE EXCEPTION 'disposable backlog only'; END IF;
 SELECT t.id,s.id,a.id,a.template_id INTO STRICT tenant,site,automation,template
 FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id
 WHERE t.slug='cba-a2-late-fixture' AND a.name='CB-A backlog payment automation';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-late@example.invalid';
 SELECT id INTO STRICT queue_actor FROM public.users WHERE email='cba-a2-late-queue@example.invalid' AND role='admin' AND platform_role='platform_admin' AND account_status='active';
 SELECT a.id INTO STRICT account FROM public.company_accounts a WHERE a.tenant_id=tenant AND a.name='CB-A backlog cash';
 SELECT count(*) INTO event_before FROM public.powerhub_payment_completion_events_v2 e WHERE e.tenant_id=tenant AND e.site_id=site;
 SELECT count(*) INTO message_before FROM public.notification_messages m WHERE m.tenant_id=tenant;
 FOR item IN SELECT i.id,i.subscriber_id FROM public.invoices i WHERE i.tenant_id=tenant AND i.site_id=site AND i.invoice_no LIKE 'CBA-BACKLOG-%' ORDER BY i.id LOOP
  SELECT * INTO STRICT req FROM public.powerhub_submit_payment_documentation(tenant,site,actor,item.subscriber_id,item.id,account,25,'cash',NULL,NULL,NULL,NULL,gen_random_uuid());
  IF req.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_LATE_REDISCOVERY_MISMATCH: backlog request'; END IF;
  ids:=array_append(ids,req.request_id); invoice_ids:=array_append(invoice_ids,item.id);
 END LOOP;
 IF cardinality(ids)<>3
 OR (SELECT count(*) FROM public.payment_documentation_requests r WHERE r.tenant_id=tenant AND r.site_id=site AND r.id=ANY(ids) AND r.payment_id IS NULL AND r.status='pending')<>3
 OR EXISTS(SELECT 1 FROM public.payments p WHERE p.tenant_id=tenant AND p.invoice_id=ANY(invoice_ids))
 OR EXISTS(SELECT 1 FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.account_id=account)
 OR (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 e WHERE e.tenant_id=tenant AND e.site_id=site)<>event_before
 THEN RAISE EXCEPTION 'CB_A_LATE_REDISCOVERY_MISMATCH: backlog premature financial effect'; END IF;
 SELECT s.id INTO STRICT subscriber FROM public.subscribers s WHERE s.tenant_id=tenant AND s.site_id=site AND s.phone='0000000123';
 SELECT * INTO STRICT newer FROM public.powerhub_create_payment(tenant,site,actor,subscriber,NULL,'CBA-BACKLOG-NEWER',25,'cash',account,NULL,NULL,NULL,NULL,NULL,NULL,gen_random_uuid());
 IF newer.replayed IS DISTINCT FROM false OR (SELECT count(*) FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,first_occ,0))<>1
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,first_occ,0) q WHERE q.id=newer.payment_id)
 THEN RAISE EXCEPTION 'CB_A_LATE_REDISCOVERY_MISMATCH: backlog newer page'; END IF;
 IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,first_occ,attempt) IS DISTINCT FROM true THEN RAISE EXCEPTION 'CB_A_LATE_REDISCOVERY_MISMATCH: backlog first claim'; END IF;
 op:=format('automation:%s:payment:%s',automation,newer.payment_id);
 SELECT jsonb_build_array(jsonb_build_object('subscriber_id',s.id,'payment_id',newer.payment_id,'operation_key',op,'event_type','payment_received','template_id',template,'recipient',s.phone,'scheduled_at',now(),'payload',jsonb_build_object('operationKey',op,'automationId',automation,'occurrenceKey',first_occ,'renderedText','Disposable newer backlog receipt'))) INTO STRICT page FROM public.subscribers s WHERE s.id=subscriber AND s.tenant_id=tenant;
 PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,first_occ,attempt,queue_actor,page);
 PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,first_occ,attempt,'completed',1,1,0,0,NULL);
 -- Approve the three original requests in reverse submission order.
 FOREACH request_id IN ARRAY ARRAY[ids[3],ids[2],ids[1]] LOOP
  SELECT * INTO STRICT paid FROM public.powerhub_approve_payment_documentation(tenant,site,actor,request_id);
  SELECT * INTO STRICT retry FROM public.powerhub_approve_payment_documentation(tenant,site,actor,request_id);
  IF paid.replayed IS DISTINCT FROM false OR ROW(retry.payment_id,retry.replayed) IS DISTINCT FROM ROW(paid.payment_id,true)
  OR NOT EXISTS(SELECT 1 FROM public.payment_documentation_requests r WHERE r.tenant_id=tenant AND r.site_id=site AND r.id=request_id AND r.payment_id=paid.payment_id AND r.status='approved')
  THEN RAISE EXCEPTION 'CB_A_LATE_REDISCOVERY_MISMATCH: backlog approval'; END IF;
  payment_ids:=array_append(payment_ids,paid.payment_id);
 END LOOP;
 IF (SELECT array_agg(q.id ORDER BY q.id) FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,next_occ,0) q)
 IS DISTINCT FROM (SELECT array_agg(x ORDER BY x) FROM unnest(payment_ids) x)
 OR (SELECT count(*) FROM public.invoices i WHERE i.tenant_id=tenant AND i.id=ANY(invoice_ids) AND i.paid_amount=25 AND i.balance_due=25)<>3
 OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant AND p.site_id=site AND p.id=ANY(payment_ids) AND p.invoice_id=ANY(invoice_ids) AND p.amount=25 AND p.invoice_applied_amount=25 AND p.subscriber_credit_amount=0 AND p.status='completed')<>3
 OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.account_id=account AND t.transaction_type='collection' AND t.amount=25)<>4
 OR (SELECT sum(t.amount) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.account_id=account) IS DISTINCT FROM 100::numeric
 OR (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 e WHERE e.tenant_id=tenant AND e.site_id=site)<>event_before+4
 OR (SELECT count(*) FROM public.powerhub_payment_completion_targets_v2 x WHERE x.tenant_id=tenant AND x.site_id=site AND x.automation_id=automation AND x.payment_id=ANY(payment_ids))<>3
 THEN RAISE EXCEPTION 'CB_A_LATE_REDISCOVERY_MISMATCH: backlog reconciliation'; END IF;
 IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,next_occ,next_attempt) IS DISTINCT FROM true THEN RAISE EXCEPTION 'CB_A_LATE_REDISCOVERY_MISMATCH: backlog second claim'; END IF;
 page:='[]'::jsonb;
 FOR payment_row IN SELECT q.*,s.phone FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,next_occ,0) q JOIN public.subscribers s ON s.id=q.subscriber_id AND s.tenant_id=tenant AND s.site_id=site ORDER BY q.id LOOP
  op:=format('automation:%s:payment:%s',automation,payment_row.id);
  page:=page||jsonb_build_array(jsonb_build_object('subscriber_id',payment_row.subscriber_id,'invoice_id',payment_row.invoice_id,'payment_id',payment_row.id,'operation_key',op,'event_type','payment_received','template_id',template,'recipient',payment_row.phone,'scheduled_at',now(),'payload',jsonb_build_object('operationKey',op,'automationId',automation,'occurrenceKey',next_occ,'renderedText','Disposable delayed documentation receipt')));
 END LOOP;
 IF jsonb_array_length(page)<>3 THEN RAISE EXCEPTION 'CB_A_LATE_REDISCOVERY_MISMATCH: backlog page size'; END IF;
 PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,next_occ,next_attempt,queue_actor,page);
 PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,next_occ,next_attempt,queue_actor,page);
 PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,next_occ,next_attempt,'completed',3,3,0,0,NULL);
 IF (SELECT count(*) FROM public.notification_messages m WHERE m.tenant_id=tenant)<>message_before+4
 OR (SELECT count(*) FROM public.notification_messages m JOIN public.payments p ON m.operation_key=format('automation:%s:payment:%s',automation,p.id) AND m.tenant_id=p.tenant_id AND m.invoice_id=p.invoice_id AND m.subscriber_id=p.subscriber_id WHERE p.tenant_id=tenant AND p.id=ANY(payment_ids) AND m.status='pending' AND m.automation_id=automation)<>3
 OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=tenant AND a.site_id=site AND a.entity_type='payment_documentation_request' AND a.action='approve' AND a.entity_id=ANY(ARRAY(SELECT x::text FROM unnest(ids) x)))<>3
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-backlog-followup',0))
 THEN RAISE EXCEPTION 'CB_A_LATE_REDISCOVERY_MISMATCH: backlog duplicate or missing receipt'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A2_DELAYED_DOCUMENTATION_BATCH_PASS count=3; real approvals and pending receipts; GL and concurrent commit ordering separate';
END $backlog$;
RESET ROLE;
ROLLBACK;
