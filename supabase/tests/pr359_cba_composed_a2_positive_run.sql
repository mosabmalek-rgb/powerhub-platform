-- Independent A2 positive lifecycle on the installed candidate.
-- Disposable fixtures only; no delivery, network, hosted writes or ACL changes.
BEGIN;
DO $fixture$
DECLARE package text; tenant bigint; site bigint; template bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN
  RAISE EXCEPTION 'disposable automation fixture only';
 END IF;
 IF EXISTS(SELECT 1 FROM public.tenants WHERE slug='cba-a2-run-fixture') THEN
  RAISE EXCEPTION 'CB_A_A2_FIXTURE_COLLISION';
 END IF;
 SELECT p.package_code INTO package
 FROM public.package_feature_policies p JOIN public.feature_catalog f
 ON f.feature_key=p.feature_key AND f.is_active
 WHERE p.feature_key='subscriber_management' AND p.policy='included'
 AND public.powerhub_catalog_package(p.package_code) IS NOT NULL
 ORDER BY p.package_code LIMIT 1;
 IF package IS NULL THEN RAISE EXCEPTION 'CB_A_A2_FIXTURE_PACKAGE_MISSING'; END IF;
 INSERT INTO public.tenants(name,slug,status,package_code)
 VALUES('CB-A automation fixture','cba-a2-run-fixture','active',package) RETURNING id INTO tenant;
 INSERT INTO public.sites(tenant_id,name,code,status)
 VALUES(tenant,'CB-A automation site','CBA-A2-'||tenant::text,'active') RETURNING id INTO site;
 INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body)
 VALUES(tenant,'CB-A payment template','sms','payment_received','Disposable acceptance text') RETURNING id INTO template;
 INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type)
 VALUES(tenant,site,template,'CB-A automatic payment','payment_received','automatic');
END $fixture$;
SET LOCAL ROLE service_role;
DO $verify$
DECLARE tenant bigint; site bigint; automation bigint;
 attempt uuid:=gen_random_uuid(); next_attempt uuid:=gen_random_uuid();
 run_row record; run_id bigint; before_lease timestamptz;
BEGIN
 IF current_user<>'service_role' THEN RAISE EXCEPTION 'CB_A_SERVICE_ROLE_NOT_ACTIVE'; END IF;
 SELECT t.id,s.id,a.id INTO STRICT tenant,site,automation
 FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id
 WHERE t.slug='cba-a2-run-fixture' AND a.name='CB-A automatic payment';
 IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,'cba-positive-1',attempt) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_A2_CLAIM_FAILED'; END IF;
 SELECT r.id,r.lease_until INTO STRICT run_id,before_lease
 FROM public.powerhub_message_automation_runs r
 WHERE r.tenant_id=tenant AND r.site_id=site AND r.automation_id=automation AND r.occurrence_key='cba-positive-1'
 AND r.producer_attempt_id=attempt AND r.status='processing';
 IF before_lease<=clock_timestamp() OR before_lease IS NULL
 THEN RAISE EXCEPTION 'CB_A_A2_CLAIM_LEASE_MISSING'; END IF;
 IF public.powerhub_touch_unified_automation_run_v2(tenant,site,automation,'cba-positive-1',attempt) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_A2_TOUCH_FAILED'; END IF;
 SELECT * INTO STRICT run_row FROM public.powerhub_message_automation_runs r WHERE r.id=run_id;
 IF run_row.lease_until<before_lease OR run_row.lease_until IS NULL
 THEN RAISE EXCEPTION 'CB_A_A2_TOUCH_LEASE_MISMATCH'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,'cba-positive-1',attempt,'completed',0,0,0,0,NULL);
 SELECT * INTO STRICT run_row FROM public.powerhub_message_automation_runs r WHERE r.id=run_id;
 IF run_row.status IS DISTINCT FROM 'completed' OR run_row.finished_at IS NULL OR run_row.lease_until IS NULL
 OR run_row.lease_until>run_row.finished_at OR run_row.lease_until>clock_timestamp()
 OR ROW(run_row.requested,run_row.queued,run_row.skipped,run_row.failed) IS DISTINCT FROM ROW(0,0,0,0)
 THEN RAISE EXCEPTION 'CB_A_A2_FINISH_MISMATCH'; END IF;
 IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,'cba-positive-2',next_attempt) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_A2_NEXT_OCCURRENCE_FAILED'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,'cba-positive-2',next_attempt,'skipped',0,0,0,0,NULL);
 IF (SELECT count(*) FROM public.powerhub_message_automation_runs r WHERE r.tenant_id=tenant AND r.site_id=site AND r.automation_id=automation AND r.status IN ('completed','skipped'))<>2
 THEN RAISE EXCEPTION 'CB_A_A2_OCCURRENCE_COUNT_MISMATCH'; END IF;
 IF EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.tenant_id=tenant)
 THEN RAISE EXCEPTION 'CB_A_A2_UNEXPECTED_MESSAGE'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A2_POSITIVE_RUN_LIFECYCLE_PASS; sequential empty-run only';
END $verify$;

-- Sequential run scheduling: an active occurrence excludes another
-- occurrence; completed occurrences must not create a second run.
DO $schedule$
DECLARE tenant bigint; site bigint; automation bigint; run_row record;
 first_attempt uuid:=gen_random_uuid(); next_attempt uuid:=gen_random_uuid();
 first_occurrence text:='cba-schedule-1'; next_occurrence text:='cba-schedule-2';
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role'
 THEN RAISE EXCEPTION 'disposable scheduling fixture only'; END IF;
 SELECT t.id,s.id,a.id INTO STRICT tenant,site,automation
 FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id
 WHERE t.slug='cba-a2-run-fixture' AND a.name='CB-A automatic payment';
 IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,first_occurrence,first_attempt) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_SCHEDULE_FIRST_CLAIM_FAILED'; END IF;
 IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,next_occurrence,next_attempt) IS DISTINCT FROM false
 THEN RAISE EXCEPTION 'CB_A_SCHEDULE_OVERLAPPING_RUN'; END IF;
 IF EXISTS(SELECT 1 FROM public.powerhub_message_automation_runs r WHERE r.automation_id=automation AND r.occurrence_key=next_occurrence)
 THEN RAISE EXCEPTION 'CB_A_SCHEDULE_PREMATURE_ROW'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,first_occurrence,first_attempt,'completed',0,0,0,0,NULL);
 SELECT * INTO STRICT run_row FROM public.powerhub_message_automation_runs r WHERE r.automation_id=automation AND r.occurrence_key=first_occurrence;
 IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,first_occurrence,first_attempt) IS DISTINCT FROM false
 THEN RAISE EXCEPTION 'CB_A_SCHEDULE_FINISHED_REOPENED'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.powerhub_message_automation_runs r WHERE r.id=run_row.id AND r.status='completed' AND r.finished_at=run_row.finished_at)
 THEN RAISE EXCEPTION 'CB_A_SCHEDULE_FINISHED_ROW_CHANGED'; END IF;
 IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,next_occurrence,next_attempt) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_SCHEDULE_NEXT_CLAIM_FAILED'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,next_occurrence,next_attempt,'skipped',0,0,0,0,NULL);
 IF (SELECT count(*) FROM public.powerhub_message_automation_runs r WHERE r.tenant_id=tenant AND r.site_id=site AND r.automation_id=automation
 AND r.occurrence_key IN(first_occurrence,next_occurrence) AND r.status IN('completed','skipped'))<>2
 THEN RAISE EXCEPTION 'CB_A_SCHEDULE_TERMINAL_COUNT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A2_RUN_SCHEDULING_EXCLUSION_PASS; sequential SQL only';
END $schedule$;
-- Legacy RPCs must not acquire, extend or finalize a v2 run.
DO $legacy_fence$
DECLARE tenant bigint; site bigint; automation bigint; attempt uuid:=gen_random_uuid();
 occurrence text:='cba-legacy-fence'; before_row jsonb; after_row jsonb;
BEGIN
 SELECT t.id,s.id,a.id INTO STRICT tenant,site,automation
 FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id
 WHERE t.slug='cba-a2-run-fixture' AND a.name='CB-A automatic payment';
 IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,occurrence,attempt) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_LEGACY_FENCE_V2_CLAIM_FAILED'; END IF;
 SELECT to_jsonb(r) INTO STRICT before_row FROM public.powerhub_message_automation_runs r
 WHERE r.automation_id=automation AND r.occurrence_key=occurrence;
 BEGIN
  PERFORM public.powerhub_claim_unified_automation_run(tenant,site,automation,'cba-legacy-new');
  RAISE EXCEPTION 'CB_A_LEGACY_CLAIM_ACCEPTED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM IS DISTINCT FROM 'AUTOMATION_LEGACY_PRODUCER_RETIRED' THEN RAISE; END IF;
 END;
 BEGIN
  PERFORM public.powerhub_touch_unified_automation_run(tenant,automation,occurrence);
  RAISE EXCEPTION 'CB_A_LEGACY_TOUCH_ACCEPTED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM IS DISTINCT FROM 'AUTOMATION_LEGACY_PRODUCER_RETIRED' THEN RAISE; END IF;
 END;
 BEGIN
  PERFORM public.powerhub_finish_unified_automation_run(tenant,automation,occurrence,'completed',0,0,0,0,NULL);
  RAISE EXCEPTION 'CB_A_LEGACY_FINISH_ACCEPTED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM IS DISTINCT FROM 'AUTOMATION_LEGACY_PRODUCER_RETIRED' THEN RAISE; END IF;
 END;
 SELECT to_jsonb(r) INTO STRICT after_row FROM public.powerhub_message_automation_runs r
 WHERE r.automation_id=automation AND r.occurrence_key=occurrence;
 IF after_row IS DISTINCT FROM before_row OR EXISTS(SELECT 1 FROM public.powerhub_message_automation_runs r
 WHERE r.automation_id=automation AND r.occurrence_key='cba-legacy-new')
 THEN RAISE EXCEPTION 'CB_A_LEGACY_FENCE_MUTATED_RUN'; END IF;
 IF public.powerhub_touch_unified_automation_run_v2(tenant,site,automation,occurrence,attempt) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_LEGACY_FENCE_V2_TOUCH_FAILED'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,occurrence,attempt,'completed',0,0,0,0,NULL);
 -- Simulate unresolved historical processing state inside a rollback-only
 -- subtransaction. Even an expired legacy lease cannot be adopted by v2.
 BEGIN
  INSERT INTO public.powerhub_message_automation_runs
   (tenant_id,site_id,automation_id,occurrence_key,status,lease_until,producer_attempt_id)
   VALUES(tenant,site,automation,'cba-historical-unresolved','processing',clock_timestamp()-interval '1 hour',NULL);
  SELECT to_jsonb(r) INTO STRICT before_row FROM public.powerhub_message_automation_runs r
    WHERE r.automation_id=automation AND r.occurrence_key='cba-historical-unresolved';
  IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,'cba-historical-unresolved',gen_random_uuid())
   IS DISTINCT FROM false OR public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,'cba-historical-next',gen_random_uuid())
   IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_LEGACY_UNRESOLVED_ADOPTED'; END IF;
  SELECT to_jsonb(r) INTO STRICT after_row FROM public.powerhub_message_automation_runs r
    WHERE r.automation_id=automation AND r.occurrence_key='cba-historical-unresolved';
  IF before_row IS DISTINCT FROM after_row OR EXISTS(SELECT 1 FROM public.powerhub_message_automation_runs r
    WHERE r.automation_id=automation AND r.occurrence_key='cba-historical-next')
   THEN RAISE EXCEPTION 'CB_A_LEGACY_UNRESOLVED_MUTATED'; END IF;
  RAISE EXCEPTION 'CB_A_LEGACY_FIXTURE_ROLLBACK' USING ERRCODE='P0002';
 EXCEPTION WHEN SQLSTATE 'P0002' THEN
  IF SQLERRM IS DISTINCT FROM 'CB_A_LEGACY_FIXTURE_ROLLBACK' THEN RAISE; END IF;
 END;
 RAISE NOTICE 'PR359_CBA_LEGACY_UNRESOLVED_RUN_FENCE_PASS; expired legacy state preserved; no v2 adoption';
 RAISE NOTICE 'PR359_CBA_LEGACY_AUTOMATION_RPC_FENCE_PASS; 3 retired entrypoints; v2 claim/touch/finish preserved';
END $legacy_fence$;
RESET ROLE;
-- Real receipt writer, not direct payment inserts. All data rolls back.
-- No delivery or external calls. Eligibility snapshot is candidate policy only.
DO $receipt_fixture$
DECLARE tenant bigint; site bigint; package text; actor bigint; account bigint; auth_id uuid:=gen_random_uuid();
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable receipt fixture only'; END IF;
 SELECT t.id,s.id,t.package_code INTO STRICT tenant,site,package FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 WHERE t.slug='cba-a2-run-fixture';
 INSERT INTO public.tenant_subscriptions(tenant_id,package_code,status,billing_cycle,started_at,ends_at,
 auto_renew,renewal_count,trial_duration_days,trial_enabled,trial_ends_at)
 VALUES(tenant,package,'active','monthly',now()-interval '1 day',now()+interval '20 days',false,0,NULL,false,NULL);
 INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status,limit_mode,manual_limit)
 VALUES(tenant,'subscriber_management','enabled','unlimited',NULL);
 INSERT INTO auth.users(id,email,aud,role)
 VALUES(auth_id,'cba-a2-receipt@example.invalid','authenticated','authenticated');
 INSERT INTO public.users(auth_user_id,name,email,role,account_status)
 VALUES(auth_id,'CB-A receipt actor','cba-a2-receipt@example.invalid','user','active') ON CONFLICT(auth_user_id) DO NOTHING;
 SELECT id INTO STRICT actor FROM public.users WHERE auth_user_id=auth_id AND role='user' AND account_status='active';
 INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status) VALUES(tenant,actor,'owner',true,'active');
 INSERT INTO public.staff_profiles(tenant_id,site_id,user_id,role,is_active) VALUES(tenant,site,actor,'owner',true);
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active)
 VALUES(tenant,'CB-A receipt cash','cash',0,'#64748b',true) RETURNING id INTO account;
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(tenant,account,site);
END $receipt_fixture$;
SET LOCAL ROLE service_role;
DO $receipt$
DECLARE tenant bigint; site bigint; automation bigint; actor bigint; account bigint;
 sub record; payment record; repeated record; visible record; op uuid:=gen_random_uuid();
 payment_no text:='CBA-'||gen_random_uuid()::text;
BEGIN
 IF current_user<>'service_role' THEN RAISE EXCEPTION 'CB_A_SERVICE_ROLE_NOT_ACTIVE'; END IF;
 SELECT t.id,s.id,a.id INTO STRICT tenant,site,automation
 FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id
 WHERE t.slug='cba-a2-run-fixture' AND a.name='CB-A automatic payment';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-receipt@example.invalid';
 SELECT a.id INTO STRICT account FROM public.company_accounts a WHERE a.tenant_id=tenant AND a.name='CB-A receipt cash';
 SELECT * INTO STRICT sub FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A receipt subscriber','0000000120',NULL,NULL,'residential',gen_random_uuid(),9999);
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-receipt-1',0))
 THEN RAISE EXCEPTION 'CB_A_RECEIPT_PREEXISTING_EVENT'; END IF;
 SELECT * INTO STRICT payment FROM public.powerhub_create_payment(tenant,site,actor,sub.subscriber_id,NULL,payment_no,25,'cash',account,NULL,NULL,NULL,NULL,NULL,NULL,op);
 IF payment.payment_id IS NULL OR payment.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_RECEIPT_CREATE_MISMATCH'; END IF;
 SELECT * INTO STRICT repeated FROM public.powerhub_create_payment(tenant,site,actor,sub.subscriber_id,NULL,payment_no,25,'cash',account,NULL,NULL,NULL,NULL,NULL,NULL,op);
 IF ROW(repeated.payment_id,repeated.replayed) IS DISTINCT FROM ROW(payment.payment_id,true)
 THEN RAISE EXCEPTION 'CB_A_RECEIPT_REPLAY_MISMATCH'; END IF;
 SELECT * INTO STRICT visible FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-receipt-1',0);
 IF ROW(visible.id,visible.subscriber_id,visible.invoice_id,visible.amount)
 IS DISTINCT FROM ROW(payment.payment_id,sub.subscriber_id,NULL::bigint,25::numeric)
 OR visible.paid_at IS NULL THEN RAISE EXCEPTION 'CB_A_RECEIPT_PAGE_MISMATCH'; END IF;
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-receipt-1',payment.payment_id))
 OR (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 e WHERE e.payment_id=payment.payment_id AND e.tenant_id=tenant AND e.site_id=site)<>1
 OR (SELECT count(*) FROM public.powerhub_payment_completion_targets_v2 t WHERE t.payment_id=payment.payment_id AND t.tenant_id=tenant AND t.site_id=site AND t.automation_id=automation)<>1
 OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.account_id=account AND t.related_payment_id=payment.payment_id AND t.transaction_type='collection' AND t.amount=25)<>1
 OR (SELECT count(*) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant AND l.site_id=site AND l.subscriber_id=sub.subscriber_id AND l.payment_id=payment.payment_id AND l.balance_type='available_credit' AND l.entry_type='receipt' AND l.direction='credit' AND l.amount=25)<>1
 OR EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.tenant_id=tenant)
 THEN RAISE EXCEPTION 'CB_A_RECEIPT_EVENT_OR_LEDGER_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A2_PAYMENT_COMPLETION_RECEIPT_PAGE_PASS; sequential SQL only; GL and commit ordering unresolved';
END $receipt$;
RESET ROLE;
-- Characterize suspension/resumption of an existing event target. Only the
-- disposable automation fixture is changed, and the outer transaction rolls back.
UPDATE public.powerhub_message_automations a SET enabled=false
 FROM public.tenants t WHERE a.tenant_id=t.id AND t.slug='cba-a2-run-fixture'
 AND a.name='CB-A automatic payment';
SET LOCAL ROLE service_role;
DO $paused$
DECLARE tenant bigint; site bigint; automation bigint;
BEGIN
 SELECT t.id,s.id,a.id INTO STRICT tenant,site,automation
 FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id
 WHERE t.slug='cba-a2-run-fixture' AND a.name='CB-A automatic payment' AND NOT a.enabled;
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-paused',0))
 OR (SELECT count(*) FROM public.powerhub_payment_completion_targets_v2 t
 WHERE t.tenant_id=tenant AND t.site_id=site AND t.automation_id=automation)<>1
 THEN RAISE EXCEPTION 'CB_A_PAUSED_TARGET_MISMATCH'; END IF;
END $paused$;
RESET ROLE;
UPDATE public.powerhub_message_automations a SET enabled=true
 FROM public.tenants t WHERE a.tenant_id=t.id AND t.slug='cba-a2-run-fixture'
 AND a.name='CB-A automatic payment';
SET LOCAL ROLE service_role;
DO $resumed$
DECLARE tenant bigint; site bigint; automation bigint; payment bigint;
BEGIN
 SELECT t.id,s.id,a.id INTO STRICT tenant,site,automation
 FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id
 WHERE t.slug='cba-a2-run-fixture' AND a.name='CB-A automatic payment' AND a.enabled;
 SELECT p.id INTO STRICT payment FROM public.payments p WHERE p.tenant_id=tenant AND p.site_id=site AND p.amount=25;
 IF (SELECT count(*) FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-resumed',0))<>1
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-resumed',0) p WHERE p.id=payment)
 OR (SELECT count(*) FROM public.powerhub_payment_completion_targets_v2 t
 WHERE t.tenant_id=tenant AND t.site_id=site AND t.automation_id=automation)<>1
 OR EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.tenant_id=tenant)
 THEN RAISE EXCEPTION 'CB_A_RESUMED_TARGET_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A2_PAUSE_RESUME_TARGET_PASS; provisional policy; no delivery or activation';
END $resumed$;
RESET ROLE;
-- Separate synthetic operator in the disposable transaction. No login, ACL
-- changes or historical identity transfer. The local test rolls back all rows.
DO $queue_fixture$
DECLARE auth_id uuid:=gen_random_uuid(); tenant bigint; site bigint; template bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable queue fixture only'; END IF;
 IF EXISTS(SELECT 1 FROM public.users WHERE email='cba-a2-queue@example.invalid')
 THEN RAISE EXCEPTION 'CB_A_QUEUE_FIXTURE_COLLISION'; END IF;
 INSERT INTO auth.users(id,email,aud,role)
 VALUES(auth_id,'cba-a2-queue@example.invalid','authenticated','authenticated');
 INSERT INTO public.users(auth_user_id,name,email,role,platform_role,account_status)
 VALUES(auth_id,'CB-A queue operator','cba-a2-queue@example.invalid','admin','platform_admin','active')
 ON CONFLICT(auth_user_id) DO UPDATE SET role='admin',platform_role='platform_admin';
 SELECT t.id,s.id,mt.id INTO STRICT tenant,site,template FROM public.tenants t
 JOIN public.sites s ON s.tenant_id=t.id JOIN public.powerhub_message_templates mt ON mt.tenant_id=t.id
 WHERE t.slug='cba-a2-run-fixture' AND mt.name='CB-A payment template';
 INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type)
 VALUES(tenant,site,template,'CB-A later payment automation','payment_received','automatic');
END $queue_fixture$;
SET LOCAL ROLE service_role;
DO $queue$
DECLARE tenant bigint; site bigint; automation bigint; template bigint; later_automation bigint; actor bigint;
 payment bigint; subscriber bigint; phone text; op text; page jsonb; msg record;
 occurrence text:='cba-receipt-queue-1'; attempt uuid:=gen_random_uuid();
BEGIN
 IF current_user<>'service_role' THEN RAISE EXCEPTION 'CB_A_SERVICE_ROLE_NOT_ACTIVE'; END IF;
 SELECT t.id,s.id,a.id,a.template_id INTO STRICT tenant,site,automation,template FROM public.tenants t
 JOIN public.sites s ON s.tenant_id=t.id JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id
 WHERE t.slug='cba-a2-run-fixture' AND a.name='CB-A automatic payment';
 SELECT a.id INTO STRICT later_automation FROM public.powerhub_message_automations a
 WHERE a.tenant_id=tenant AND a.site_id=site AND a.name='CB-A later payment automation';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-queue@example.invalid' AND role='admin'
 AND platform_role='platform_admin' AND account_status='active';
 SELECT p.id,p.subscriber_id,s.phone INTO STRICT payment,subscriber,phone FROM public.payments p
 JOIN public.subscribers s ON s.id=p.subscriber_id AND s.tenant_id=p.tenant_id AND s.site_id=p.site_id
 WHERE p.tenant_id=tenant AND p.site_id=site AND p.amount=25;
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,later_automation,occurrence,0))
 THEN RAISE EXCEPTION 'CB_A_LATE_AUTOMATION_RECEIPT_VISIBLE'; END IF;
 IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,occurrence,attempt) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_QUEUE_CLAIM_FAILED'; END IF;
 op:=format('automation:%s:payment:%s',automation,payment);
 page:=jsonb_build_array(jsonb_build_object('subscriber_id',subscriber,'payment_id',payment,
 'operation_key',op,'event_type','payment_received','template_id',template,'recipient',phone,
 'scheduled_at',now(),'payload',jsonb_build_object('operationKey',op,'automationId',automation,
 'occurrenceKey',occurrence,'renderedText','Disposable receipt')));

 -- Direct legacy writes must fail even while a valid V2 run is processing.
 BEGIN
  INSERT INTO public.notification_messages(tenant_id,subscriber_id,channel,event_type,recipient,status,scheduled_at,
    send_type,schedule_type,template_id,automation_id,operation_key,payload,payment_id)
  SELECT tenant,subscriber,'sms','payment_received',phone,'pending',now(),a.send_type,a.schedule_type,template,automation,op,page->0->'payload',payment
  FROM public.powerhub_message_automations a WHERE a.id=automation;
  RAISE EXCEPTION 'CB_A_LEGACY_DIRECT_INSERT_ACCEPTED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM IS DISTINCT FROM 'AUTOMATION_LEGACY_DIRECT_INSERT_RETIRED' THEN RAISE; END IF;
 END;
 BEGIN
  INSERT INTO public.notification_messages(tenant_id,subscriber_id,channel,event_type,recipient,status,scheduled_at,
    send_type,schedule_type,template_id,automation_id,operation_key,payload,payment_id,producer_attempt_id)
  SELECT tenant,subscriber,'sms','payment_received',phone,'pending',now(),a.send_type,a.schedule_type,template,automation,op,page->0->'payload',payment,gen_random_uuid()
  FROM public.powerhub_message_automations a WHERE a.id=automation;
  RAISE EXCEPTION 'CB_A_STALE_DIRECT_INSERT_ACCEPTED';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM IS DISTINCT FROM 'AUTOMATION_RUN_LEASE_LOST' THEN RAISE; END IF;
 END;
 -- A valid attempt must not allow a legacy writer to forge source identity.
 BEGIN
  INSERT INTO public.notification_messages(tenant_id,subscriber_id,channel,event_type,recipient,status,scheduled_at,
    send_type,schedule_type,template_id,automation_id,operation_key,payload,payment_id,producer_attempt_id)
  SELECT tenant,subscriber,'sms','payment_received',phone,'pending',now(),a.send_type,a.schedule_type,template,automation,
    op||':forged',jsonb_set(page->0->'payload','{operationKey}',to_jsonb(op||':forged')),payment,attempt
  FROM public.powerhub_message_automations a WHERE a.id=automation;
  RAISE EXCEPTION 'CB_A_DIRECT_FORGED_KEY_ACCEPTED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM IS DISTINCT FROM 'AUTOMATION_DIRECT_OPERATION_MISMATCH' THEN RAISE; END IF;
 END;
 BEGIN
  INSERT INTO public.notification_messages(tenant_id,subscriber_id,channel,event_type,recipient,status,scheduled_at,
    send_type,schedule_type,template_id,automation_id,operation_key,payload,payment_id,producer_attempt_id)
  SELECT tenant,subscriber,'sms','payment_received',phone,'pending',now(),a.send_type,a.schedule_type,template,automation,op,page->0->'payload',NULL,attempt
  FROM public.powerhub_message_automations a WHERE a.id=automation;
  RAISE EXCEPTION 'CB_A_DIRECT_MISSING_PAYMENT_ACCEPTED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM IS DISTINCT FROM 'AUTOMATION_DIRECT_PAYMENT_SOURCE_MISMATCH' THEN RAISE; END IF;
 END;
 IF EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.tenant_id=tenant AND m.operation_key=op)
 THEN RAISE EXCEPTION 'CB_A_DIRECT_INSERT_LEFT_MESSAGE'; END IF;
 RAISE NOTICE 'PR359_CBA_DIRECT_AUTOMATION_SOURCE_FENCE_PASS; valid lease does not authorize forged source';
 PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,occurrence,attempt,actor,page);
 SELECT * INTO STRICT msg FROM public.notification_messages m WHERE m.tenant_id=tenant AND m.operation_key=op;
 IF msg.subscriber_id IS DISTINCT FROM subscriber OR msg.invoice_id IS NOT NULL
 OR msg.payment_id IS DISTINCT FROM payment
 OR msg.producer_attempt_id IS DISTINCT FROM attempt
 OR msg.automation_id IS DISTINCT FROM automation OR msg.template_id IS DISTINCT FROM template
 OR msg.status IS DISTINCT FROM 'pending' OR msg.channel IS DISTINCT FROM 'sms' OR msg.recipient IS DISTINCT FROM phone
 THEN RAISE EXCEPTION 'CB_A_QUEUE_MESSAGE_MISMATCH'; END IF;
 PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,occurrence,attempt,actor,page);
 IF (SELECT count(*) FROM public.notification_messages m WHERE m.tenant_id=tenant AND m.operation_key=op)<>1
 OR NOT EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.id=msg.id AND m.payload=msg.payload)
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,occurrence,0) p WHERE p.id=payment)
 THEN RAISE EXCEPTION 'CB_A_QUEUE_REPLAY_OR_SAME_OCCURRENCE_MISMATCH'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,occurrence,attempt,'completed',1,1,0,0,NULL);
 BEGIN
  INSERT INTO public.notification_messages(tenant_id,subscriber_id,channel,event_type,recipient,status,scheduled_at,
    send_type,schedule_type,template_id,automation_id,operation_key,payload,payment_id,producer_attempt_id)
  SELECT tenant,subscriber,'sms','payment_received',phone,'pending',now(),a.send_type,a.schedule_type,template,automation,op,page->0->'payload',payment,attempt
  FROM public.powerhub_message_automations a WHERE a.id=automation;
  RAISE EXCEPTION 'CB_A_FINISHED_DIRECT_INSERT_ACCEPTED';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM IS DISTINCT FROM 'AUTOMATION_RUN_LEASE_LOST' THEN RAISE; END IF;
 END;
 IF (SELECT count(*) FROM public.notification_messages m WHERE m.tenant_id=tenant AND m.operation_key=op)<>1
 OR NOT EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.id=msg.id AND m.producer_attempt_id=attempt AND m.payload=msg.payload)
 THEN RAISE EXCEPTION 'CB_A_DIRECT_INSERT_FENCE_CHANGED_REPLAY'; END IF;
 BEGIN
  UPDATE public.notification_messages SET producer_attempt_id=NULL WHERE id=msg.id;
  RAISE EXCEPTION 'CB_A_PROVENANCE_MUTATION_ACCEPTED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM IS DISTINCT FROM 'AUTOMATION_PRODUCER_PROVENANCE_IMMUTABLE' THEN RAISE; END IF;
 END;
 BEGIN
  INSERT INTO public.notification_messages(tenant_id,subscriber_id,channel,event_type,recipient,status,scheduled_at,
    send_type,schedule_type,template_id,automation_id,operation_key,payload)
  SELECT tenant,subscriber,'sms','invoice_issued',phone,'pending',now(),a.send_type,a.schedule_type,template,automation,
   op||':wrong-event',page->0->'payload' FROM public.powerhub_message_automations a WHERE a.id=automation;
  RAISE EXCEPTION 'CB_A_INVOICE_SCOPE_BYPASS_ACCEPTED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM IS DISTINCT FROM 'AUTOMATION_INVOICE_PRODUCER_SCOPE_MISMATCH' THEN RAISE; END IF;
 END;
 BEGIN
  UPDATE public.notification_messages SET event_type='invoice_issued' WHERE id=msg.id;
  RAISE EXCEPTION 'CB_A_PRODUCER_EVENT_REWRITE_ACCEPTED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM IS DISTINCT FROM 'AUTOMATION_PRODUCER_IDENTITY_IMMUTABLE' THEN RAISE; END IF;
 END;
 BEGIN
  UPDATE public.notification_messages SET operation_key=op||':rewritten' WHERE id=msg.id;
  RAISE EXCEPTION 'CB_A_PRODUCER_OPERATION_REWRITE_ACCEPTED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM IS DISTINCT FROM 'AUTOMATION_PRODUCER_IDENTITY_IMMUTABLE' THEN RAISE; END IF;
 END;
 BEGIN
  UPDATE public.notification_messages SET payload=jsonb_set(payload,'{occurrenceKey}',to_jsonb('rewritten'::text)) WHERE id=msg.id;
  RAISE EXCEPTION 'CB_A_PRODUCER_OCCURRENCE_REWRITE_ACCEPTED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM IS DISTINCT FROM 'AUTOMATION_PRODUCER_IDENTITY_IMMUTABLE' THEN RAISE; END IF;
 END;
 BEGIN
  UPDATE public.notification_messages SET automation_id=NULL WHERE id=msg.id;
  RAISE EXCEPTION 'CB_A_PRODUCER_AUTOMATION_REMOVAL_ACCEPTED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM IS DISTINCT FROM 'AUTOMATION_PRODUCER_IDENTITY_IMMUTABLE' THEN RAISE; END IF;
 END;
 -- A V2 message may not be redirected after the canonical queue has bound it.
 BEGIN
  UPDATE public.notification_messages SET recipient='0590000000' WHERE id=msg.id;
  RAISE EXCEPTION 'CB_A_PRODUCER_RECIPIENT_REWRITE_ACCEPTED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM IS DISTINCT FROM 'AUTOMATION_PRODUCER_SOURCE_IMMUTABLE' THEN RAISE; END IF;
 END;
 BEGIN
  -- Trigger executes before FK validation, so even an unassigned ID is rejected
  -- by the identity contract itself.
  UPDATE public.notification_messages SET payment_id=payment+100000000 WHERE id=msg.id;
  RAISE EXCEPTION 'CB_A_PRODUCER_PAYMENT_REWRITE_ACCEPTED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM IS DISTINCT FROM 'AUTOMATION_PRODUCER_SOURCE_IMMUTABLE' THEN RAISE; END IF;
 END;
 RAISE NOTICE 'PR359_CBA_AUTOMATION_PRODUCER_SOURCE_UPDATE_FENCE_PASS';
 -- An ordinary payload update is not a producer identity rewrite.
 BEGIN
  UPDATE public.notification_messages SET payload=payload||'{"cbaDeliveryProbe":true}'::jsonb WHERE id=msg.id;
  IF NOT EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.id=msg.id AND m.payload->>'cbaDeliveryProbe'='true')
  THEN RAISE EXCEPTION 'CB_A_PRODUCER_DELIVERY_UPDATE_BLOCKED'; END IF;
  RAISE EXCEPTION 'CB_A_EXPECTED_FIXTURE_ROLLBACK' USING ERRCODE='P0002';
 EXCEPTION WHEN SQLSTATE 'P0002' THEN
  IF SQLERRM IS DISTINCT FROM 'CB_A_EXPECTED_FIXTURE_ROLLBACK' THEN RAISE; END IF;
 END;
 IF NOT EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.id=msg.id AND m.producer_attempt_id=attempt)
 THEN RAISE EXCEPTION 'CB_A_PROVENANCE_MUTATION_SURVIVED'; END IF;
 RAISE NOTICE 'PR359_CBA_AUTOMATION_PRODUCER_IDENTITY_UPDATE_FENCE_PASS';
 RAISE NOTICE 'PR359_CBA_DIRECT_AUTOMATION_INSERT_FENCE_PASS; legacy/stale/finished attempts rejected; v2 provenance immutable; invoice scope verified';

 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-receipt-queue-2',0))
 THEN RAISE EXCEPTION 'CB_A_QUEUED_PAYMENT_REDISCOVERED'; END IF;
 -- A queued payment must be suppressed only when the durable identity agrees.
 -- Exercise the actual read and replay contracts without modifying hosted data.
 BEGIN
  UPDATE public.notification_messages SET payment_id=NULL WHERE id=msg.id;
  IF NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-receipt-queue-2',0) p WHERE p.id=payment)
  THEN RAISE EXCEPTION 'CB_A_QUEUE_UNCONFIRMED_PAYMENT_HIDDEN'; END IF;
  RAISE EXCEPTION 'CB_A_EXPECTED_FIXTURE_ROLLBACK' USING ERRCODE='P0002';
 EXCEPTION WHEN SQLSTATE 'P0002' THEN
  IF SQLERRM<>'CB_A_EXPECTED_FIXTURE_ROLLBACK' THEN RAISE; END IF;
 END;
 IF NOT EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.id=msg.id AND m.payment_id=payment AND m.payload=msg.payload)
 THEN RAISE EXCEPTION 'CB_A_QUEUE_IDENTITY_ROLLBACK_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A2_RECEIPT_QUEUE_REPLAY_OCCURRENCE_PASS; sequential SQL only; no delivery or share link';
END $queue$;
RESET ROLE;
-- Exercise subscriber creation discovery on the composed schema, using the
-- real subscriber writer and durable queue, not the isolated stub tables.
-- Nested rollback preserves the other lifecycle fixtures in this file.
SET LOCAL ROLE service_role;
DO $subscriber_creation_composed$
DECLARE tenant bigint; site bigint; creator bigint; queue_actor bigint;
 template bigint; automation bigint; floor timestamptz;
 late_id bigint; fresh_id bigint; older_id bigint; outside_id bigint; final_attempt uuid:=gen_random_uuid();
 observed bigint[]; attempt uuid:=gen_random_uuid(); next_attempt uuid:=gen_random_uuid();
 occ text:='cba-composed-subscriber-first'; next_occ text:='cba-composed-subscriber-next'; final_occ text:='cba-composed-subscriber-final';
 op text; phone text; page jsonb; before_row jsonb; after_row jsonb;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role'
 THEN RAISE EXCEPTION 'disposable subscriber creation fixture only'; END IF;
 BEGIN
  SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
  WHERE t.slug='cba-a2-run-fixture';
  SELECT id INTO STRICT creator FROM public.users WHERE email='cba-a2-receipt@example.invalid';
  SELECT id INTO STRICT queue_actor FROM public.users WHERE email='cba-a2-queue@example.invalid'
   AND platform_role='platform_admin' AND account_status='active';
  SELECT subscriber_id INTO STRICT late_id FROM public.powerhub_create_subscriber(tenant,site,creator,
   'CB-A subscriber discovery late','0000000911',NULL,NULL,'residential',gen_random_uuid(),9999);
  SELECT subscriber_id INTO STRICT fresh_id FROM public.powerhub_create_subscriber(tenant,site,creator,
   'CB-A subscriber discovery fresh','0000000912',NULL,NULL,'residential',gen_random_uuid(),9999);
  SELECT subscriber_id INTO STRICT older_id FROM public.powerhub_create_subscriber(tenant,site,creator,
   'CB-A subscriber discovery older','0000000913',NULL,NULL,'residential',gen_random_uuid(),9999);
  SELECT subscriber_id INTO STRICT outside_id FROM public.powerhub_create_subscriber(tenant,site,creator,
   'CB-A subscriber discovery outside','0000000914',NULL,NULL,'residential',gen_random_uuid(),9999);
  SELECT s.created_at INTO STRICT floor FROM public.subscribers s WHERE s.id=late_id;
  IF floor IS NULL OR late_id>=fresh_id THEN RAISE EXCEPTION 'CB_A_SUBSCRIBER_FIXTURE_ORDER'; END IF;
  -- Set deterministic eligibility times only for the disposable fixture.
  UPDATE public.subscribers s SET created_at=floor
   WHERE s.tenant_id=tenant AND s.id IN(fresh_id,outside_id);
  UPDATE public.subscribers s SET created_at=floor-interval '1 microsecond'
   WHERE s.tenant_id=tenant AND s.id=older_id;
  INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body)
   VALUES(tenant,'CB-A composed subscriber template','sms','subscriber_created','Disposable fixture') RETURNING id INTO template;
  INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type,created_at,audience)
   VALUES(tenant,site,template,'CB-A composed subscriber discovery','subscriber_created','automatic',floor,
   jsonb_build_object('subscriberIds',jsonb_build_array(late_id,fresh_id,older_id))) RETURNING id INTO automation;
  SELECT array_agg(p.id ORDER BY p.id) INTO observed
   FROM public.powerhub_subscriber_creation_page_v2(tenant,site,automation,occ,floor,0) p;
  IF observed IS DISTINCT FROM ARRAY[late_id,fresh_id]::bigint[]
   THEN RAISE EXCEPTION 'CB_A_COMPOSED_SUBSCRIBER_ACTIVATION_AUDIENCE %',observed; END IF;
  IF EXISTS(SELECT 1 FROM public.powerhub_subscriber_creation_page_v2(tenant,site,automation,occ,floor-interval '1 microsecond',0))
   THEN RAISE EXCEPTION 'CB_A_COMPOSED_SUBSCRIBER_ACTIVATION_DRIFT'; END IF;
  SELECT array_agg(p.id ORDER BY p.id) INTO observed
   FROM public.powerhub_subscriber_creation_page_v2(tenant,site,automation,occ,floor,late_id) p;
  IF observed IS DISTINCT FROM ARRAY[fresh_id]::bigint[]
   THEN RAISE EXCEPTION 'CB_A_COMPOSED_SUBSCRIBER_CURSOR %',observed; END IF;
  IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,occ,attempt) IS DISTINCT FROM true
   THEN RAISE EXCEPTION 'CB_A_COMPOSED_SUBSCRIBER_CLAIM'; END IF;
  SELECT s.phone INTO STRICT phone FROM public.subscribers s WHERE s.id=fresh_id;
  op:=format('automation:%s:subscriber:%s',automation,fresh_id);
  page:=jsonb_build_array(jsonb_build_object('subscriber_id',fresh_id,'invoice_id',NULL,'payment_id',NULL,
   'operation_key',op,'event_type','subscriber_reference','template_id',template,'recipient',coalesce(phone,''),
   'scheduled_at',now(),'payload',jsonb_build_object('operationKey',op,'automationId',automation,
   'occurrenceKey',occ,'renderedText','Disposable fixture')));
  PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,occ,attempt,queue_actor,page);
  SELECT to_jsonb(m) INTO STRICT before_row FROM public.notification_messages m
   WHERE m.tenant_id=tenant AND m.automation_id=automation AND m.operation_key=op
   AND m.subscriber_id=fresh_id AND m.payment_id IS NULL AND m.invoice_id IS NULL AND m.status='pending';
  PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,occ,attempt,queue_actor,page);
  SELECT to_jsonb(m) INTO STRICT after_row FROM public.notification_messages m
   WHERE m.tenant_id=tenant AND m.automation_id=automation AND m.operation_key=op;
  IF after_row IS DISTINCT FROM before_row THEN RAISE EXCEPTION 'CB_A_COMPOSED_SUBSCRIBER_REPLAY_MUTATION'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.powerhub_subscriber_creation_page_v2(tenant,site,automation,occ,floor,0) p WHERE p.id=fresh_id)
   THEN RAISE EXCEPTION 'CB_A_COMPOSED_SUBSCRIBER_SAME_OCCURRENCE_MISSING'; END IF;
  PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,occ,attempt,'completed',1,1,0,0,NULL);
  IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,next_occ,next_attempt) IS DISTINCT FROM true
   THEN RAISE EXCEPTION 'CB_A_COMPOSED_SUBSCRIBER_NEXT_CLAIM'; END IF;
  SELECT array_agg(p.id ORDER BY p.id) INTO observed
   FROM public.powerhub_subscriber_creation_page_v2(tenant,site,automation,next_occ,floor,0) p;
  IF observed IS DISTINCT FROM ARRAY[late_id]::bigint[]
   THEN RAISE EXCEPTION 'CB_A_COMPOSED_SUBSCRIBER_NEXT_DISCOVERY %',observed; END IF;
  -- Complete the recovered lower ID, then prove that the next occurrence
  -- does not rediscover either confirmed message, even when scanning from zero.
  SELECT s.phone INTO STRICT phone FROM public.subscribers s WHERE s.id=late_id;
  op:=format('automation:%s:subscriber:%s',automation,late_id);
  page:=jsonb_build_array(jsonb_build_object('subscriber_id',late_id,'invoice_id',NULL,'payment_id',NULL,
   'operation_key',op,'event_type','subscriber_reference','template_id',template,'recipient',coalesce(phone,''),
   'scheduled_at',now(),'payload',jsonb_build_object('operationKey',op,'automationId',automation,
   'occurrenceKey',next_occ,'renderedText','Disposable fixture')));
  PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,next_occ,next_attempt,queue_actor,page);
  PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,next_occ,next_attempt,queue_actor,page);
  PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,next_occ,next_attempt,'completed',1,1,0,0,NULL);
  IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,final_occ,final_attempt) IS DISTINCT FROM true
   THEN RAISE EXCEPTION 'CB_A_COMPOSED_SUBSCRIBER_FINAL_CLAIM'; END IF;
  IF EXISTS(SELECT 1 FROM public.powerhub_subscriber_creation_page_v2(tenant,site,automation,final_occ,floor,0))
   OR (SELECT count(*) FROM public.notification_messages m WHERE m.tenant_id=tenant AND m.automation_id=automation)<>2
   OR (SELECT count(DISTINCT m.subscriber_id) FROM public.notification_messages m
       WHERE m.tenant_id=tenant AND m.automation_id=automation AND m.status='pending'
         AND m.payment_id IS NULL AND m.invoice_id IS NULL AND m.subscriber_id IN(late_id,fresh_id))<>2
   THEN RAISE EXCEPTION 'CB_A_COMPOSED_SUBSCRIBER_FINAL_RECONCILIATION'; END IF;
  PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,final_occ,final_attempt,'skipped',0,0,0,0,NULL);
  RAISE NOTICE 'PR359_CBA_COMPOSED_SUBSCRIBER_RESTART_RECONCILIATION_PASS; two durable pending rows; third scan empty; no delivery';
  RAISE EXCEPTION 'CB_A_COMPOSED_SUBSCRIBER_FIXTURE_ROLLBACK' USING ERRCODE='P0002';
 EXCEPTION WHEN SQLSTATE 'P0002' THEN
  IF SQLERRM IS DISTINCT FROM 'CB_A_COMPOSED_SUBSCRIBER_FIXTURE_ROLLBACK' THEN RAISE; END IF;
 END;
 IF EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.automation_id=automation)
 OR EXISTS(SELECT 1 FROM public.subscribers s WHERE s.id IN(late_id,fresh_id,older_id,outside_id))
 OR EXISTS(SELECT 1 FROM public.powerhub_message_automations a WHERE a.id=automation)
 THEN RAISE EXCEPTION 'CB_A_COMPOSED_SUBSCRIBER_ROLLBACK_LEAK'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_SUBSCRIBER_CREATION_PAGE_PASS; real writer, exact activation, audience, durable queue replay, restart cursor, rollback; no delivery';
END $subscriber_creation_composed$;
RESET ROLE;

-- A synthetic invoice isolates the actual payment and queue RPCs from invoice
-- issuance acceptance. No provider calls, real links, or hosted data.
DO $invoice_fixture$
DECLARE tenant bigint; site bigint; actor bigint; sub_id bigint; created record;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable invoice fixture only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 WHERE t.slug='cba-a2-run-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-receipt@example.invalid';
 SELECT * INTO STRICT created FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A invoice receipt','0000000121',NULL,NULL,'residential',gen_random_uuid(),9999);
 sub_id:=created.subscriber_id;
 INSERT INTO public.invoices(tenant_id,site_id,subscriber_id,invoice_no,billing_period,
 due_date,previous_reading,current_reading,consumption_kwh,price_per_kwh,total_amount,paid_amount,balance_due,status,created_by_user_id)
 VALUES(tenant,site,sub_id,'CBA-INV-'||gen_random_uuid()::text,to_char(now(),'YYYY-MM'),
 now()+interval '10 days',10,20,10,5,50,0,50,'issued',actor);
END $invoice_fixture$;
SET LOCAL ROLE service_role;
DO $invoice_queue$
DECLARE tenant bigint; site bigint; automation bigint; template bigint; payer bigint; actor bigint; account bigint;
 invoice bigint; subscriber bigint; phone text; payment record; repeated record; msg record; share_id bigint;
 payment_no text:='CBA-'||gen_random_uuid()::text; payment_op uuid:=gen_random_uuid();
 occurrence text:='cba-invoice-queue-1'; attempt uuid:=gen_random_uuid();
 op text; page jsonb; fixture_hash text:=md5(gen_random_uuid()::text)||md5(gen_random_uuid()::text);
BEGIN
 IF current_user<>'service_role' THEN RAISE EXCEPTION 'CB_A_SERVICE_ROLE_NOT_ACTIVE'; END IF;
 SELECT t.id,s.id,a.id,a.template_id INTO STRICT tenant,site,automation,template FROM public.tenants t
 JOIN public.sites s ON s.tenant_id=t.id JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id
 WHERE t.slug='cba-a2-run-fixture' AND a.name='CB-A automatic payment';
 SELECT id INTO STRICT payer FROM public.users WHERE email='cba-a2-receipt@example.invalid';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-queue@example.invalid' AND role='admin' AND platform_role='platform_admin' AND account_status='active';
 SELECT a.id INTO STRICT account FROM public.company_accounts a WHERE a.tenant_id=tenant AND a.name='CB-A receipt cash';
 SELECT i.id,s.id,s.phone INTO STRICT invoice,subscriber,phone FROM public.invoices i JOIN public.subscribers s
 ON s.id=i.subscriber_id AND s.tenant_id=i.tenant_id AND s.site_id=i.site_id
 WHERE i.tenant_id=tenant AND i.site_id=site AND s.phone='0000000121';
 SELECT * INTO STRICT payment FROM public.powerhub_create_payment(tenant,site,payer,subscriber,invoice,payment_no,50,'cash',account,NULL,NULL,NULL,NULL,NULL,NULL,payment_op);
 SELECT * INTO STRICT repeated FROM public.powerhub_create_payment(tenant,site,payer,subscriber,invoice,payment_no,50,'cash',account,NULL,NULL,NULL,NULL,NULL,NULL,payment_op);
 IF payment.replayed IS DISTINCT FROM false OR ROW(repeated.payment_id,repeated.replayed) IS DISTINCT FROM ROW(payment.payment_id,true)
 OR NOT EXISTS(SELECT 1 FROM public.invoices i WHERE i.id=invoice AND i.tenant_id=tenant AND i.status='paid' AND i.paid_amount=50 AND i.balance_due=0)
 OR NOT EXISTS(SELECT 1 FROM public.payments p WHERE p.id=payment.payment_id AND p.tenant_id=tenant AND p.invoice_id=invoice AND p.amount=50 AND p.invoice_applied_amount=50 AND p.subscriber_credit_amount=0)
 OR (SELECT count(*) FROM public.account_transactions tx WHERE tx.tenant_id=tenant AND tx.account_id=account AND tx.related_payment_id=payment.payment_id AND tx.amount=50 AND tx.transaction_type='collection')<>1
 THEN RAISE EXCEPTION 'CB_A_INVOICE_PAYMENT_MISMATCH'; END IF;
 IF (SELECT count(*) FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,occurrence,0))<>1
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,occurrence,0) p WHERE p.id=payment.payment_id AND p.invoice_id=invoice)
 THEN RAISE EXCEPTION 'CB_A_INVOICE_PAYMENT_VISIBILITY_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A2_INVOICE_COLLECTION_REPLAY_PASS; synthetic invoice, real payment writer';
 IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,occurrence,attempt) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_INVOICE_QUEUE_CLAIM_FAILED'; END IF;
 op:=format('automation:%s:payment:%s',automation,payment.payment_id);
 page:=jsonb_build_array(jsonb_build_object('subscriber_id',subscriber,'invoice_id',invoice,'payment_id',payment.payment_id,
 'operation_key',op,'event_type','payment_received','template_id',template,'recipient',phone,'scheduled_at',now(),
 'link_token_hash',fixture_hash,'link_token_preview','CBAFIX01',
 'payload',jsonb_build_object('operationKey',op,'automationId',automation,'occurrenceKey',occurrence,'renderedText','Disposable invoice receipt')));
 PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,occurrence,attempt,actor,page);
 SELECT id INTO STRICT share_id FROM public.invoice_share_links l WHERE l.tenant_id=tenant AND l.invoice_id=invoice AND l.token_hash=fixture_hash;
 SELECT * INTO STRICT msg FROM public.notification_messages m WHERE m.tenant_id=tenant AND m.operation_key=op;
 PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,occurrence,attempt,actor,page);
 IF msg.invoice_id IS DISTINCT FROM invoice OR msg.subscriber_id IS DISTINCT FROM subscriber OR msg.status IS DISTINCT FROM 'pending'
 OR (SELECT count(*) FROM public.notification_messages m WHERE m.tenant_id=tenant AND m.operation_key=op)<>1
 OR (SELECT count(*) FROM public.invoice_share_links l WHERE l.tenant_id=tenant AND l.invoice_id=invoice)<>1
 OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=tenant AND a.entity_type='invoice_share_link' AND a.entity_id=share_id::text AND a.action='create')<>1
 OR NOT EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.id=msg.id AND m.payload=msg.payload)
 THEN RAISE EXCEPTION 'CB_A_INVOICE_LINK_QUEUE_REPLAY_MISMATCH'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,occurrence,attempt,'completed',1,1,0,0,NULL);
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-invoice-queue-2',0))
 THEN RAISE EXCEPTION 'CB_A_INVOICE_QUEUE_REDISCOVERY'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A2_INVOICE_LINK_QUEUE_REPLAY_PASS; sequential positive path only';
END $invoice_queue$;

-- A rejected multi-row page must not leave partial queue/link/audit effects.
-- The invoice row is first by the candidate's deterministic invoice ordering.
DO $atomic_page$
DECLARE tenant bigint; site bigint; automation bigint; template bigint; payer bigint; actor bigint; account bigint;
 invoice bigint; subscriber bigint; phone text; invoice_payment bigint; extra record;
 occurrence text:='cba-atomic-page'; attempt uuid:=gen_random_uuid(); op_first text; op_second text;
 page jsonb; fixture_hash text:=md5(gen_random_uuid()::text)||md5(gen_random_uuid()::text);
 before_links bigint; before_audit bigint; before_messages bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role'
 THEN RAISE EXCEPTION 'disposable atomic page only'; END IF;
 SELECT t.id,s.id,a.id,a.template_id INTO STRICT tenant,site,automation,template FROM public.tenants t
 JOIN public.sites s ON s.tenant_id=t.id JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id
 WHERE t.slug='cba-a2-run-fixture' AND a.name='CB-A later payment automation';
 SELECT id INTO STRICT payer FROM public.users WHERE email='cba-a2-receipt@example.invalid';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-queue@example.invalid' AND role='admin' AND platform_role='platform_admin' AND account_status='active';
 SELECT a.id INTO STRICT account FROM public.company_accounts a WHERE a.tenant_id=tenant AND a.name='CB-A receipt cash';
 SELECT i.id,s.id,s.phone,p.id INTO STRICT invoice,subscriber,phone,invoice_payment FROM public.invoices i JOIN public.subscribers s
 ON s.id=i.subscriber_id AND s.tenant_id=i.tenant_id AND s.site_id=i.site_id
 JOIN public.payments p ON p.invoice_id=i.id AND p.tenant_id=i.tenant_id AND p.site_id=i.site_id
 WHERE i.tenant_id=tenant AND i.site_id=site AND s.phone='0000000121';
 SELECT * INTO STRICT extra FROM public.powerhub_create_payment(tenant,site,payer,subscriber,NULL,'CBA-'||gen_random_uuid()::text,5,'cash',account,NULL,NULL,NULL,NULL,NULL,NULL,gen_random_uuid());
 IF (SELECT count(*) FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,occurrence,0))<>2
 THEN RAISE EXCEPTION 'CB_A_ATOMIC_PAGE_FIXTURE_MISMATCH'; END IF;
 IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,occurrence,attempt) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_ATOMIC_PAGE_CLAIM_FAILED'; END IF;
 SELECT count(*) INTO before_links FROM public.invoice_share_links l WHERE l.tenant_id=tenant AND l.invoice_id=invoice;
 SELECT count(*) INTO before_audit FROM public.audit_logs a WHERE a.tenant_id=tenant AND a.entity_type='invoice_share_link';
 SELECT count(*) INTO before_messages FROM public.notification_messages m WHERE m.tenant_id=tenant;
 op_first:=format('automation:%s:payment:%s',automation,invoice_payment);
 op_second:=format('automation:%s:payment:%s',automation,extra.payment_id);
 page:=jsonb_build_array(
 jsonb_build_object('subscriber_id',subscriber,'invoice_id',invoice,'payment_id',invoice_payment,
 'operation_key',op_first,'event_type','payment_received','template_id',template,'recipient',phone,'scheduled_at',now(),
 'link_token_hash',fixture_hash,'link_token_preview','CBAFIX02',
 'payload',jsonb_build_object('operationKey',op_first,'automationId',automation,'occurrenceKey',occurrence,'renderedText','Disposable invoice receipt')),
 jsonb_build_object('subscriber_id',subscriber,'payment_id',extra.payment_id,
 'operation_key',op_second,'event_type','payment_received','template_id',template,'recipient','fixture mismatch','scheduled_at',now(),
 'payload',jsonb_build_object('operationKey',op_second,'automationId',automation,'occurrenceKey',occurrence,'renderedText','Disposable extra receipt')));
 BEGIN
  PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,occurrence,attempt,actor,page);
  RAISE EXCEPTION 'CB_A_ATOMIC_PAGE_UNEXPECTED_SUCCESS';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'AUTOMATION_SUBSCRIBER_CHANGED' THEN RAISE; END IF; END;
 IF (SELECT count(*) FROM public.invoice_share_links l WHERE l.tenant_id=tenant AND l.invoice_id=invoice)<>before_links
 OR EXISTS(SELECT 1 FROM public.invoice_share_links l WHERE l.token_hash=fixture_hash)
 OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=tenant AND a.entity_type='invoice_share_link')<>before_audit
 OR (SELECT count(*) FROM public.notification_messages m WHERE m.tenant_id=tenant)<>before_messages
 OR (SELECT count(*) FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,occurrence,0))<>2
 THEN RAISE EXCEPTION 'CB_A_ATOMIC_PAGE_PARTIAL_EFFECT'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,occurrence,attempt,'failed',2,0,0,2,'disposable validation rejection');
 RAISE NOTICE 'PR359_CBA_COMPOSED_A2_ATOMIC_LINK_QUEUE_ROLLBACK_PASS; sequential SQL only';
END $atomic_page$;

-- Exercise normal producer replacement on the actual run and queue tables.
-- Only the disposable test fixture advances lease expiry; no release DDL,
-- grant changes, hosted data, external delivery, or financial mutation.
DO $lease_recovery$
DECLARE tenant bigint; site bigint; automation bigint; template bigint; actor bigint;
 payment bigint; subscriber bigint; phone text; op text; page jsonb;
 occurrence text:='cba-lease-recovery'; first_attempt uuid:=gen_random_uuid();
 replacement uuid:=gen_random_uuid(); saved_run_id bigint; saved_message_id bigint;
 saved_payload jsonb; expired_at timestamptz;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role'
 THEN RAISE EXCEPTION 'disposable lease recovery only'; END IF;
 SELECT t.id,s.id,a.id,a.template_id INTO STRICT tenant,site,automation,template FROM public.tenants t
 JOIN public.sites s ON s.tenant_id=t.id JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id
 WHERE t.slug='cba-a2-run-fixture' AND a.name='CB-A later payment automation';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-queue@example.invalid' AND role='admin' AND platform_role='platform_admin' AND account_status='active';
 SELECT p.id,p.subscriber_id,s.phone INTO STRICT payment,subscriber,phone FROM public.payments p
 JOIN public.subscribers s ON s.id=p.subscriber_id AND s.tenant_id=p.tenant_id AND s.site_id=p.site_id
 WHERE p.tenant_id=tenant AND p.site_id=site AND p.amount=5 AND p.invoice_id IS NULL AND p.status='completed';
 IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,occurrence,first_attempt) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_LEASE_RECOVERY_INITIAL_CLAIM'; END IF;
 IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,occurrence,replacement) IS DISTINCT FROM false
 THEN RAISE EXCEPTION 'CB_A_LEASE_RECOVERY_PREMATURE_CLAIM'; END IF;
 op:=format('automation:%s:payment:%s',automation,payment);
 page:=jsonb_build_array(jsonb_build_object('subscriber_id',subscriber,'payment_id',payment,
 'operation_key',op,'event_type','payment_received','template_id',template,'recipient',phone,
 'scheduled_at',now(),'payload',jsonb_build_object('operationKey',op,'automationId',automation,
 'occurrenceKey',occurrence,'renderedText','Disposable lease recovery receipt')));
 -- Commit/recovery semantics are covered separately by multi-session tests;
 -- this transaction checks exact same-occurrence replay and lease fencing.
 PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,occurrence,first_attempt,actor,page);
 SELECT m.id,m.payload INTO STRICT saved_message_id,saved_payload FROM public.notification_messages m
 WHERE m.tenant_id=tenant AND m.operation_key=op;
 expired_at:=clock_timestamp()-interval '1 second';
 UPDATE public.powerhub_message_automation_runs r SET lease_until=expired_at
 WHERE r.tenant_id=tenant AND r.site_id=site AND r.automation_id=automation
 AND r.occurrence_key=occurrence AND r.producer_attempt_id=first_attempt AND r.status='processing'
 RETURNING r.id INTO STRICT saved_run_id;
 IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,occurrence,replacement) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_LEASE_RECOVERY_REPLACEMENT_FAILED'; END IF;
 BEGIN
  PERFORM public.powerhub_touch_unified_automation_run_v2(tenant,site,automation,occurrence,first_attempt);
  RAISE EXCEPTION 'CB_A_LEASE_RECOVERY_OLD_TOUCH_ACCEPTED';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'AUTOMATION_RUN_LEASE_LOST' THEN RAISE; END IF; END;
 BEGIN
  PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,occurrence,first_attempt,'completed',1,1,0,0,NULL);
  RAISE EXCEPTION 'CB_A_LEASE_RECOVERY_OLD_FINISH_ACCEPTED';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'AUTOMATION_RUN_LEASE_LOST' THEN RAISE; END IF; END;
 IF public.powerhub_touch_unified_automation_run_v2(tenant,site,automation,occurrence,replacement) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_LEASE_RECOVERY_NEW_TOUCH_FAILED'; END IF;
 PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,occurrence,replacement,actor,page);
 IF (SELECT count(*) FROM public.notification_messages m WHERE m.tenant_id=tenant AND m.operation_key=op)<>1
 OR NOT EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.id=saved_message_id AND m.payload=saved_payload)
 THEN RAISE EXCEPTION 'CB_A_LEASE_RECOVERY_DUPLICATE'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,occurrence,replacement,'completed',1,1,0,0,NULL);
 IF NOT EXISTS(SELECT 1 FROM public.powerhub_message_automation_runs r WHERE r.id=saved_run_id AND r.tenant_id=tenant
 AND r.producer_attempt_id=replacement AND r.status='completed' AND r.requested=1 AND r.queued=1 AND r.finished_at IS NOT NULL)
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-lease-followup',0) p WHERE p.id=payment)
 THEN RAISE EXCEPTION 'CB_A_LEASE_RECOVERY_FINAL_STATE'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A2_EXPIRED_LEASE_REPLAY_PASS; sequential fixture expiry, real run and queue RPCs, no duplicate message';
END $lease_recovery$;
RESET ROLE;
-- Isolate approval from earlier invoice fixtures. Actual submit and approve
-- RPCs, synthetic invoice and account settings; no provider or storage call.
DO $approval_fixture$
DECLARE tenant bigint; site bigint; actor bigint; account bigint; sub record;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable documentation fixture only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-a2-run-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-receipt@example.invalid';
 SELECT * INTO STRICT sub FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A documentation receipt','0000000124',NULL,NULL,'residential',gen_random_uuid(),9999);
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active,allow_payment_documentation)
 VALUES(tenant,'CB-A documentation cash','cash',0,'#64748b',true,true) RETURNING id INTO account;
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(tenant,account,site);
 INSERT INTO public.invoices(tenant_id,site_id,subscriber_id,invoice_no,billing_period,due_date,previous_reading,current_reading,consumption_kwh,price_per_kwh,total_amount,paid_amount,balance_due,status,created_by_user_id)
 VALUES(tenant,site,sub.subscriber_id,'CBA-DOC-'||gen_random_uuid()::text,to_char(now(),'YYYY-MM'),now()+interval '10 days',10,20,10,5,50,0,50,'issued',actor);
 -- Supply genuine fixture cycle bounds before any payment, not a repair of
 -- a settled source. GL source planning requires explicit cycle evidence.
 UPDATE public.invoices i SET cycle_start_at=now()-interval '1 hour',cycle_end_at=now(),
  tax_amount=0,credit_applied_amount=0
 WHERE i.tenant_id=tenant AND i.site_id=site AND i.subscriber_id=sub.subscriber_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'CB_A_DOCUMENTATION_GL_CYCLE_FIXTURE'; END IF;
END $approval_fixture$;
SET LOCAL ROLE service_role;
DO $approve$
DECLARE tenant bigint; site bigint; automation bigint; actor bigint; account bigint; subscriber bigint; invoice bigint;
 request record; repeated_request record; payment record; repeated_payment record; operation_id uuid:=gen_random_uuid();
 rejected_request record; rejected_result record; repeated_reject record; rejected_operation uuid:=gen_random_uuid();
 event_before bigint; message_before bigint;
 queue_actor bigint; template bigint; phone text; msg record; page jsonb; op text;
 occurrence text:='cba-documentation-approval'; attempt uuid:=gen_random_uuid();
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role' THEN RAISE EXCEPTION 'disposable approval only'; END IF;
 SELECT t.id,s.id,a.id INTO STRICT tenant,site,automation FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id WHERE t.slug='cba-a2-run-fixture' AND a.name='CB-A automatic payment';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-receipt@example.invalid';
 SELECT a.id INTO STRICT account FROM public.company_accounts a WHERE a.tenant_id=tenant AND a.name='CB-A documentation cash';
 SELECT s.id,i.id INTO STRICT subscriber,invoice FROM public.subscribers s JOIN public.invoices i ON i.subscriber_id=s.id AND i.tenant_id=s.tenant_id AND i.site_id=s.site_id
 WHERE s.tenant_id=tenant AND s.site_id=site AND s.phone='0000000124';
 SELECT count(*) INTO event_before FROM public.powerhub_payment_completion_events_v2 e WHERE e.tenant_id=tenant AND e.site_id=site;
 SELECT count(*) INTO message_before FROM public.notification_messages m WHERE m.tenant_id=tenant;
 -- A real rejected request must not settle the invoice or emit a payment event.
 SELECT * INTO STRICT rejected_request FROM public.powerhub_submit_payment_documentation(tenant,site,actor,subscriber,invoice,account,25,'cash',NULL,NULL,NULL,NULL,rejected_operation);
 SELECT * INTO STRICT rejected_result FROM public.powerhub_reject_payment_documentation(tenant,site,actor,rejected_request.request_id,'Disposable rejection');
 SELECT * INTO STRICT repeated_reject FROM public.powerhub_reject_payment_documentation(tenant,site,actor,rejected_request.request_id,'Disposable rejection');
 IF rejected_request.replayed IS DISTINCT FROM false
 OR rejected_result.request_id IS DISTINCT FROM rejected_request.request_id
 OR repeated_reject.request_id IS DISTINCT FROM rejected_request.request_id
 OR NOT EXISTS(SELECT 1 FROM public.payment_documentation_requests r WHERE r.id=rejected_request.request_id
  AND r.tenant_id=tenant AND r.site_id=site AND r.status='rejected' AND r.payment_id IS NULL)
 OR EXISTS(SELECT 1 FROM public.payments p WHERE p.tenant_id=tenant AND p.invoice_id=invoice)
 OR EXISTS(SELECT 1 FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.account_id=account)
 OR (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 e WHERE e.tenant_id=tenant AND e.site_id=site)<>event_before
 OR (SELECT count(*) FROM public.notification_messages m WHERE m.tenant_id=tenant)<>message_before
 OR NOT EXISTS(SELECT 1 FROM public.invoices i WHERE i.id=invoice AND i.tenant_id=tenant AND i.paid_amount=0 AND i.balance_due=50)
 THEN RAISE EXCEPTION 'CB_A_DOCUMENTATION_REJECTION_EFFECT'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A2_DOCUMENTATION_REJECTION_REPLAY_PASS; real reject and retry; no financial effect';
 SELECT * INTO STRICT request FROM public.powerhub_submit_payment_documentation(tenant,site,actor,subscriber,invoice,account,25,'cash',NULL,NULL,NULL,NULL,operation_id);
 IF request.request_id IS NOT DISTINCT FROM rejected_request.request_id THEN RAISE EXCEPTION 'CB_A_DOCUMENTATION_FRESH_REQUEST_IDENTITY'; END IF;
 SELECT * INTO STRICT repeated_request FROM public.powerhub_submit_payment_documentation(tenant,site,actor,subscriber,invoice,account,25,'cash',NULL,NULL,NULL,NULL,operation_id);
 IF request.replayed IS DISTINCT FROM false OR ROW(repeated_request.request_id,repeated_request.replayed) IS DISTINCT FROM ROW(request.request_id,true)
 OR EXISTS(SELECT 1 FROM public.payments p WHERE p.tenant_id=tenant AND p.invoice_id=invoice)
 OR (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 e WHERE e.tenant_id=tenant AND e.site_id=site)<>event_before
 OR NOT EXISTS(SELECT 1 FROM public.invoices i WHERE i.id=invoice AND i.tenant_id=tenant AND i.paid_amount=0 AND i.balance_due=50)
 THEN RAISE EXCEPTION 'CB_A_DOCUMENTATION_PENDING_EFFECT'; END IF;
 SELECT * INTO STRICT payment FROM public.powerhub_approve_payment_documentation(tenant,site,actor,request.request_id);
 SELECT * INTO STRICT repeated_payment FROM public.powerhub_approve_payment_documentation(tenant,site,actor,request.request_id);
 IF payment.replayed IS DISTINCT FROM false OR ROW(repeated_payment.payment_id,repeated_payment.replayed) IS DISTINCT FROM ROW(payment.payment_id,true)
 OR NOT EXISTS(SELECT 1 FROM public.payment_documentation_requests r WHERE r.id=request.request_id AND r.tenant_id=tenant AND r.site_id=site AND r.status='approved' AND r.payment_id=payment.payment_id)
 OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant AND p.invoice_id=invoice)<>1
 OR NOT EXISTS(SELECT 1 FROM public.payments p WHERE p.id=payment.payment_id AND p.tenant_id=tenant AND p.site_id=site AND p.invoice_id=invoice AND p.amount=25 AND p.status='completed' AND p.invoice_applied_amount=25 AND p.subscriber_credit_amount=0)
 OR NOT EXISTS(SELECT 1 FROM public.invoices i WHERE i.id=invoice AND i.tenant_id=tenant AND i.paid_amount=25 AND i.balance_due=25)
 OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.account_id=account AND t.related_payment_id=payment.payment_id AND t.amount=25 AND t.transaction_type='collection')<>1
 OR (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 e WHERE e.tenant_id=tenant AND e.site_id=site)<>event_before+1
 OR (SELECT count(*) FROM public.powerhub_payment_completion_targets_v2 t WHERE t.tenant_id=tenant AND t.site_id=site AND t.automation_id=automation AND t.payment_id=payment.payment_id)<>1
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-documentation-approval',0) p WHERE p.id=payment.payment_id AND p.invoice_id=invoice)
 OR (SELECT count(*) FROM public.notification_messages m WHERE m.tenant_id=tenant)<>message_before
 THEN RAISE EXCEPTION 'CB_A_DOCUMENTATION_APPROVAL_RECONCILIATION'; END IF;
 IF (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=tenant AND a.site_id=site AND a.entity_type='payment_documentation_request'
   AND a.entity_id=request.request_id::text AND a.action='approve')<>1
 OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=tenant AND a.site_id=site AND a.entity_type='payment_documentation_request'
   AND a.entity_id=rejected_request.request_id::text AND a.action='reject')<>1
 OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.account_id=account)<>1
 THEN RAISE EXCEPTION 'CB_A_DOCUMENTATION_AUDIT_RECONCILIATION'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A2_REAL_DOCUMENTATION_APPROVAL_REPLAY_PASS; real submit/approve RPCs, invoice and account reconciliation, no GL acceptance';
 -- Close the receipt path through the real candidate queue, not merely page visibility.
 SELECT id INTO STRICT queue_actor FROM public.users WHERE email='cba-a2-queue@example.invalid' AND role='admin' AND platform_role='platform_admin' AND account_status='active';
 SELECT a.template_id INTO STRICT template FROM public.powerhub_message_automations a WHERE a.id=automation AND a.tenant_id=tenant AND a.site_id=site;
 SELECT s.phone INTO STRICT phone FROM public.subscribers s WHERE s.id=subscriber AND s.tenant_id=tenant AND s.site_id=site;
 IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,occurrence,attempt) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_DOCUMENTATION_QUEUE_CLAIM'; END IF;
 op:=format('automation:%s:payment:%s',automation,payment.payment_id);
 page:=jsonb_build_array(jsonb_build_object('subscriber_id',subscriber,'invoice_id',invoice,'payment_id',payment.payment_id,
 'operation_key',op,'event_type','payment_received','template_id',template,'recipient',phone,'scheduled_at',now(),
 'payload',jsonb_build_object('operationKey',op,'automationId',automation,'occurrenceKey',occurrence,'renderedText','Disposable approved receipt')));
 PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,occurrence,attempt,queue_actor,page);
 SELECT * INTO STRICT msg FROM public.notification_messages m WHERE m.tenant_id=tenant AND m.operation_key=op;
 PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,occurrence,attempt,queue_actor,page);
 IF (SELECT count(*) FROM public.notification_messages m WHERE m.tenant_id=tenant)<>message_before+1
 OR (SELECT count(*) FROM public.notification_messages m WHERE m.tenant_id=tenant AND m.operation_key=op)<>1
 OR NOT EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.id=msg.id AND m.payload=msg.payload AND m.status='pending'
 AND m.invoice_id=invoice AND m.subscriber_id=subscriber AND m.automation_id=automation AND m.template_id=template)
 THEN RAISE EXCEPTION 'CB_A_DOCUMENTATION_QUEUE_REPLAY'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,occurrence,attempt,'completed',1,1,0,0,NULL);
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-documentation-followup',0) p WHERE p.id=payment.payment_id)
 THEN RAISE EXCEPTION 'CB_A_DOCUMENTATION_QUEUE_REDISCOVERY'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A2_DOCUMENTATION_APPROVED_RECEIPT_QUEUE_PASS; pending only; no provider delivery';
 -- A second documented installment must settle the same invoice without
 -- conflating the two payment identities, cash movements or receipt messages.
 DECLARE
  final_request record; final_payment record; final_replay record;
  final_operation uuid:=gen_random_uuid(); final_attempt uuid:=gen_random_uuid();
  final_occurrence text:='cba-documentation-final-installment';
  final_op text; final_page jsonb; final_msg record;
 BEGIN
  SELECT * INTO STRICT final_request FROM public.powerhub_submit_payment_documentation(tenant,site,actor,subscriber,invoice,account,25,'cash',NULL,NULL,NULL,NULL,final_operation);
  IF final_request.replayed IS DISTINCT FROM false
   OR final_request.request_id IN (request.request_id,rejected_request.request_id)
   OR NOT EXISTS(SELECT 1 FROM public.invoices i WHERE i.id=invoice AND i.tenant_id=tenant AND i.paid_amount=25 AND i.balance_due=25)
   OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant AND p.invoice_id=invoice)<>1
   OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.account_id=account)<>1
   OR (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 e WHERE e.tenant_id=tenant AND e.site_id=site)<>event_before+1
  THEN RAISE EXCEPTION 'CB_A_DOCUMENTATION_FINAL_PENDING_EFFECT'; END IF;
  SELECT * INTO STRICT final_payment FROM public.powerhub_approve_payment_documentation(tenant,site,actor,final_request.request_id);
  SELECT * INTO STRICT final_replay FROM public.powerhub_approve_payment_documentation(tenant,site,actor,final_request.request_id);
  IF final_payment.replayed IS DISTINCT FROM false
   OR final_payment.payment_id IS NOT DISTINCT FROM payment.payment_id
   OR ROW(final_replay.payment_id,final_replay.replayed) IS DISTINCT FROM ROW(final_payment.payment_id,true)
   OR NOT EXISTS(SELECT 1 FROM public.payment_documentation_requests r WHERE r.id=final_request.request_id AND r.tenant_id=tenant AND r.site_id=site AND r.status='approved' AND r.payment_id=final_payment.payment_id)
   OR NOT EXISTS(SELECT 1 FROM public.invoices i WHERE i.id=invoice AND i.tenant_id=tenant AND i.total_amount=50 AND i.paid_amount=50 AND i.balance_due=0)
   OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant AND p.invoice_id=invoice)<>2
   OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant AND p.site_id=site AND p.invoice_id=invoice AND p.id IN (payment.payment_id,final_payment.payment_id) AND p.status='completed' AND p.amount=25 AND p.invoice_applied_amount=25 AND p.subscriber_credit_amount=0)<>2
   OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.account_id=account AND t.related_payment_id=final_payment.payment_id AND t.amount=25 AND t.transaction_type='collection')<>1
   OR (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 e WHERE e.tenant_id=tenant AND e.site_id=site)<>event_before+2
   OR (SELECT count(*) FROM public.powerhub_payment_completion_targets_v2 t WHERE t.tenant_id=tenant AND t.site_id=site AND t.automation_id=automation AND t.payment_id=final_payment.payment_id)<>1
   OR NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,final_occurrence,0) p WHERE p.id=final_payment.payment_id AND p.invoice_id=invoice)
   OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,final_occurrence,0) p WHERE p.id=payment.payment_id)
  THEN RAISE EXCEPTION 'CB_A_DOCUMENTATION_FINAL_INSTALLMENT_RECONCILIATION'; END IF;
  IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,final_occurrence,final_attempt) IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'CB_A_DOCUMENTATION_FINAL_QUEUE_CLAIM'; END IF;
  final_op:=format('automation:%s:payment:%s',automation,final_payment.payment_id);
  final_page:=jsonb_build_array(jsonb_build_object('subscriber_id',subscriber,'invoice_id',invoice,'payment_id',final_payment.payment_id,
  'operation_key',final_op,'event_type','payment_received','template_id',template,'recipient',phone,'scheduled_at',now(),
  'payload',jsonb_build_object('operationKey',final_op,'automationId',automation,'occurrenceKey',final_occurrence,'renderedText','Disposable final installment receipt')));
  PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,final_occurrence,final_attempt,queue_actor,final_page);
  SELECT * INTO STRICT final_msg FROM public.notification_messages m WHERE m.tenant_id=tenant AND m.operation_key=final_op;
  PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,final_occurrence,final_attempt,queue_actor,final_page);
  PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,final_occurrence,final_attempt,'completed',1,1,0,0,NULL);
  IF final_msg.id IS NOT DISTINCT FROM msg.id
   OR (SELECT count(*) FROM public.notification_messages m WHERE m.tenant_id=tenant)<>message_before+2
   OR (SELECT count(*) FROM public.notification_messages m WHERE m.tenant_id=tenant AND m.operation_key IN (op,final_op))<>2
   OR NOT EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.id=msg.id AND m.payload=msg.payload AND m.status='pending')
   OR NOT EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.id=final_msg.id AND m.payload=final_msg.payload AND m.status='pending' AND m.invoice_id=invoice AND m.subscriber_id=subscriber AND m.automation_id=automation)
   OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-documentation-final-followup',0) p WHERE p.id IN (payment.payment_id,final_payment.payment_id))
   OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant AND p.invoice_id=invoice)<>2
   OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.account_id=account)<>2
   OR (SELECT sum(t.amount) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.account_id=account AND t.transaction_type='collection') IS DISTINCT FROM 50::numeric
   OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.account_id=account AND t.related_payment_id=payment.payment_id AND t.amount=25 AND t.transaction_type='collection')<>1
   OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=tenant AND a.site_id=site AND a.entity_type='payment_documentation_request' AND a.entity_id=final_request.request_id::text AND a.action='approve')<>1
   OR NOT EXISTS(SELECT 1 FROM public.payment_documentation_requests r WHERE r.id=rejected_request.request_id AND r.tenant_id=tenant AND r.site_id=site AND r.status='rejected' AND r.payment_id IS NULL)
   OR NOT EXISTS(SELECT 1 FROM public.invoices i WHERE i.id=invoice AND i.tenant_id=tenant AND i.paid_amount=50 AND i.balance_due=0)
  THEN RAISE EXCEPTION 'CB_A_DOCUMENTATION_FINAL_QUEUE_RECONCILIATION'; END IF;
  RAISE NOTICE 'PR359_CBA_COMPOSED_A2_DOCUMENTATION_TWO_INSTALLMENT_SETTLEMENT_PASS; two payments, two cash movements, two pending receipts; GL acceptance unresolved';
 END;
END $approve$;
RESET ROLE;

-- Real source-backed posting of the already verified two-installment chain.
-- Only a disposable tenant with no preceding-period activity may use a zero
-- opening. Independent local actors are fixtures, not historical identities.
DO $gl_reviewer_fixture$
DECLARE tenant bigint; auth_id uuid:=gen_random_uuid(); reviewer bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable GL fixture only'; END IF;
 SELECT id INTO STRICT tenant FROM public.tenants WHERE slug='cba-a2-run-fixture';
 INSERT INTO auth.users(id,email,aud,role) VALUES(auth_id,'cba-a2-gl-reviewer@example.invalid','authenticated','authenticated');
 INSERT INTO public.users(auth_user_id,name,email,role,account_status)
 VALUES(auth_id,'CB-A disposable GL reviewer','cba-a2-gl-reviewer@example.invalid','user','active') ON CONFLICT(auth_user_id) DO NOTHING;
 SELECT id INTO STRICT reviewer FROM public.users WHERE auth_user_id=auth_id AND account_status='active';
 INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status)
 -- The restored tenant_members check does not admit accountant. Use the
 -- existing owner role with a separate fixture identity and retain all guards.
 VALUES(tenant,reviewer,'owner',true,'active');
END $gl_reviewer_fixture$;
SET LOCAL ROLE service_role;
DO $gl_documentation$
DECLARE tenant bigint; site bigint; creator bigint; reviewer bigint; invoice bigint; account bigint;
 cutoff date:=(date_trunc('month',now() AT TIME ZONE 'Asia/Gaza')::date-1);
 opening jsonb; opened jsonb; posted jsonb; repeated jsonb; item record;
 invoice_entry bigint; payment_entry bigint; payment_count integer:=0; entries bigint[]:=ARRAY[]::bigint[];
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role' THEN RAISE EXCEPTION 'disposable GL only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-a2-run-fixture';
 SELECT id INTO STRICT creator FROM public.users WHERE email='cba-a2-receipt@example.invalid';
 SELECT id INTO STRICT reviewer FROM public.users WHERE email='cba-a2-gl-reviewer@example.invalid';
 SELECT i.id INTO STRICT invoice FROM public.invoices i JOIN public.subscribers s ON s.id=i.subscriber_id AND s.tenant_id=i.tenant_id AND s.site_id=i.site_id
 WHERE i.tenant_id=tenant AND i.site_id=site AND s.phone='0000000124';
 SELECT a.id INTO STRICT account FROM public.company_accounts a WHERE a.tenant_id=tenant AND a.name='CB-A documentation cash';
 IF creator=reviewer OR public.powerhub_financial_gl_zero_opening_preflight(tenant,site,cutoff) IS DISTINCT FROM true
 OR EXISTS(SELECT 1 FROM public.financial_gl_entries e WHERE e.tenant_id=tenant AND e.site_id=site)
 THEN RAISE EXCEPTION 'CB_A_DOCUMENTATION_GL_OPENING_PRECONDITION'; END IF;
 opening:=public.powerhub_financial_gl_opening_create(tenant,site,creator,cutoff,'ZERO-OPENING:CB-A-DISPOSABLE','Synthetic local zero opening; preceding activity verified absent','cba-disposable-documentation-gl-opening','[]'::jsonb);
 opened:=public.powerhub_financial_gl_opening_post(tenant,site,(opening->>'openingId')::bigint,reviewer);
 IF opened->>'status' IS DISTINCT FROM 'posted' OR (opened->>'zeroOpening')::boolean IS DISTINCT FROM true
 OR EXISTS(SELECT 1 FROM public.financial_gl_lines l WHERE l.entry_id=(opened->>'entryId')::bigint)
 THEN RAISE EXCEPTION 'CB_A_DOCUMENTATION_GL_ZERO_OPENING'; END IF;
 posted:=public.powerhub_financial_gl_post_source(tenant,site,'invoice',invoice,reviewer);
 repeated:=public.powerhub_financial_gl_post_source(tenant,site,'invoice',invoice,reviewer);
 invoice_entry:=(posted->>'entryId')::bigint;
 IF invoice_entry IS NULL OR posted->>'status' IS DISTINCT FROM 'posted' OR (posted->>'alreadyPosted')::boolean IS DISTINCT FROM false
 OR (repeated->>'entryId')::bigint IS DISTINCT FROM invoice_entry OR (repeated->>'alreadyPosted')::boolean IS DISTINCT FROM true
 OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=invoice_entry)<>2
 OR NOT EXISTS(SELECT 1 FROM public.financial_gl_lines l WHERE l.entry_id=invoice_entry AND l.account_code='1200' AND l.side='debit' AND l.amount=50)
 OR NOT EXISTS(SELECT 1 FROM public.financial_gl_lines l WHERE l.entry_id=invoice_entry AND l.account_code='2200' AND l.side='credit' AND l.amount=50)
 THEN RAISE EXCEPTION 'CB_A_DOCUMENTATION_GL_INVOICE_POSTING'; END IF;
 entries:=array_append(entries,invoice_entry);
 FOR item IN SELECT p.id FROM public.payments p WHERE p.tenant_id=tenant AND p.site_id=site AND p.invoice_id=invoice AND p.status='completed' ORDER BY p.id LOOP
  posted:=public.powerhub_financial_gl_post_source(tenant,site,'payment',item.id,reviewer);
  repeated:=public.powerhub_financial_gl_post_source(tenant,site,'payment',item.id,reviewer);
  payment_entry:=(posted->>'entryId')::bigint;
  IF payment_entry IS NULL OR payment_entry=ANY(entries) OR posted->>'status' IS DISTINCT FROM 'posted'
  OR (posted->>'alreadyPosted')::boolean IS DISTINCT FROM false OR (repeated->>'alreadyPosted')::boolean IS DISTINCT FROM true
  OR (repeated->>'entryId')::bigint IS DISTINCT FROM payment_entry
  OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=payment_entry)<>2
  OR NOT EXISTS(SELECT 1 FROM public.financial_gl_lines l WHERE l.entry_id=payment_entry AND l.account_code='1010' AND l.side='debit' AND l.amount=25)
  OR NOT EXISTS(SELECT 1 FROM public.financial_gl_lines l WHERE l.entry_id=payment_entry AND l.account_code='1200' AND l.side='credit' AND l.amount=25)
  OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.site_id=site AND t.account_id=account AND t.related_payment_id=item.id AND t.amount=25 AND t.transaction_type='collection')<>1
  THEN RAISE EXCEPTION 'CB_A_DOCUMENTATION_GL_PAYMENT_POSTING'; END IF;
  entries:=array_append(entries,payment_entry); payment_count:=payment_count+1;
 END LOOP;
 IF payment_count<>2 OR cardinality(entries)<>3
 OR (SELECT count(*) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant AND e.site_id=site AND e.id=ANY(entries))<>3
 OR (SELECT count(*) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant AND e.site_id=site)<>4
 OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=ANY(entries))<>6
 OR (SELECT sum(CASE WHEN l.side='debit' THEN l.amount ELSE -l.amount END) FROM public.financial_gl_lines l WHERE l.entry_id=ANY(entries) AND l.account_code='1200') IS DISTINCT FROM 0::numeric
 OR (SELECT sum(l.amount) FROM public.financial_gl_lines l WHERE l.entry_id=ANY(entries) AND l.account_code='1010' AND l.side='debit') IS DISTINCT FROM 50::numeric
 OR (SELECT sum(l.amount) FROM public.financial_gl_lines l WHERE l.entry_id=ANY(entries) AND l.side='debit') IS DISTINCT FROM 100::numeric
 OR (SELECT sum(l.amount) FROM public.financial_gl_lines l WHERE l.entry_id=ANY(entries) AND l.side='credit') IS DISTINCT FROM 100::numeric
 THEN RAISE EXCEPTION 'CB_A_DOCUMENTATION_GL_BALANCE_RECONCILIATION'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A2_DOCUMENTATION_GL_SOURCE_CHAIN_PASS; zero opening, invoice and two payments, balanced exact retries; no full-site accounting certification';
END $gl_documentation$;

-- Exercise the current seven-argument share contract directly, on the
-- already reconciled disposable invoice. No public URL, token delivery,
-- or external request. Sharing must not modify any financial source.
DO $direct_invoice_share$
DECLARE tenant bigint; site bigint; actor bigint; invoice bigint; link record;
 fixture_hash text:=repeat('d',64);
 expiry timestamptz:=now()+interval '1 day';
 invoice_before jsonb; payment_before jsonb; account_before jsonb; gl_before jsonb;
 links_before bigint; audit_before bigint; messages_before bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role'
 THEN RAISE EXCEPTION 'disposable direct invoice share only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-a2-run-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-receipt@example.invalid';
 SELECT i.id INTO STRICT invoice FROM public.invoices i JOIN public.subscribers s ON s.id=i.subscriber_id AND s.tenant_id=i.tenant_id
 WHERE i.tenant_id=tenant AND i.site_id=site AND s.phone='0000000124';
 SELECT to_jsonb(i) INTO STRICT invoice_before FROM public.invoices i WHERE i.id=invoice;
 SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) INTO payment_before FROM public.payments p WHERE p.tenant_id=tenant AND p.site_id=site;
 SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) INTO account_before FROM public.account_transactions t WHERE t.tenant_id=tenant;
 SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) INTO gl_before FROM public.financial_gl_entries e WHERE e.tenant_id=tenant AND e.site_id=site;
 SELECT count(*) INTO links_before FROM public.invoice_share_links l WHERE l.tenant_id=tenant AND l.invoice_id=invoice;
 SELECT count(*) INTO audit_before FROM public.audit_logs a WHERE a.tenant_id=tenant AND a.entity_type='invoice_share_link';
 SELECT count(*) INTO messages_before FROM public.notification_messages m WHERE m.tenant_id=tenant;
 SELECT * INTO STRICT link FROM public.powerhub_create_invoice_share_link(
   p_tenant_id=>tenant,p_site_id=>site,p_user_id=>actor,p_invoice_id=>invoice,
   p_token_hash=>fixture_hash,p_token_preview=>'CBA-DIRECT',p_expires_at=>expiry);
 IF link.share_link_id IS NULL
 OR (SELECT count(*) FROM public.invoice_share_links l WHERE l.tenant_id=tenant AND l.invoice_id=invoice)<>links_before+1
 OR NOT EXISTS(SELECT 1 FROM public.invoice_share_links l WHERE l.id=link.share_link_id AND l.tenant_id=tenant
    AND l.invoice_id=invoice AND l.token_hash=fixture_hash AND l.token_preview='CBA-DIRECT'
    AND l.expires_at=expiry AND l.revoked_at IS NULL AND l.view_count=0)
 OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=tenant AND a.entity_type='invoice_share_link')<>audit_before+1
 OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=tenant AND a.site_id=site
    AND a.user_id=actor AND a.entity_type='invoice_share_link' AND a.entity_id=link.share_link_id::text AND a.action='create')<>1
 OR (SELECT to_jsonb(i) FROM public.invoices i WHERE i.id=invoice) IS DISTINCT FROM invoice_before
 OR (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant AND p.site_id=site) IS DISTINCT FROM payment_before
 OR (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant) IS DISTINCT FROM account_before
 OR (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant AND e.site_id=site) IS DISTINCT FROM gl_before
 OR (SELECT count(*) FROM public.notification_messages m WHERE m.tenant_id=tenant)<>messages_before
 THEN RAISE EXCEPTION 'CB_A_DIRECT_INVOICE_SHARE_RECONCILIATION'; END IF;
 RAISE NOTICE 'PR359_CBA_DIRECT_INVOICE_SHARE_CURRENT_CONTRACT_PASS; link and audit only; financial source unchanged; local only';
END $direct_invoice_share$;
RESET ROLE;

-- A separate disposable tenant has no unrelated unposted financial sources.
-- Exercise the installed site-level subledger report, not a hand-built report.
DO $subledger_fixture$
DECLARE tenant bigint; site bigint; package text; actor bigint; reviewer bigint; account bigint; sub record;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable subledger only'; END IF;
 SELECT package_code INTO STRICT package FROM public.tenants WHERE slug='cba-a2-run-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-receipt@example.invalid';
 SELECT id INTO STRICT reviewer FROM public.users WHERE email='cba-a2-gl-reviewer@example.invalid';
 INSERT INTO public.tenants(name,slug,status,package_code)
 VALUES('CB-A subledger fixture','cba-a2-subledger-fixture','active',package) RETURNING id INTO tenant;
 INSERT INTO public.sites(tenant_id,name,code,status)
 VALUES(tenant,'CB-A subledger site','CBA-SL-'||tenant::text,'active') RETURNING id INTO site;
 INSERT INTO public.tenant_subscriptions(tenant_id,package_code,status,billing_cycle,started_at,ends_at,
 auto_renew,renewal_count,trial_duration_days,trial_enabled,trial_ends_at)
 VALUES(tenant,package,'active','monthly',now()-interval '1 day',now()+interval '20 days',false,0,NULL,false,NULL);
 INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status,limit_mode,manual_limit)
 VALUES(tenant,'subscriber_management','enabled','unlimited',NULL);
 INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status)
 VALUES(tenant,actor,'owner',true,'active'),(tenant,reviewer,'owner',true,'active');
 INSERT INTO public.staff_profiles(tenant_id,site_id,user_id,role,is_active) VALUES(tenant,site,actor,'owner',true);
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active,allow_payment_documentation)
 VALUES(tenant,'CB-A subledger cash','cash',0,'#64748b',true,true) RETURNING id INTO account;
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(tenant,account,site);
 SELECT * INTO STRICT sub FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A isolated subledger subscriber','0000000188',NULL,NULL,'residential',gen_random_uuid(),9999);
 INSERT INTO public.invoices(tenant_id,site_id,subscriber_id,invoice_no,billing_period,due_date,previous_reading,current_reading,consumption_kwh,price_per_kwh,total_amount,paid_amount,balance_due,status,created_by_user_id,cycle_start_at,cycle_end_at,tax_amount,credit_applied_amount)
 VALUES(tenant,site,sub.subscriber_id,'CBA-SL-'||gen_random_uuid()::text,to_char(now(),'YYYY-MM'),now()+interval '10 days',10,20,10,5,50,0,50,'issued',actor,now()-interval '1 hour',now(),0,0);
END $subledger_fixture$;
SET LOCAL ROLE service_role;
DO $subledger_acceptance$
DECLARE tenant bigint; site bigint; actor bigint; reviewer bigint; account bigint; invoice bigint; subscriber bigint;
 cutoff date:=(date_trunc('month',now() AT TIME ZONE 'Asia/Gaza')::date-1);
 period_key text:=to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM');
 opening jsonb; opened jsonb; posted jsonb; report jsonb; preview jsonb; step integer;
 period_start timestamptz:=date_trunc('month',now() AT TIME ZONE 'Asia/Gaza') AT TIME ZONE 'Asia/Gaza';
 period_end timestamptz:=(date_trunc('month',now() AT TIME ZONE 'Asia/Gaza')+interval '1 month'-interval '1 microsecond') AT TIME ZONE 'Asia/Gaza';
 request record; payment record; cash_expected numeric; ar_expected numeric;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role'
 THEN RAISE EXCEPTION 'disposable subledger acceptance only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-a2-subledger-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-receipt@example.invalid';
 SELECT id INTO STRICT reviewer FROM public.users WHERE email='cba-a2-gl-reviewer@example.invalid';
 SELECT id INTO STRICT account FROM public.company_accounts WHERE tenant_id=tenant AND name='CB-A subledger cash';
 SELECT i.id,i.subscriber_id INTO STRICT invoice,subscriber FROM public.invoices i WHERE i.tenant_id=tenant AND i.site_id=site;
 IF public.powerhub_financial_gl_zero_opening_preflight(tenant,site,cutoff) IS DISTINCT FROM true THEN RAISE EXCEPTION 'CB_A_SUBLEDGER_ZERO_OPENING_PRECONDITION'; END IF;
 opening:=public.powerhub_financial_gl_opening_create(tenant,site,actor,cutoff,'ZERO-OPENING:CB-A-SUBLEDGER','Synthetic zero opening, no preceding activity','cba-isolated-subledger-opening','[]'::jsonb);
 opened:=public.powerhub_financial_gl_opening_post(tenant,site,(opening->>'openingId')::bigint,reviewer);
 IF opened->>'status' IS DISTINCT FROM 'posted' OR (opened->>'zeroOpening')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'CB_A_SUBLEDGER_OPENING'; END IF;
 posted:=public.powerhub_financial_gl_post_source(tenant,site,'invoice',invoice,reviewer);
 IF posted->>'status' IS DISTINCT FROM 'posted' THEN RAISE EXCEPTION 'CB_A_SUBLEDGER_INVOICE'; END IF;
 FOR step IN 0..2 LOOP
  IF step>0 THEN
   SELECT * INTO STRICT request FROM public.powerhub_submit_payment_documentation(tenant,site,actor,subscriber,invoice,account,25,'cash',NULL,NULL,NULL,NULL,gen_random_uuid());
   SELECT * INTO STRICT payment FROM public.powerhub_approve_payment_documentation(tenant,site,actor,request.request_id);
   posted:=public.powerhub_financial_gl_post_source(tenant,site,'payment',payment.payment_id,reviewer);
   IF posted->>'status' IS DISTINCT FROM 'posted' OR (posted->>'alreadyPosted')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_SUBLEDGER_PAYMENT_POST'; END IF;
  END IF;
  cash_expected:=25*step; ar_expected:=50-cash_expected;
  report:=public.powerhub_financial_gl_subledger_reconciliation(tenant,site,period_key);
  IF report->>'status' IS DISTINCT FROM 'MATCHED_NUMERICALLY_NOT_CERTIFIED'
   OR report->>'accountingCertification' IS DISTINCT FROM 'NOT_CERTIFIED'
   OR (report->>'isApproved')::boolean IS DISTINCT FROM false
   OR (report->>'isMathematicallyMatched')::boolean IS DISTINCT FROM true
   OR (report->>'differenceCount')::integer IS DISTINCT FROM 0
   OR (report->>'unresolvedCount')::integer IS DISTINCT FROM 0
   OR jsonb_array_length(report->'checks') IS DISTINCT FROM 5
   OR (SELECT count(*) FROM jsonb_array_elements(report->'checks') c
        WHERE c->>'status'='MATCHED' AND (c->>'difference')::numeric=0
        AND c->>'code' IN ('1010','1020','1200','1300','2300')
        AND (c->>'glBalance')::numeric=CASE c->>'code' WHEN '1010' THEN cash_expected WHEN '1200' THEN ar_expected ELSE 0 END
        AND (c->>'subledgerBalance')::numeric=CASE c->>'code' WHEN '1010' THEN cash_expected WHEN '1200' THEN ar_expected ELSE 0 END)<>5
   OR (SELECT count(DISTINCT c->>'code') FROM jsonb_array_elements(report->'checks') c)<>5
   OR NOT EXISTS(SELECT 1 FROM public.invoices i WHERE i.id=invoice AND i.paid_amount=cash_expected AND i.balance_due=ar_expected)
   OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant AND p.invoice_id=invoice AND p.status='completed')<>step
   OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.account_id=account AND t.transaction_type='collection')<>step
  THEN RAISE EXCEPTION 'CB_A_SUBLEDGER_STAGE_MISMATCH step=%',step; END IF;
  -- Independently reconcile the installed settlement preview against the
  -- same operational sources and GL report. Read only, no financial lock
  -- or certification is created by this additional check.
  preview:=public.powerhub_financial_settlement_preview(tenant,site,period_start,period_end);
  IF (preview->>'totalCollected')::numeric IS DISTINCT FROM cash_expected
   OR (preview->>'totalExpenses')::numeric IS DISTINCT FROM 0::numeric
   OR (preview->>'inventoryConsumptionCost')::numeric IS DISTINCT FROM 0::numeric
   OR (preview->>'cashOpeningBalance')::numeric IS DISTINCT FROM 0::numeric
   OR (preview->>'cashInflows')::numeric IS DISTINCT FROM cash_expected
   OR (preview->>'cashOutflows')::numeric IS DISTINCT FROM 0::numeric
   OR (preview->>'bookCashBalance')::numeric IS DISTINCT FROM cash_expected
   OR (preview->>'cashBalanceComplete')::boolean IS DISTINCT FROM true
   OR (preview->>'isReconciled')::boolean IS DISTINCT FROM true
   OR (preview->'reconciliation'->>'issueCount')::integer IS DISTINCT FROM 0
   OR (preview->'cashBreakdown'->'inflows'->>'subscriberCollections')::numeric IS DISTINCT FROM cash_expected
   OR public.powerhub_financial_settlement_preview(tenant,site,period_start,period_end) IS DISTINCT FROM preview
  THEN RAISE EXCEPTION 'CB_A_SUBLEDGER_SETTLEMENT_PREVIEW_MISMATCH step=%',step; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_SUBLEDGER_SETTLEMENT_PREVIEW_PARITY_PASS stages=3; read-only settlement and GL reconciliation; local only';
 RAISE NOTICE 'PR359_CBA_ISOLATED_SUBLEDGER_THREE_STAGE_PASS stages=3 checks=15 cash=50 receivables=0; NOT_CERTIFIED; local only';
END $subledger_acceptance$;

-- Exercise the actual settlement lifecycle on the isolated, fully
-- reconciled site. All writes remain inside this rolled-back fixture.
DO $settlement_lifecycle$
DECLARE tenant bigint; site bigint; creator bigint; reviewer bigint;
 settlement bigint; returned_id bigint; stage text; stage_actor bigint;
 original_snapshot jsonb; saved public.financial_settlements%rowtype;
 stable_row jsonb; stable_report jsonb; stable_preview jsonb;
 fingerprint text; expected_audits integer:=1;
 period_key text:=to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM');
 start_at timestamptz:=date_trunc('month',now() AT TIME ZONE 'Asia/Gaza') AT TIME ZONE 'Asia/Gaza';
 end_at timestamptz:=(date_trunc('month',now() AT TIME ZONE 'Asia/Gaza')+interval '1 month'-interval '1 microsecond') AT TIME ZONE 'Asia/Gaza';
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role'
 THEN RAISE EXCEPTION 'disposable settlement lifecycle only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-a2-subledger-fixture';
 SELECT id INTO STRICT creator FROM public.users WHERE email='cba-a2-receipt@example.invalid';
 SELECT id INTO STRICT reviewer FROM public.users WHERE email='cba-a2-gl-reviewer@example.invalid';
 IF creator=reviewer THEN RAISE EXCEPTION 'CB_A_SETTLEMENT_DISTINCT_ACTORS_REQUIRED'; END IF;
 stable_report:=public.powerhub_financial_gl_subledger_reconciliation(tenant,site,period_key);
 stable_preview:=public.powerhub_financial_settlement_preview(tenant,site,start_at,end_at);
 fingerprint:=public.powerhub_financial_settlement_source_fingerprint(tenant,site,start_at,end_at);
 SELECT settlement_id INTO STRICT settlement FROM public.powerhub_create_financial_settlement(
  tenant,site,creator,start_at,end_at,50,'Disposable reconciled settlement');
 SELECT * INTO STRICT saved FROM public.financial_settlements f WHERE f.id=settlement AND f.tenant_id=tenant AND f.site_id=site;
 original_snapshot:=saved.ledger_snapshot;
 IF saved.status IS DISTINCT FROM 'draft'
 OR saved.created_by_user_id IS DISTINCT FROM creator
 OR saved.approved_by_user_id IS NOT NULL OR saved.locked_at IS NOT NULL
 OR saved.total_collected IS DISTINCT FROM 50::numeric
 OR saved.total_expenses IS DISTINCT FROM 0::numeric
 OR saved.book_cash_balance IS DISTINCT FROM 50::numeric
 OR saved.actual_cash IS DISTINCT FROM 50::numeric
 OR saved.difference IS DISTINCT FROM 0::numeric
 OR saved.ledger_reconciliation_status IS DISTINCT FROM 'reconciled'
 OR original_snapshot->>'sourceFingerprint' IS DISTINCT FROM fingerprint
 OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=tenant AND a.site_id=site AND a.entity_type='financial_settlement' AND a.entity_id=settlement::text AND a.action='create')<>1
 THEN RAISE EXCEPTION 'CB_A_SETTLEMENT_DRAFT_MISMATCH'; END IF;
 FOREACH stage IN ARRAY ARRAY['submitted','approved','locked'] LOOP
  stage_actor:=CASE WHEN stage='submitted' THEN creator ELSE reviewer END;
  SELECT settlement_id INTO STRICT returned_id FROM public.powerhub_set_financial_settlement_status(tenant,site,stage_actor,settlement,stage);
  expected_audits:=expected_audits+1;
  SELECT * INTO STRICT saved FROM public.financial_settlements f WHERE f.id=settlement AND f.tenant_id=tenant AND f.site_id=site;
  IF returned_id IS DISTINCT FROM settlement OR saved.status IS DISTINCT FROM stage
   OR saved.ledger_snapshot IS DISTINCT FROM original_snapshot
   OR saved.created_by_user_id IS DISTINCT FROM creator
   OR saved.approved_by_user_id IS DISTINCT FROM (CASE WHEN stage='submitted' THEN NULL::bigint ELSE reviewer END)
   OR (saved.locked_at IS NOT NULL) IS DISTINCT FROM (stage='locked')
   OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=tenant AND a.site_id=site AND a.entity_type='financial_settlement' AND a.entity_id=settlement::text)<>expected_audits
   OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=tenant AND a.site_id=site AND a.entity_type='financial_settlement' AND a.entity_id=settlement::text AND a.action='status_change' AND a.user_id=stage_actor AND a.after_data->>'status'=stage)<>1
  THEN RAISE EXCEPTION 'CB_A_SETTLEMENT_TRANSITION_MISMATCH stage=%',stage; END IF;
  stable_row:=to_jsonb(saved);
  SELECT settlement_id INTO STRICT returned_id FROM public.powerhub_set_financial_settlement_status(tenant,site,stage_actor,settlement,stage);
  IF returned_id IS DISTINCT FROM settlement
   OR (SELECT to_jsonb(f) FROM public.financial_settlements f WHERE f.id=settlement) IS DISTINCT FROM stable_row
   OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=tenant AND a.site_id=site AND a.entity_type='financial_settlement' AND a.entity_id=settlement::text)<>expected_audits
   OR public.powerhub_financial_settlement_source_fingerprint(tenant,site,start_at,end_at) IS DISTINCT FROM fingerprint
   OR public.powerhub_financial_settlement_preview(tenant,site,start_at,end_at) IS DISTINCT FROM stable_preview
   OR public.powerhub_financial_gl_subledger_reconciliation(tenant,site,period_key) IS DISTINCT FROM stable_report
  THEN RAISE EXCEPTION 'CB_A_SETTLEMENT_REPLAY_MISMATCH stage=%',stage; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_SETTLEMENT_FULL_LIFECYCLE_PASS stages=4 exact_replays=3 audit_records=4 difference=0; local fixture only';
END $settlement_lifecycle$;
RESET ROLE;

-- Separate open site; no writes into the locked settlement fixture.
DO $deposit_gl_fixture$
DECLARE tenant bigint; site bigint; package text; actor bigint; reviewer bigint; account bigint; template bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable deposit GL only'; END IF;
 SELECT package_code INTO STRICT package FROM public.tenants WHERE slug='cba-a2-run-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-receipt@example.invalid';
 SELECT id INTO STRICT reviewer FROM public.users WHERE email='cba-a2-gl-reviewer@example.invalid';
 INSERT INTO public.tenants(name,slug,status,package_code)
 VALUES('CB-A deposit GL fixture','cba-a2-deposit-gl-fixture','active',package) RETURNING id INTO tenant;
 INSERT INTO public.sites(tenant_id,name,code,status) VALUES(tenant,'CB-A deposit GL site','CBA-DGL-'||tenant,'active') RETURNING id INTO site;
 INSERT INTO public.tenant_subscriptions(tenant_id,package_code,status,billing_cycle,started_at,ends_at,auto_renew,renewal_count,trial_duration_days,trial_enabled,trial_ends_at)
 VALUES(tenant,package,'active','monthly',now()-interval '1 day',now()+interval '20 days',false,0,NULL,false,NULL);
 INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status,limit_mode,manual_limit)
 VALUES(tenant,'subscriber_management','enabled','unlimited',NULL);
 INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status)
 VALUES(tenant,actor,'owner',true,'active'),(tenant,reviewer,'owner',true,'active');
 INSERT INTO public.staff_profiles(tenant_id,site_id,user_id,role,is_active) VALUES(tenant,site,actor,'owner',true);
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active)
 VALUES(tenant,'CB-A deposit GL cash','cash',0,'#64748b',true) RETURNING id INTO account;
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(tenant,account,site);
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active)
 VALUES(tenant,'CB-A deposit GL wallet','jawwal_pay',0,'#64748b',true) RETURNING id INTO account;
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(tenant,account,site);
 INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body)
 VALUES(tenant,'CB-A deposit message fixture','sms','payment_received','Disposable acceptance text') RETURNING id INTO template;
 INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type,schedule_type,enabled)
 VALUES(tenant,site,template,'CB-A deposit receipt messaging','payment_received','automatic','none',true);
END $deposit_gl_fixture$;
SET LOCAL ROLE service_role;
DO $deposit_gl_acceptance$
DECLARE tenant bigint; site bigint; actor bigint; reviewer bigint; account bigint; receipt record;
 cutoff date:=(date_trunc('month',now() AT TIME ZONE 'Asia/Gaza')::date-1);
 period_key text:=to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM');
 opening jsonb; opened jsonb; plan jsonb; posted jsonb; replay jsonb; report jsonb; v_posted_entry_id bigint;
 before_rows jsonb; after_rows jsonb;
 refund_amount numeric; expected_balance numeric:=75; refund_op uuid; refund_no text;
 refunded record; retried record; refund_snapshot jsonb; replay_snapshot jsonb;
 refund_post jsonb; refund_replay jsonb; refund_entry bigint; rejected boolean:=false;
 second_receipt record; second_receipt_replay record; second_post jsonb; second_op uuid:=gen_random_uuid(); automation bigint;
 mixed_receipt record; mixed_result record; mixed_replay record; mixed_invoice bigint;
 mixed_op uuid:=gen_random_uuid(); mixed_no text; mixed_before jsonb; mixed_after jsonb;
 application_id bigint; application_entry bigint; application_post jsonb; application_replay jsonb;
 noncash_sub record; noncash_receipt record; noncash_result record; noncash_replay record;
 noncash_invoice bigint; noncash_op uuid:=gen_random_uuid(); noncash_no text;
 noncash_payment_count bigint; noncash_cash_count bigint; noncash_adjustment bigint;
 noncash_before_replay jsonb; noncash_after_replay jsonb;
 noncash_gl_before_replay jsonb; noncash_gl_after_replay jsonb;
 integrity_report jsonb; invoice_replay jsonb;
 coverage_report jsonb; correction_report jsonb; correction_count bigint;
 correction_page jsonb; correction_cursor bigint; correction_ids bigint[]:='{}'; correction_page_ids bigint[]; correction_expected bigint[]; correction_round integer:=0;
 wallet_account bigint; wallet_sub record; wallet_receipt record; wallet_refund record; wallet_replay record;
 wallet_op uuid:=gen_random_uuid(); wallet_no text; wallet_entry bigint; wallet_before jsonb; wallet_after jsonb;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role' THEN RAISE EXCEPTION 'disposable deposit GL only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-a2-deposit-gl-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-receipt@example.invalid';
 SELECT id INTO STRICT reviewer FROM public.users WHERE email='cba-a2-gl-reviewer@example.invalid';
 SELECT id INTO STRICT account FROM public.company_accounts WHERE tenant_id=tenant AND name='CB-A deposit GL cash';
 IF public.powerhub_financial_gl_zero_opening_preflight(tenant,site,cutoff) IS DISTINCT FROM true THEN RAISE EXCEPTION 'CB_A_DEPOSIT_GL_OPENING_PRECONDITION'; END IF;
 opening:=public.powerhub_financial_gl_opening_create(tenant,site,actor,cutoff,'ZERO-OPENING:CB-A-DEPOSIT-GL','Synthetic deposit zero opening','cba-deposit-gl-opening','[]'::jsonb);
 opened:=public.powerhub_financial_gl_opening_post(tenant,site,(opening->>'openingId')::bigint,reviewer);
 IF opened->>'status' IS DISTINCT FROM 'posted' OR (opened->>'zeroOpening')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'CB_A_DEPOSIT_GL_OPENING'; END IF;
 SELECT * INTO STRICT receipt FROM public.powerhub_create_subscriber_with_security_deposit(
 tenant,site,actor,'CB-A GL deposit subscriber','0000000198',NULL,NULL,'residential',gen_random_uuid(),9999,
 NULL,NULL,NULL,NULL,false,NULL,NULL,NULL,75,account,'cash','CBA-DGL-'||gen_random_uuid(),NULL,gen_random_uuid());
 IF receipt.security_deposit_payment_id IS NULL THEN RAISE EXCEPTION 'CB_A_DEPOSIT_GL_RECEIPT_MISSING'; END IF;
 SELECT a.id INTO STRICT automation FROM public.powerhub_message_automations a
 WHERE a.tenant_id=tenant AND a.site_id=site AND a.name='CB-A deposit receipt messaging';
 IF NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-deposit-direction',0)
 WHERE id=receipt.security_deposit_payment_id)
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_RECEIPT_EVENT_MISSING'; END IF;
 SELECT jsonb_build_array((SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
 (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
 (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant)) INTO before_rows;
 -- A real receipt exists but has not yet been posted to the GL.
 report:=public.powerhub_financial_gl_subledger_reconciliation(tenant,site,period_key);
 IF (report->'securityDepositAccounting'->>'eventCount')::bigint IS DISTINCT FROM 1::bigint
 OR (report->'securityDepositAccounting'->>'ledgerNet')::numeric IS DISTINCT FROM 75::numeric
 OR (report->'securityDepositAccounting'->>'glLiabilityNet')::numeric IS DISTINCT FROM 0::numeric
 OR (report->'securityDepositAccounting'->>'liabilityDifference')::numeric IS DISTINCT FROM 75::numeric
 OR (report->'securityDepositAccounting'->>'unmappedEventCount')::bigint IS DISTINCT FROM 1::bigint
 OR (report->'securityDepositAccounting'->>'candidateNumericallyMatched')::boolean IS DISTINCT FROM false
 OR report->'securityDepositAccounting'->>'status' IS DISTINCT FROM 'BLOCKED_UNMAPPED_LIABILITY'
 OR (report->'securityDepositAccounting'->>'accountingMappingApproved')::boolean IS DISTINCT FROM false
 OR (report->'securityDepositAccounting'->>'includedInDifferenceCount')::boolean IS DISTINCT FROM false
 OR report->>'accountingCertification' IS DISTINCT FROM 'NOT_CERTIFIED'
 THEN RAISE EXCEPTION 'CB_A_UNPOSTED_DEPOSIT_RECONCILIATION_GATE_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_UNPOSTED_DEPOSIT_RECONCILIATION_GATE_PASS';
 plan:=public.powerhub_financial_gl_source_plan(tenant,site,'payment',receipt.security_deposit_payment_id);
 posted:=public.powerhub_financial_gl_post_source(tenant,site,'payment',receipt.security_deposit_payment_id,reviewer);
 replay:=public.powerhub_financial_gl_post_source(tenant,site,'payment',receipt.security_deposit_payment_id,reviewer);
 v_posted_entry_id:=(posted->>'entryId')::bigint;
 report:=public.powerhub_financial_gl_subledger_reconciliation(tenant,site,period_key);
 SELECT jsonb_build_array((SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
 (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
 (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant)) INTO after_rows;
 IF plan->>'policyVersion' IS DISTINCT FROM 'subscriber-refundable-deposit-receipt-candidate-v1'
 OR posted->>'status' IS DISTINCT FROM 'posted' OR (posted->>'alreadyPosted')::boolean IS DISTINCT FROM false
 OR (replay->>'alreadyPosted')::boolean IS DISTINCT FROM true OR (replay->>'entryId')::bigint IS DISTINCT FROM v_posted_entry_id
 OR (SELECT count(*) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant AND e.site_id=site AND e.source_type='payment' AND e.source_id=receipt.security_deposit_payment_id::text)<>1
 OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=v_posted_entry_id)<>2
 OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=v_posted_entry_id AND l.amount=75 AND ((l.account_code='1010' AND l.side='debit') OR (l.account_code='2260' AND l.side='credit')))<>2
 OR NOT EXISTS(SELECT 1 FROM public.financial_gl_accounts a WHERE a.tenant_id=tenant AND a.code='2260' AND a.account_class='liability' AND a.normal_side='credit')
 OR before_rows IS DISTINCT FROM after_rows
 OR (report->'securityDepositAccounting'->>'expectedLiabilitySourceCount')::bigint IS DISTINCT FROM 1::bigint
 OR (report->'securityDepositAccounting'->>'glLiabilityLineCount')::bigint IS DISTINCT FROM 1::bigint
 OR (report->'securityDepositAccounting'->>'glLiabilityNet')::numeric IS DISTINCT FROM 75::numeric
 OR (report->'securityDepositAccounting'->>'liabilityDifference')::numeric IS DISTINCT FROM 0::numeric
 OR (report->'securityDepositAccounting'->>'unmappedEventCount')::bigint IS DISTINCT FROM 0::bigint
 OR report->'securityDepositAccounting'->>'status' IS DISTINCT FROM 'MATCHED_NUMERICALLY_NOT_CERTIFIED'
 OR (report->'securityDepositAccounting'->>'candidateNumericallyMatched')::boolean IS DISTINCT FROM true
 OR (report->'securityDepositAccounting'->>'accountingMappingApproved')::boolean IS DISTINCT FROM false
 OR (report->'securityDepositAccounting'->>'includedInDifferenceCount')::boolean IS DISTINCT FROM false
 OR report->'securityDepositAccounting'->>'policyApprovalStatus' IS DISTINCT FROM 'PENDING_ACCOUNTING_MAPPING_APPROVAL'
 OR report->>'accountingCertification' IS DISTINCT FROM 'NOT_CERTIFIED'
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_GL_CANDIDATE_MISMATCH'; END IF;
 -- Before this month's receipt, the deposit domain must not include its
 -- ledger or GL movement. This verifies reporting at the period boundary.
 report:=public.powerhub_financial_gl_subledger_reconciliation(tenant,site,to_char(cutoff,'YYYY-MM'));
 IF (report->'securityDepositAccounting'->>'eventCount')::bigint IS DISTINCT FROM 0::bigint
 OR (report->'securityDepositAccounting'->>'ledgerNet')::numeric IS DISTINCT FROM 0::numeric
 OR (report->'securityDepositAccounting'->>'glLiabilityNet')::numeric IS DISTINCT FROM 0::numeric
 OR (report->'securityDepositAccounting'->>'expectedLiabilitySourceCount')::bigint IS DISTINCT FROM 0::bigint
 OR (report->'securityDepositAccounting'->>'glLiabilityLineCount')::bigint IS DISTINCT FROM 0::bigint
 OR report->'securityDepositAccounting'->>'status' IS DISTINCT FROM 'NOT_APPLICABLE'
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_PRIOR_PERIOD_RECONCILIATION_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_DEPOSIT_PRIOR_PERIOD_BOUNDARY_PASS';
 RAISE NOTICE 'PR359_CBA_DEPOSIT_RECEIPT_GL_CANDIDATE_PASS debit=75 credit=75 exact_replay=1; receipt only; NOT_CERTIFIED';
 -- Continue from the existing posted receipt; test real refund writers, not
 -- fabricated ledger rows. The outer transaction rolls all fixture data back.
 -- The established RPC takes the expected full deposit balance, not a
 -- requested partial withdrawal. A stale/partial amount must not mutate it.
 BEGIN
  PERFORM public.powerhub_refund_subscriber_security_deposit(
   p_tenant_id=>tenant,p_site_id=>site,p_user_id=>actor,p_subscriber_id=>receipt.subscriber_id,
   p_amount=>20,p_payment_no=>'CBA-DGL-STALE-'||gen_random_uuid()::text,p_company_account_id=>account,
   p_payment_method=>'cash',p_reference_no=>NULL,p_client_operation_id=>gen_random_uuid(),
   p_terminate_subscription=>false);
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM NOT LIKE '%SECURITY_DEPOSIT_BALANCE_CHANGED%' THEN RAISE; END IF;
  rejected:=true;
 END;
 SELECT jsonb_build_array(
   (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
   (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
   (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant))
 INTO refund_snapshot;
 IF NOT rejected OR refund_snapshot IS DISTINCT FROM after_rows
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_REFUND_STALE_BALANCE_NOT_ATOMIC'; END IF;
 -- Add a second real receipt to the same subscriber. The full refund must
 -- reconcile two source lots, not require a single ledger row for 100.
 SELECT * INTO STRICT second_receipt FROM public.powerhub_record_security_deposit_receipt(
  tenant,site,actor,receipt.subscriber_id,'CBA-DGL-SECOND-'||second_op::text,
  25,account,'cash',NULL,second_op);
 IF second_receipt.payment_id IS NULL OR second_receipt.replayed IS DISTINCT FROM false
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_SECOND_RECEIPT_MISMATCH'; END IF;
 SELECT jsonb_build_array(
   (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
   (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
   (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant))
 INTO refund_snapshot;
 SELECT * INTO STRICT second_receipt_replay FROM public.powerhub_record_security_deposit_receipt(
  tenant,site,actor,receipt.subscriber_id,'CBA-DGL-SECOND-'||second_op::text,
  25,account,'cash',NULL,second_op);
 SELECT jsonb_build_array(
   (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
   (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
   (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant))
 INTO replay_snapshot;
 IF second_receipt_replay.payment_id IS DISTINCT FROM second_receipt.payment_id
 OR second_receipt_replay.replayed IS DISTINCT FROM true
 OR refund_snapshot IS DISTINCT FROM replay_snapshot
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_SECOND_RECEIPT_REPLAY_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_DEPOSIT_SECOND_RECEIPT_EXACT_REPLAY_PASS';
 second_post:=public.powerhub_financial_gl_post_source(tenant,site,'payment',second_receipt.payment_id,reviewer);
 IF second_post->>'status' IS DISTINCT FROM 'posted' OR (second_post->>'alreadyPosted')::boolean IS DISTINCT FROM false
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_SECOND_RECEIPT_GL_MISMATCH'; END IF;
 expected_balance:=100;
 FOREACH refund_amount IN ARRAY ARRAY[100::numeric] LOOP
  refund_op:=gen_random_uuid();
  refund_no:='CBA-DGL-R-'||refund_op::text;
  expected_balance:=expected_balance-refund_amount;
  SELECT * INTO STRICT refunded FROM public.powerhub_refund_subscriber_security_deposit(
   p_tenant_id=>tenant,p_site_id=>site,p_user_id=>actor,p_subscriber_id=>receipt.subscriber_id,
   p_amount=>refund_amount,p_payment_no=>refund_no,p_company_account_id=>account,
   p_payment_method=>'cash',p_reference_no=>NULL,p_client_operation_id=>refund_op,
   p_terminate_subscription=>false);
  IF refunded.payment_id IS NULL OR refunded.replayed IS DISTINCT FROM false
   OR refunded.refunded_amount IS DISTINCT FROM refund_amount
   OR refunded.applied_to_invoices IS DISTINCT FROM 0::numeric
   OR refunded.security_deposit_balance IS DISTINCT FROM expected_balance
   OR refunded.terminated IS DISTINCT FROM false
   OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant AND p.site_id=site
    AND p.subscriber_id=receipt.subscriber_id AND p.id=refunded.payment_id
    AND p.payment_purpose='security_deposit_refund' AND p.amount=refund_amount AND p.status='completed')<>1
   OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant
    AND t.related_payment_id=refunded.payment_id)<>1
   OR NOT EXISTS(SELECT 1 FROM public.account_transactions t WHERE t.tenant_id=tenant
    AND t.site_id=site AND t.account_id=account AND t.related_payment_id=refunded.payment_id
    AND t.transaction_type='withdrawal' AND t.amount=refund_amount)
   OR (SELECT count(*) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant
    AND l.payment_id=refunded.payment_id)<>2
   OR (SELECT count(*) FROM public.subscriber_balance_ledger l JOIN public.subscriber_balance_ledger r ON r.id=l.source_ledger_id
    WHERE l.tenant_id=tenant AND l.site_id=site AND l.subscriber_id=receipt.subscriber_id
    AND l.payment_id=refunded.payment_id AND l.balance_type='security_deposit'
    AND l.entry_type='refund' AND l.direction='debit' AND r.tenant_id=tenant AND r.site_id=site
    AND ((r.payment_id=receipt.security_deposit_payment_id AND l.amount=75)
      OR (r.payment_id=second_receipt.payment_id AND l.amount=25)))<>2
  THEN RAISE EXCEPTION 'CB_A_DEPOSIT_REFUND_SOURCE_MISMATCH amount=%',refund_amount; END IF;
  IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_events_v2 e WHERE e.payment_id=refunded.payment_id)
   OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_targets_v2 t WHERE t.payment_id=refunded.payment_id)
   OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-deposit-direction',0) p WHERE p.id=refunded.payment_id)
   OR (SELECT count(*) FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-deposit-direction',0) p
       WHERE p.id IN(receipt.security_deposit_payment_id,second_receipt.payment_id))<>2
  THEN RAISE EXCEPTION 'CB_A_DEPOSIT_PAYMENT_DIRECTION_MISMATCH'; END IF;
  RAISE NOTICE 'PR359_CBA_REAL_DEPOSIT_PAYMENT_DIRECTION_PASS receipts=2 payout_excluded=1; no delivery';
  SELECT jsonb_build_array(
   (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
   (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
   (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant))
  INTO refund_snapshot;
  SELECT * INTO STRICT retried FROM public.powerhub_refund_subscriber_security_deposit(
   p_tenant_id=>tenant,p_site_id=>site,p_user_id=>actor,p_subscriber_id=>receipt.subscriber_id,
   p_amount=>refund_amount,p_payment_no=>refund_no,p_company_account_id=>account,
   p_payment_method=>'cash',p_reference_no=>NULL,p_client_operation_id=>refund_op,
   p_terminate_subscription=>false);
  SELECT jsonb_build_array(
   (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
   (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
   (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant))
  INTO replay_snapshot;
  IF retried.replayed IS DISTINCT FROM true OR retried.payment_id IS DISTINCT FROM refunded.payment_id
   OR retried.security_deposit_balance IS DISTINCT FROM expected_balance
   OR refund_snapshot IS DISTINCT FROM replay_snapshot
  THEN RAISE EXCEPTION 'CB_A_DEPOSIT_REFUND_REPLAY_MISMATCH amount=%',refund_amount; END IF;
  -- A net-zero operational ledger must still reveal the outstanding GL
  -- refund before posting; net-zero alone cannot certify source coverage.
  report:=public.powerhub_financial_gl_subledger_reconciliation(tenant,site,period_key);
  IF (report->'securityDepositAccounting'->>'ledgerNet')::numeric IS DISTINCT FROM 0::numeric
   OR (report->'securityDepositAccounting'->>'glLiabilityNet')::numeric IS DISTINCT FROM 100::numeric
   OR (report->'securityDepositAccounting'->>'liabilityDifference')::numeric IS DISTINCT FROM -100::numeric
   OR (report->'securityDepositAccounting'->>'unmappedEventCount')::bigint IS DISTINCT FROM 2::bigint
  THEN RAISE EXCEPTION 'CB_A_DEPOSIT_REFUND_UNPOSTED_DIFFERENCE_NOT_VISIBLE'; END IF;
  refund_post:=public.powerhub_financial_gl_post_source(tenant,site,'payment',refunded.payment_id,reviewer);
  refund_replay:=public.powerhub_financial_gl_post_source(tenant,site,'payment',refunded.payment_id,reviewer);
  refund_entry:=(refund_post->>'entryId')::bigint;
  IF refund_post->>'status' IS DISTINCT FROM 'posted'
   OR (refund_post->>'alreadyPosted')::boolean IS DISTINCT FROM false
   OR (refund_replay->>'alreadyPosted')::boolean IS DISTINCT FROM true
   OR (refund_replay->>'entryId')::bigint IS DISTINCT FROM refund_entry
   OR (SELECT count(*) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant AND e.site_id=site
     AND e.source_type='payment' AND e.source_id=refunded.payment_id::text
     AND e.accounting_policy_version='subscriber-refundable-deposit-refund-candidate-v1')<>1
   OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=refund_entry)<>2
   OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=refund_entry AND l.amount=refund_amount
     AND ((l.account_code='2260' AND l.side='debit') OR (l.account_code='1010' AND l.side='credit')))<>2
   OR (SELECT coalesce(sum(CASE WHEN l.side='credit' THEN l.amount ELSE -l.amount END),0)
      FROM public.financial_gl_lines l JOIN public.financial_gl_entries e ON e.id=l.entry_id
      WHERE e.tenant_id=tenant AND e.site_id=site AND l.account_code='2260') IS DISTINCT FROM expected_balance
   OR (SELECT coalesce(sum(CASE WHEN l.side='debit' THEN l.amount ELSE -l.amount END),0)
      FROM public.financial_gl_lines l JOIN public.financial_gl_entries e ON e.id=l.entry_id
      WHERE e.tenant_id=tenant AND e.site_id=site AND l.account_code='1010') IS DISTINCT FROM expected_balance
  THEN RAISE EXCEPTION 'CB_A_DEPOSIT_REFUND_GL_MISMATCH'; END IF;
  SELECT jsonb_build_array(
   (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
   (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
   (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant))
   INTO replay_snapshot;
  IF replay_snapshot IS DISTINCT FROM refund_snapshot
  THEN RAISE EXCEPTION 'CB_A_DEPOSIT_REFUND_GL_MUTATED_OPERATIONAL_SOURCE'; END IF;
  report:=public.powerhub_financial_gl_subledger_reconciliation(tenant,site,period_key);
  IF (report->'securityDepositAccounting'->>'ledgerNet')::numeric IS DISTINCT FROM expected_balance
   OR (report->'securityDepositAccounting'->>'glLiabilityNet')::numeric IS DISTINCT FROM expected_balance
   OR (report->'securityDepositAccounting'->>'liabilityDifference')::numeric IS DISTINCT FROM 0::numeric
   OR (report->'securityDepositAccounting'->>'unmappedEventCount')::bigint IS DISTINCT FROM 0::bigint
   OR report->'securityDepositAccounting'->>'status' IS DISTINCT FROM 'MATCHED_NUMERICALLY_NOT_CERTIFIED'
 OR report->'securityDepositAccounting'->>'policyApprovalStatus' IS DISTINCT FROM 'PENDING_ACCOUNTING_MAPPING_APPROVAL'
   OR report->>'accountingCertification' IS DISTINCT FROM 'NOT_CERTIFIED'
   OR (SELECT coalesce(sum(CASE WHEN t.transaction_type='deposit' THEN t.amount
     WHEN t.transaction_type='withdrawal' THEN -t.amount ELSE 0 END),0)
     FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.site_id=site AND t.account_id=account)
     IS DISTINCT FROM expected_balance
  THEN RAISE EXCEPTION 'CB_A_DEPOSIT_REFUND_OPERATIONAL_RECONCILIATION_MISMATCH amount=%',refund_amount; END IF;
 END LOOP;
 IF (SELECT count(*) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant AND l.site_id=site
     AND l.subscriber_id=receipt.subscriber_id AND l.balance_type='security_deposit')<>4
 OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.site_id=site AND t.account_id=account)<>3
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_REFUND_FINAL_CARDINALITY'; END IF;
 RAISE NOTICE 'PR359_CBA_DEPOSIT_MULTI_LOT_REFUND_GL_CANDIDATE_PASS receipts=75+25 stale_amount=20 rejected refund=100 ledger_net=0 cash_net=0 gl_net=0 exact_operational_and_gl_replays=2; NOT_CERTIFIED';
 -- Mixed settlement: the same operational RPC applies 60 to a real invoice
 -- and returns the remaining 40. This is not yet application GL certification.
 SELECT * INTO STRICT mixed_receipt FROM public.powerhub_record_security_deposit_receipt(
  tenant,site,actor,receipt.subscriber_id,'CBA-DGL-MIX-R-'||gen_random_uuid()::text,
  100,account,'cash',NULL,gen_random_uuid());
 posted:=public.powerhub_financial_gl_post_source(tenant,site,'payment',mixed_receipt.payment_id,reviewer);
 IF posted->>'status' IS DISTINCT FROM 'posted' THEN RAISE EXCEPTION 'CB_A_MIXED_RECEIPT_POST'; END IF;
 INSERT INTO public.invoices(tenant_id,site_id,subscriber_id,invoice_no,billing_period,due_date,
 previous_reading,current_reading,consumption_kwh,price_per_kwh,total_amount,paid_amount,balance_due,
 status,created_by_user_id,cycle_start_at,cycle_end_at,tax_amount,credit_applied_amount)
 VALUES(tenant,site,receipt.subscriber_id,'CBA-DGL-MIX-I-'||gen_random_uuid()::text,to_char(now(),'YYYY-MM'),
 now()+interval '10 days',10,20,10,6,60,0,60,'issued',actor,now()-interval '1 hour',now(),0,0)
 RETURNING id INTO mixed_invoice;
 posted:=public.powerhub_financial_gl_post_source(tenant,site,'invoice',mixed_invoice,reviewer);
 IF posted->>'status' IS DISTINCT FROM 'posted' THEN RAISE EXCEPTION 'CB_A_MIXED_INVOICE_POST'; END IF;
 mixed_no:='CBA-DGL-MIX-P-'||mixed_op::text;
 SELECT * INTO STRICT mixed_result FROM public.powerhub_refund_subscriber_security_deposit(
  tenant,site,actor,receipt.subscriber_id,100,mixed_no,account,'cash',NULL,mixed_op,false);
 IF mixed_result.replayed IS DISTINCT FROM false OR mixed_result.payment_id IS NULL
  OR mixed_result.applied_to_invoices IS DISTINCT FROM 60::numeric
  OR mixed_result.refunded_amount IS DISTINCT FROM 40::numeric
  OR mixed_result.security_deposit_balance IS DISTINCT FROM 0::numeric
  OR mixed_result.remaining_outstanding IS DISTINCT FROM 0::numeric
  OR NOT EXISTS(SELECT 1 FROM public.invoices i WHERE i.id=mixed_invoice
    AND i.credit_applied_amount=60 AND i.balance_due=0 AND i.paid_amount=0 AND i.status='paid')
  OR (SELECT count(*) FROM public.billing_adjustments b WHERE b.tenant_id=tenant AND b.site_id=site
    AND b.invoice_id=mixed_invoice AND b.adjustment_type='security_deposit_applied'
    AND b.state='applied' AND b.amount=60 AND b.metadata->>'operationId'=mixed_op::text)<>1
  OR (SELECT coalesce(sum(l.amount),0) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant
    AND l.invoice_id=mixed_invoice AND l.entry_type='application' AND l.direction='debit'
    AND l.metadata->>'settlementOperationId'=mixed_op::text)<>60
 THEN RAISE EXCEPTION 'CB_A_MIXED_DEPOSIT_SETTLEMENT_MISMATCH'; END IF;
 SELECT jsonb_build_array(
  (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(b) ORDER BY b.id) FROM public.billing_adjustments b WHERE b.tenant_id=tenant),
  (SELECT to_jsonb(i) FROM public.invoices i WHERE i.id=mixed_invoice)) INTO mixed_before;
 SELECT * INTO STRICT mixed_replay FROM public.powerhub_refund_subscriber_security_deposit(
  tenant,site,actor,receipt.subscriber_id,100,mixed_no,account,'cash',NULL,mixed_op,false);
 SELECT jsonb_build_array(
  (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(b) ORDER BY b.id) FROM public.billing_adjustments b WHERE b.tenant_id=tenant),
  (SELECT to_jsonb(i) FROM public.invoices i WHERE i.id=mixed_invoice)) INTO mixed_after;
 IF mixed_replay.replayed IS DISTINCT FROM true OR mixed_replay.payment_id IS DISTINCT FROM mixed_result.payment_id
  OR mixed_replay.applied_to_invoices IS DISTINCT FROM 60::numeric
  OR mixed_replay.refunded_amount IS DISTINCT FROM 40::numeric
  OR mixed_before IS DISTINCT FROM mixed_after
 THEN RAISE EXCEPTION 'CB_A_MIXED_DEPOSIT_SETTLEMENT_REPLAY_MISMATCH'; END IF;
 posted:=public.powerhub_financial_gl_post_source(tenant,site,'payment',mixed_result.payment_id,reviewer);
 IF posted->>'status' IS DISTINCT FROM 'posted' THEN RAISE EXCEPTION 'CB_A_MIXED_PAYOUT_POST'; END IF;
 report:=public.powerhub_financial_gl_subledger_reconciliation(tenant,site,period_key);
 IF (report->'securityDepositAccounting'->>'ledgerNet')::numeric IS DISTINCT FROM 0::numeric
  OR (report->'securityDepositAccounting'->>'glLiabilityNet')::numeric IS DISTINCT FROM 60::numeric
  OR (report->'securityDepositAccounting'->>'liabilityDifference')::numeric IS DISTINCT FROM -60::numeric
  OR (report->'securityDepositAccounting'->>'unmappedEventCount')::bigint IS DISTINCT FROM 1::bigint
  OR report->'securityDepositAccounting'->>'status' IS DISTINCT FROM 'BLOCKED_UNMAPPED_LIABILITY'
  OR report->>'accountingCertification' IS DISTINCT FROM 'NOT_CERTIFIED'
 THEN RAISE EXCEPTION 'CB_A_MIXED_DEPOSIT_APPLICATION_GL_GAP_NOT_VISIBLE'; END IF;
 RAISE NOTICE 'PR359_CBA_MIXED_DEPOSIT_SETTLEMENT_REPLAY_PASS receipt=100 application=60 refund=40; application GL gap=60; NOT_CERTIFIED';
 SELECT b.id INTO STRICT application_id FROM public.billing_adjustments b
 WHERE b.tenant_id=tenant AND b.site_id=site AND b.invoice_id=mixed_invoice
   AND b.adjustment_type='security_deposit_applied' AND b.metadata->>'operationId'=mixed_op::text;
 application_post:=public.powerhub_financial_gl_post_source(tenant,site,'deposit_application',application_id,reviewer);
 application_replay:=public.powerhub_financial_gl_post_source(tenant,site,'deposit_application',application_id,reviewer);
 application_entry:=(application_post->>'entryId')::bigint;
 IF application_post->>'status' IS DISTINCT FROM 'posted'
 OR (application_post->>'alreadyPosted')::boolean IS DISTINCT FROM false
 OR (application_replay->>'alreadyPosted')::boolean IS DISTINCT FROM true
 OR (application_replay->>'entryId')::bigint IS DISTINCT FROM application_entry
 OR (SELECT count(*) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant AND e.site_id=site
  AND e.source_type='deposit_application' AND e.source_id=application_id::text
  AND e.accounting_policy_version='subscriber-refundable-deposit-application-candidate-v1')<>1
 OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=application_entry)<>2
 OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=application_entry AND l.amount=60
  AND ((l.account_code='2260' AND l.side='debit') OR (l.account_code='1200' AND l.side='credit')))<>2
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_APPLICATION_GL_MISMATCH'; END IF;
 SELECT jsonb_build_array(
  (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(b) ORDER BY b.id) FROM public.billing_adjustments b WHERE b.tenant_id=tenant),
  (SELECT to_jsonb(i) FROM public.invoices i WHERE i.id=mixed_invoice)) INTO mixed_after;
 IF mixed_after IS DISTINCT FROM mixed_before THEN RAISE EXCEPTION 'CB_A_DEPOSIT_APPLICATION_GL_MUTATED_SOURCE'; END IF;
 report:=public.powerhub_financial_gl_subledger_reconciliation(tenant,site,period_key);
 IF (report->'securityDepositAccounting'->>'ledgerNet')::numeric IS DISTINCT FROM 0::numeric
  OR (report->'securityDepositAccounting'->>'glLiabilityNet')::numeric IS DISTINCT FROM 0::numeric
  OR (report->'securityDepositAccounting'->>'liabilityDifference')::numeric IS DISTINCT FROM 0::numeric
  OR (report->'securityDepositAccounting'->>'unmappedEventCount')::bigint IS DISTINCT FROM 0::bigint
  OR (report->'securityDepositAccounting'->>'candidateNumericallyMatched')::boolean IS DISTINCT FROM true
  OR NOT EXISTS(SELECT 1 FROM jsonb_array_elements(report->'checks') c WHERE c->>'code'='1200'
    AND (c->>'glBalance')::numeric=0 AND (c->>'subledgerBalance')::numeric=0)
  OR NOT EXISTS(SELECT 1 FROM jsonb_array_elements(report->'checks') c WHERE c->>'code'='1010'
    AND (c->>'glBalance')::numeric=60 AND (c->>'subledgerBalance')::numeric=60
    AND c->>'status'='MATCHED')
  OR report->>'accountingCertification' IS DISTINCT FROM 'NOT_CERTIFIED'
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_APPLICATION_FINAL_GL_RECONCILIATION_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_MIXED_DEPOSIT_APPLICATION_GL_PASS receipt=100 application=60 refund=40 liability=0 ar=0 cash=60 exact_replay=1; NOT_CERTIFIED';
 -- Full noncash use with remaining receivables: no payout or termination.
 SELECT * INTO STRICT noncash_sub FROM public.powerhub_create_subscriber(
  tenant,site,actor,'CB-A noncash settlement subscriber','0000000199',NULL,NULL,'residential',gen_random_uuid(),9999);
 SELECT * INTO STRICT noncash_receipt FROM public.powerhub_record_security_deposit_receipt(
  tenant,site,actor,noncash_sub.subscriber_id,'CBA-DGL-NC-R-'||gen_random_uuid()::text,
  50,account,'cash',NULL,gen_random_uuid());
 posted:=public.powerhub_financial_gl_post_source(tenant,site,'payment',noncash_receipt.payment_id,reviewer);
 IF posted->>'status' IS DISTINCT FROM 'posted' THEN RAISE EXCEPTION 'CB_A_NONCASH_RECEIPT_POST'; END IF;
 INSERT INTO public.invoices(tenant_id,site_id,subscriber_id,invoice_no,billing_period,due_date,
 previous_reading,current_reading,consumption_kwh,price_per_kwh,total_amount,paid_amount,balance_due,
 status,created_by_user_id,cycle_start_at,cycle_end_at,tax_amount,credit_applied_amount)
 VALUES(tenant,site,noncash_sub.subscriber_id,'CBA-DGL-NC-I-'||gen_random_uuid()::text,to_char(now(),'YYYY-MM'),
 now()+interval '10 days',10,20,10,8,80,0,80,'issued',actor,now()-interval '1 hour',now(),0,0)
 RETURNING id INTO noncash_invoice;
 posted:=public.powerhub_financial_gl_post_source(tenant,site,'invoice',noncash_invoice,reviewer);
 IF posted->>'status' IS DISTINCT FROM 'posted' THEN RAISE EXCEPTION 'CB_A_NONCASH_INVOICE_POST'; END IF;
 SELECT count(*) INTO noncash_payment_count FROM public.payments p WHERE p.tenant_id=tenant AND p.site_id=site;
 SELECT count(*) INTO noncash_cash_count FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.site_id=site;
 noncash_no:='CBA-DGL-NC-P-'||noncash_op::text;
 SELECT * INTO STRICT noncash_result FROM public.powerhub_refund_subscriber_security_deposit(
  tenant,site,actor,noncash_sub.subscriber_id,50,noncash_no,account,'cash',NULL,noncash_op,true);
 SELECT jsonb_build_array(
  (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(b) ORDER BY b.id) FROM public.billing_adjustments b WHERE b.tenant_id=tenant),
  (SELECT to_jsonb(i) FROM public.invoices i WHERE i.id=noncash_invoice)) INTO noncash_before_replay;
 SELECT * INTO STRICT noncash_replay FROM public.powerhub_refund_subscriber_security_deposit(
  tenant,site,actor,noncash_sub.subscriber_id,50,noncash_no,account,'cash',NULL,noncash_op,true);
 SELECT jsonb_build_array(
  (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(b) ORDER BY b.id) FROM public.billing_adjustments b WHERE b.tenant_id=tenant),
  (SELECT to_jsonb(i) FROM public.invoices i WHERE i.id=noncash_invoice)) INTO noncash_after_replay;
 IF noncash_before_replay IS DISTINCT FROM noncash_after_replay
 OR noncash_result.replayed IS DISTINCT FROM false OR noncash_replay.replayed IS DISTINCT FROM true
 OR noncash_result.payment_id IS NOT NULL OR noncash_replay.payment_id IS NOT NULL
 OR noncash_result.applied_to_invoices IS DISTINCT FROM 50::numeric
 OR noncash_replay.applied_to_invoices IS DISTINCT FROM 50::numeric
 OR noncash_result.refunded_amount IS DISTINCT FROM 0::numeric
 OR noncash_result.security_deposit_balance IS DISTINCT FROM 0::numeric
 OR noncash_result.remaining_outstanding IS DISTINCT FROM 30::numeric
 OR noncash_result.terminated IS DISTINCT FROM false
 OR noncash_result.termination_blocked IS DISTINCT FROM true
 OR noncash_replay.termination_blocked IS DISTINCT FROM true
 OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant AND p.site_id=site)<>noncash_payment_count
 OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.site_id=site)<>noncash_cash_count
 OR NOT EXISTS(SELECT 1 FROM public.invoices i WHERE i.id=noncash_invoice AND i.paid_amount=0
   AND i.credit_applied_amount=50 AND i.balance_due=30 AND i.status='partially_paid')
 OR (SELECT count(*) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant
   AND l.site_id=site AND l.invoice_id=noncash_invoice AND l.entry_type='application'
   AND l.metadata->>'settlementOperationId'=noncash_op::text AND l.amount=50 AND l.direction='debit')<>1
 THEN RAISE EXCEPTION 'CB_A_NONCASH_SETTLEMENT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_NONCASH_DEPOSIT_EXACT_REPLAY_SNAPSHOT_PASS';
 SELECT b.id INTO STRICT noncash_adjustment FROM public.billing_adjustments b
 WHERE b.tenant_id=tenant AND b.site_id=site AND b.invoice_id=noncash_invoice
 AND b.adjustment_type='security_deposit_applied' AND b.metadata->>'operationId'=noncash_op::text;
 application_post:=public.powerhub_financial_gl_post_source(tenant,site,'deposit_application',noncash_adjustment,reviewer);
 SELECT jsonb_build_array(
  (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant AND e.site_id=site),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.entry_id,l.id) FROM public.financial_gl_lines l
   JOIN public.financial_gl_entries e ON e.id=l.entry_id WHERE e.tenant_id=tenant AND e.site_id=site)) INTO noncash_gl_before_replay;
 application_replay:=public.powerhub_financial_gl_post_source(tenant,site,'deposit_application',noncash_adjustment,reviewer);
 SELECT jsonb_build_array(
  (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant AND e.site_id=site),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.entry_id,l.id) FROM public.financial_gl_lines l
   JOIN public.financial_gl_entries e ON e.id=l.entry_id WHERE e.tenant_id=tenant AND e.site_id=site)) INTO noncash_gl_after_replay;
 IF noncash_gl_before_replay IS DISTINCT FROM noncash_gl_after_replay THEN RAISE EXCEPTION 'CB_A_NONCASH_GL_REPLAY_MUTATED_JOURNAL'; END IF;
 RAISE NOTICE 'PR359_CBA_NONCASH_GL_REPLAY_JOURNAL_SNAPSHOT_PASS';
 IF application_post->>'status' IS DISTINCT FROM 'posted'
 OR (application_replay->>'alreadyPosted')::boolean IS DISTINCT FROM true
 OR application_post->>'entryId' IS DISTINCT FROM application_replay->>'entryId'
 THEN RAISE EXCEPTION 'CB_A_NONCASH_GL_REPLAY'; END IF;
 report:=public.powerhub_financial_gl_subledger_reconciliation(tenant,site,period_key);
 IF (report->'securityDepositAccounting'->>'candidateNumericallyMatched')::boolean IS DISTINCT FROM true
 OR (report->'securityDepositAccounting'->>'ledgerNet')::numeric IS DISTINCT FROM 0::numeric
 OR NOT EXISTS(SELECT 1 FROM jsonb_array_elements(report->'checks') c WHERE c->>'code'='1200'
  AND (c->>'glBalance')::numeric=30 AND (c->>'subledgerBalance')::numeric=30 AND c->>'status'='MATCHED')
 OR NOT EXISTS(SELECT 1 FROM jsonb_array_elements(report->'checks') c WHERE c->>'code'='1010'
  AND (c->>'glBalance')::numeric=110 AND (c->>'subledgerBalance')::numeric=110 AND c->>'status'='MATCHED')
 THEN RAISE EXCEPTION 'CB_A_NONCASH_GL_RECONCILIATION'; END IF;
 RAISE NOTICE 'PR359_CBA_NONCASH_DEPOSIT_APPLICATION_PASS application=50 refund=0 outstanding=30 termination_blocked=true; NOT_CERTIFIED';
 -- Audit both original invoices after their separately journaled credits.
 -- The original invoice fingerprint must remain stable; no new journal.
 SELECT jsonb_build_array(
  (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant AND e.site_id=site),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.entry_id,l.id) FROM public.financial_gl_lines l
   JOIN public.financial_gl_entries e ON e.id=l.entry_id WHERE e.tenant_id=tenant AND e.site_id=site)) INTO noncash_gl_before_replay;
 invoice_replay:=public.powerhub_financial_gl_post_source(tenant,site,'invoice',mixed_invoice,reviewer);
 IF invoice_replay->>'status' IS DISTINCT FROM 'posted'
 OR (invoice_replay->>'alreadyPosted')::boolean IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_MIXED_INVOICE_ORIGINAL_REPLAY'; END IF;
 invoice_replay:=public.powerhub_financial_gl_post_source(tenant,site,'invoice',noncash_invoice,reviewer);
 IF invoice_replay->>'status' IS DISTINCT FROM 'posted'
 OR (invoice_replay->>'alreadyPosted')::boolean IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_NONCASH_INVOICE_ORIGINAL_REPLAY'; END IF;
 SELECT jsonb_build_array(
  (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant AND e.site_id=site),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.entry_id,l.id) FROM public.financial_gl_lines l
   JOIN public.financial_gl_entries e ON e.id=l.entry_id WHERE e.tenant_id=tenant AND e.site_id=site)) INTO noncash_gl_after_replay;
 IF noncash_gl_before_replay IS DISTINCT FROM noncash_gl_after_replay THEN RAISE EXCEPTION 'CB_A_ORIGINAL_INVOICE_REPLAY_MUTATED_JOURNAL'; END IF;
 RAISE NOTICE 'PR359_CBA_ORIGINAL_INVOICE_GL_REPLAY_SNAPSHOT_PASS';
 integrity_report:=public.powerhub_financial_gl_source_integrity(tenant,site,period_key);
 IF (integrity_report->>'isClean')::boolean IS DISTINCT FROM true
 OR (integrity_report->>'driftedEntries')::bigint IS DISTINCT FROM 0::bigint
 OR (integrity_report->>'invalidSources')::bigint IS DISTINCT FROM 0::bigint
 OR (integrity_report->>'unauditedEntries')::bigint IS DISTINCT FROM 0::bigint
 OR (integrity_report->>'checkedEntries')::bigint IS DISTINCT FROM
   (SELECT count(*) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant AND e.site_id=site AND e.period<=period_key)
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_SOURCE_INTEGRITY_MISMATCH %',integrity_report; END IF;
 RAISE NOTICE 'PR359_CBA_DEPOSIT_SOURCE_INTEGRITY_PASS original_invoice_replays=2; all posted entries audited; NOT_CERTIFIED';
 coverage_report:=public.powerhub_financial_gl_source_coverage(tenant,site,period_key);
 IF (coverage_report->'sources'->'depositApplications'->>'throughPeriod')::bigint IS DISTINCT FROM 2::bigint
 OR (coverage_report->'sources'->'depositApplications'->>'missingGL')::bigint IS DISTINCT FROM 0::bigint
 OR (coverage_report->'sources'->'payments'->>'missingGL')::bigint IS DISTINCT FROM 0::bigint
 OR (coverage_report->'sources'->'payments'->>'withoutLinkedCollection')::bigint IS DISTINCT FROM 0::bigint
 OR (coverage_report->'sources'->'payments'->>'linkedCollectionMismatch')::bigint IS DISTINCT FROM 0::bigint
 OR (coverage_report->'sourceIntegrity'->>'isClean')::boolean IS DISTINCT FROM true
 OR coverage_report->>'accountingCertification' IS DISTINCT FROM 'NOT_CERTIFIED'
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_SOURCE_COVERAGE_MISMATCH %',coverage_report; END IF;
 IF (report->'securityDepositAccounting'->>'invalidReceiptLotEventCount')::bigint IS DISTINCT FROM 0::bigint
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_RECEIPT_LOT_RECONCILIATION'; END IF;
 RAISE NOTICE 'PR359_CBA_DEPOSIT_RECEIPT_LOT_RECONCILIATION_PASS; valid receipt allocations; NOT_CERTIFIED';
 -- All synthetic lifecycle movements reconcile; the policy approval gate must
 -- nevertheless remain false even after source coverage and GL integrity pass.
 IF report->'securityDepositAccounting'->>'status' IS DISTINCT FROM 'MATCHED_NUMERICALLY_NOT_CERTIFIED'
 OR report->'securityDepositAccounting'->>'policyApprovalStatus' IS DISTINCT FROM 'PENDING_ACCOUNTING_MAPPING_APPROVAL'
 OR (report->'securityDepositAccounting'->>'accountingMappingApproved')::boolean IS DISTINCT FROM false
 OR (report->'securityDepositAccounting'->>'includedInDifferenceCount')::boolean IS DISTINCT FROM false
 OR report->>'accountingCertification' IS DISTINCT FROM 'NOT_CERTIFIED'
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_POLICY_GATE_NOT_PRESERVED'; END IF;
 RAISE NOTICE 'PR359_CBA_DEPOSIT_POLICY_GATE_PRESERVED; numeric matching is not accounting approval';
 RAISE NOTICE 'PR359_CBA_DEPOSIT_SOURCE_COVERAGE_PASS application_sources=2 missingGL=0 payment_movement_mismatch=0; NOT_CERTIFIED';
 -- Electronic account lifecycle: the same liability must reconcile without
 -- changing the physical cash balance or creating a receivable movement.
 SELECT id INTO STRICT wallet_account FROM public.company_accounts WHERE tenant_id=tenant AND name='CB-A deposit GL wallet';
 SELECT * INTO STRICT wallet_sub FROM public.powerhub_create_subscriber(
  tenant,site,actor,'CB-A wallet deposit subscriber','0000000200',NULL,NULL,'residential',gen_random_uuid(),9999);
 SELECT * INTO STRICT wallet_receipt FROM public.powerhub_record_security_deposit_receipt(
  tenant,site,actor,wallet_sub.subscriber_id,'CBA-DGL-W-R-'||gen_random_uuid()::text,
  45,wallet_account,'jawwal_pay',NULL,gen_random_uuid());
 posted:=public.powerhub_financial_gl_post_source(tenant,site,'payment',wallet_receipt.payment_id,reviewer);
 wallet_entry:=(posted->>'entryId')::bigint;
 IF posted->>'status' IS DISTINCT FROM 'posted'
 OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=wallet_entry)<>2
 OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=wallet_entry AND l.amount=45
   AND ((l.account_code='1020' AND l.side='debit') OR (l.account_code='2260' AND l.side='credit')))<>2
 THEN RAISE EXCEPTION 'CB_A_WALLET_DEPOSIT_RECEIPT_GL'; END IF;
 report:=public.powerhub_financial_gl_subledger_reconciliation(tenant,site,period_key);
 IF (report->'securityDepositAccounting'->>'ledgerNet')::numeric IS DISTINCT FROM 45::numeric
 OR (report->'securityDepositAccounting'->>'glLiabilityNet')::numeric IS DISTINCT FROM 45::numeric
 OR (report->'securityDepositAccounting'->>'candidateNumericallyMatched')::boolean IS DISTINCT FROM true
 OR NOT EXISTS(SELECT 1 FROM jsonb_array_elements(report->'checks') c WHERE c->>'code'='1020'
    AND (c->>'glBalance')::numeric=45 AND (c->>'subledgerBalance')::numeric=45 AND c->>'status'='MATCHED')
 OR NOT EXISTS(SELECT 1 FROM jsonb_array_elements(report->'checks') c WHERE c->>'code'='1010'
    AND (c->>'glBalance')::numeric=110 AND (c->>'subledgerBalance')::numeric=110 AND c->>'status'='MATCHED')
 THEN RAISE EXCEPTION 'CB_A_WALLET_RECEIPT_RECONCILIATION'; END IF;
 wallet_no:='CBA-DGL-W-F-'||wallet_op::text;
 SELECT * INTO STRICT wallet_refund FROM public.powerhub_refund_subscriber_security_deposit(
  tenant,site,actor,wallet_sub.subscriber_id,45,wallet_no,wallet_account,'jawwal_pay',NULL,wallet_op,false);
 IF wallet_refund.replayed IS DISTINCT FROM false OR wallet_refund.refunded_amount IS DISTINCT FROM 45::numeric
 OR wallet_refund.applied_to_invoices IS DISTINCT FROM 0::numeric OR wallet_refund.security_deposit_balance IS DISTINCT FROM 0::numeric
 THEN RAISE EXCEPTION 'CB_A_WALLET_REFUND_RESULT'; END IF;
 posted:=public.powerhub_financial_gl_post_source(tenant,site,'payment',wallet_refund.payment_id,reviewer);
 wallet_entry:=(posted->>'entryId')::bigint;
 IF posted->>'status' IS DISTINCT FROM 'posted'
 OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=wallet_entry)<>2
 OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=wallet_entry AND l.amount=45
    AND ((l.account_code='2260' AND l.side='debit') OR (l.account_code='1020' AND l.side='credit')))<>2
 THEN RAISE EXCEPTION 'CB_A_WALLET_REFUND_GL'; END IF;
 SELECT jsonb_build_array(
  (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.financial_gl_lines l JOIN public.financial_gl_entries e ON e.id=l.entry_id WHERE e.tenant_id=tenant)) INTO wallet_before;
 SELECT * INTO STRICT wallet_replay FROM public.powerhub_refund_subscriber_security_deposit(
  tenant,site,actor,wallet_sub.subscriber_id,45,wallet_no,wallet_account,'jawwal_pay',NULL,wallet_op,false);
 replay:=public.powerhub_financial_gl_post_source(tenant,site,'payment',wallet_refund.payment_id,reviewer);
 SELECT jsonb_build_array(
  (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.financial_gl_lines l JOIN public.financial_gl_entries e ON e.id=l.entry_id WHERE e.tenant_id=tenant)) INTO wallet_after;
 IF wallet_replay.replayed IS DISTINCT FROM true OR wallet_replay.payment_id IS DISTINCT FROM wallet_refund.payment_id
 OR (replay->>'alreadyPosted')::boolean IS DISTINCT FROM true OR (replay->>'entryId')::bigint IS DISTINCT FROM wallet_entry
 OR wallet_before IS DISTINCT FROM wallet_after THEN RAISE EXCEPTION 'CB_A_WALLET_REFUND_REPLAY'; END IF;
 report:=public.powerhub_financial_gl_subledger_reconciliation(tenant,site,period_key);
 IF (report->'securityDepositAccounting'->>'ledgerNet')::numeric IS DISTINCT FROM 0::numeric
 OR (report->'securityDepositAccounting'->>'glLiabilityNet')::numeric IS DISTINCT FROM 0::numeric
 OR (report->'securityDepositAccounting'->>'candidateNumericallyMatched')::boolean IS DISTINCT FROM true
 OR NOT EXISTS(SELECT 1 FROM jsonb_array_elements(report->'checks') c WHERE c->>'code'='1020'
    AND (c->>'glBalance')::numeric=0 AND (c->>'subledgerBalance')::numeric=0 AND c->>'status'='MATCHED')
 OR NOT EXISTS(SELECT 1 FROM jsonb_array_elements(report->'checks') c WHERE c->>'code'='1010'
    AND (c->>'glBalance')::numeric=110 AND (c->>'subledgerBalance')::numeric=110 AND c->>'status'='MATCHED')
 OR report->>'accountingCertification' IS DISTINCT FROM 'NOT_CERTIFIED'
 THEN RAISE EXCEPTION 'CB_A_WALLET_FINAL_RECONCILIATION'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-wallet-direction',0) WHERE id=wallet_receipt.payment_id)
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-wallet-direction',0) WHERE id=wallet_refund.payment_id)
 THEN RAISE EXCEPTION 'CB_A_WALLET_PAYMENT_COMPLETION_DIRECTION'; END IF;
 RAISE NOTICE 'PR359_CBA_WALLET_DEPOSIT_FULL_LIFECYCLE_PASS receipt=45 refund=45 wallet=0 liability=0 cash=110; exact replay; NOT_CERTIFIED';
 -- A1/A2: source-specific correction is a distinct operation, not an ordinary
 -- refund or a generic inverse journal. Verify the existing read-only contract
 -- against every real deposit entry produced above.
 SELECT count(*) INTO correction_count FROM public.financial_gl_entries e
 WHERE e.tenant_id=tenant AND e.site_id=site AND e.period=period_key
   AND e.accounting_policy_version IN (
    'subscriber-refundable-deposit-receipt-candidate-v1',
    'subscriber-refundable-deposit-refund-candidate-v1',
    'subscriber-refundable-deposit-application-candidate-v1');
 correction_report:=public.powerhub_financial_gl_correction_readiness(tenant,site,period_key,50,NULL);
 IF correction_count<3 OR correction_report->>'accountingCertification' IS DISTINCT FROM 'NOT_CERTIFIED'
 OR (correction_report->>'glOnlyReversalAllowed')::boolean IS DISTINCT FROM false
 OR (correction_report->>'isFinalFinancialAcceptance')::boolean IS DISTINCT FROM false
 OR (correction_report->>'hasMore')::boolean IS DISTINCT FROM false
 OR (SELECT count(*) FROM jsonb_array_elements(correction_report->'items') item
    JOIN public.financial_gl_entries e ON e.id=(item->>'entryId')::bigint
    WHERE e.tenant_id=tenant AND e.site_id=site AND e.period=period_key
    AND e.accounting_policy_version IN (
     'subscriber-refundable-deposit-receipt-candidate-v1',
     'subscriber-refundable-deposit-refund-candidate-v1',
     'subscriber-refundable-deposit-application-candidate-v1')
    AND item->>'status'='REQUIRES_SOURCE_SPECIFIC_CORRECTION'
    AND (item->>'canReverseGLDirectly')::boolean=false
    AND (item->>'canPrepareAccrualSourceReversal')::boolean=false
    AND item->>'accountingCertification'='NOT_CERTIFIED')<>correction_count
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_CORRECTION_READINESS_MISMATCH %',correction_report; END IF;
 -- All three kinds must identify their actual operational source while
 -- preserving the no-execution gate. The fully refunded wallet receipt
 -- must expose its dependent allocation, not look like an unused receipt.
 IF (SELECT count(*) FROM jsonb_array_elements(correction_report->'items') item
    JOIN public.financial_gl_entries e ON e.id=(item->>'entryId')::bigint
    WHERE e.tenant_id=tenant AND e.site_id=site AND e.period=period_key
    AND item->'depositCorrection'->>'kind'=CASE e.accounting_policy_version
      WHEN 'subscriber-refundable-deposit-receipt-candidate-v1' THEN 'RECEIPT'
      WHEN 'subscriber-refundable-deposit-refund-candidate-v1' THEN 'REFUND'
      WHEN 'subscriber-refundable-deposit-application-candidate-v1' THEN 'APPLICATION' END
    AND (item->'depositCorrection'->>'sourceAmount')::numeric>0
    AND (item->'depositCorrection'->>'requiresOperationalCorrection')::boolean=true
    AND (item->'depositCorrection'->>'executionAuthorized')::boolean=false)<>correction_count
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_CORRECTION_SOURCE_CLASSIFICATION'; END IF;
 IF NOT EXISTS(SELECT 1 FROM jsonb_array_elements(correction_report->'items') item
   WHERE item->>'sourceType'='payment' AND item->>'sourceId'=wallet_receipt.payment_id::text
   AND item->'depositCorrection'->>'kind'='RECEIPT'
   AND (item->'depositCorrection'->>'dependentAllocationCount')::bigint=1
   AND (item->'depositCorrection'->>'dependentAllocationAmount')::numeric=45)
 OR NOT EXISTS(SELECT 1 FROM jsonb_array_elements(correction_report->'items') item
   WHERE item->>'sourceType'='payment' AND item->>'sourceId'=wallet_refund.payment_id::text
   AND item->'depositCorrection'->>'kind'='REFUND'
   AND (item->'depositCorrection'->>'allocationCount')::bigint=1)
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_CORRECTION_SOURCE_DEPENDENCIES'; END IF;
 SELECT array_agg((item->>'entryId')::bigint ORDER BY ord) INTO correction_expected
 FROM jsonb_array_elements(correction_report->'items') WITH ORDINALITY AS x(item,ord);
 LOOP
  correction_round:=correction_round+1;
  IF correction_round>50 THEN RAISE EXCEPTION 'CB_A_CORRECTION_PAGE_LOOP'; END IF;
  correction_page:=public.powerhub_financial_gl_correction_readiness(tenant,site,period_key,3,correction_cursor);
  SELECT coalesce(array_agg((item->>'entryId')::bigint ORDER BY ord),'{}'::bigint[]) INTO correction_page_ids
  FROM jsonb_array_elements(correction_page->'items') WITH ORDINALITY AS x(item,ord);
  IF cardinality(correction_page_ids)>3 OR correction_ids && correction_page_ids
    OR EXISTS(SELECT 1 FROM jsonb_array_elements(correction_page->'items') item
      WHERE (item->>'canReverseGLDirectly')::boolean IS DISTINCT FROM false
        OR item->>'accountingCertification' IS DISTINCT FROM 'NOT_CERTIFIED')
  THEN RAISE EXCEPTION 'CB_A_CORRECTION_PAGE_IDENTITY'; END IF;
  correction_ids:=correction_ids||correction_page_ids;
  EXIT WHEN (correction_page->>'hasMore')::boolean=false;
  IF cardinality(correction_page_ids)=0 OR (correction_page->>'nextBeforeEntryId')::bigint
    IS DISTINCT FROM correction_page_ids[cardinality(correction_page_ids)]
  THEN RAISE EXCEPTION 'CB_A_CORRECTION_PAGE_CURSOR'; END IF;
  correction_cursor:=(correction_page->>'nextBeforeEntryId')::bigint;
 END LOOP;
 IF correction_ids IS DISTINCT FROM correction_expected THEN RAISE EXCEPTION 'CB_A_CORRECTION_PAGE_COVERAGE'; END IF;
 RAISE NOTICE 'PR359_CBA_DEPOSIT_CORRECTION_SOURCE_EVIDENCE_PAGE_PASS; three source kinds; complete cursor coverage; no execution authority';
 SELECT jsonb_build_array(
  (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.financial_gl_lines l JOIN public.financial_gl_entries e ON e.id=l.entry_id WHERE e.tenant_id=tenant)) INTO wallet_after;
 IF wallet_before IS DISTINCT FROM wallet_after THEN RAISE EXCEPTION 'CB_A_DEPOSIT_CORRECTION_READINESS_MUTATED_SOURCE'; END IF;
 RAISE NOTICE 'PR359_CBA_DEPOSIT_CORRECTION_READINESS_PASS entries=%; source-specific correction required; no generic GL reversal; NOT_CERTIFIED',correction_count;
END $deposit_gl_acceptance$;
-- Isolated new receipt; the original lifecycle fixture remains unchanged.
DO $deposit_compensation$
DECLARE tenant bigint; site bigint; maker bigint; checker bigint; cash_account bigint;
 sub record; rec record; op uuid:=gen_random_uuid(); posted jsonb; requested jsonb; approved jsonb; replay jsonb;
 original_entry bigint; refund_id bigint; refund_entry bigint; before_rows jsonb; after_rows jsonb; report jsonb; rejected boolean;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role' THEN RAISE EXCEPTION 'disposable correction only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-a2-deposit-gl-fixture';
 SELECT id INTO STRICT maker FROM public.users WHERE email='cba-a2-receipt@example.invalid';
 SELECT id INTO STRICT checker FROM public.users WHERE email='cba-a2-gl-reviewer@example.invalid';
 SELECT id INTO STRICT cash_account FROM public.company_accounts WHERE tenant_id=tenant AND name='CB-A deposit GL cash';
 SELECT * INTO STRICT sub FROM public.powerhub_create_subscriber(tenant,site,maker,
  'CB-A unused deposit correction','0000000925',NULL,NULL,'residential',gen_random_uuid(),9999);
 SELECT * INTO STRICT rec FROM public.powerhub_record_security_deposit_receipt(tenant,site,maker,sub.subscriber_id,
  'CBA-DC-ORIG-'||op::text,35,cash_account,'cash',NULL,gen_random_uuid());
 posted:=public.powerhub_financial_gl_post_source(tenant,site,'payment',rec.payment_id,checker);
 original_entry:=(posted->>'entryId')::bigint;
 BEGIN
  PERFORM public.powerhub_cba_deposit_receipt_correction_request(tenant,site,rec.payment_id,maker,op,'Synthetic duplicate receipt compensation',NULL);
  RAISE EXCEPTION 'CB_A_UNDOCUMENTED_RECEIPT_COMPENSATION_ACCEPTED';
 EXCEPTION WHEN SQLSTATE '42501' THEN
  IF SQLERRM IS DISTINCT FROM 'CBA_DEPOSIT_CORRECTION_REQUEST_DENIED' THEN RAISE; END IF;
 END;
 requested:=public.powerhub_cba_deposit_receipt_correction_request(tenant,site,rec.payment_id,maker,op,'Synthetic duplicate receipt compensation','CB-A-REFUND-DOC-001');
 IF requested->>'status' IS DISTINCT FROM 'pending_review' OR (requested->>'replayed')::boolean IS DISTINCT FROM false
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_COMPENSATION_REQUEST'; END IF;
 replay:=public.powerhub_cba_deposit_receipt_correction_request(tenant,site,rec.payment_id,maker,op,'Synthetic duplicate receipt compensation','CB-A-REFUND-DOC-001');
 IF (replay->>'replayed')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'CB_A_DEPOSIT_COMPENSATION_REQUEST_REPLAY'; END IF;
 BEGIN
  PERFORM public.powerhub_cba_deposit_receipt_correction_request(tenant,site,rec.payment_id,maker,op,'Synthetic duplicate receipt compensation','CB-A-REFUND-DOC-CHANGED');
  RAISE EXCEPTION 'CB_A_DEPOSIT_COMPENSATION_DOCUMENT_REWRITE_ACCEPTED';
 EXCEPTION WHEN SQLSTATE '23505' THEN
  IF SQLERRM IS DISTINCT FROM 'CBA_DEPOSIT_CORRECTION_REQUEST_CONFLICT' THEN RAISE; END IF;
 END;
 RAISE NOTICE 'PR359_CBA_RECEIPT_COMPENSATION_DOCUMENT_REFERENCE_PASS';
 rejected:=false;
 BEGIN
  PERFORM public.powerhub_cba_deposit_receipt_correction_approve(tenant,site,op,maker);
 EXCEPTION WHEN SQLSTATE '22023' THEN
  IF SQLERRM='CBA_DEPOSIT_CORRECTION_SELF_APPROVAL' THEN rejected:=true; ELSE RAISE; END IF;
 END;
 IF NOT rejected THEN RAISE EXCEPTION 'CB_A_DEPOSIT_COMPENSATION_SELF_APPROVAL'; END IF;
 approved:=public.powerhub_cba_deposit_receipt_correction_approve(tenant,site,op,checker);
 refund_id:=(approved->>'refundPaymentId')::bigint; refund_entry:=(approved->>'refundGLEntryId')::bigint;
 IF approved->>'status' IS DISTINCT FROM 'compensated' OR (approved->>'replayed')::boolean IS DISTINCT FROM false
 OR approved->>'accountingCertification' IS DISTINCT FROM 'NOT_CERTIFIED'
 OR (SELECT count(*) FROM public.financial_deposit_receipt_corrections_cba c WHERE c.operation_id=op AND c.requested_by=maker AND c.approved_by=checker
     AND c.original_gl_id=original_entry AND c.refund_gl_id=refund_entry AND c.refund_payment_id=refund_id)<>1
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_events_v2 e WHERE e.payment_id=refund_id)
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_targets_v2 t WHERE t.payment_id=refund_id)
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_COMPENSATION_RESULT'; END IF;
 SELECT jsonb_build_array(
  (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.financial_gl_lines l JOIN public.financial_gl_entries e ON e.id=l.entry_id WHERE e.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(c) ORDER BY c.operation_id) FROM public.financial_deposit_receipt_corrections_cba c WHERE c.tenant_id=tenant)) INTO before_rows;
 replay:=public.powerhub_cba_deposit_receipt_correction_approve(tenant,site,op,checker);
 SELECT jsonb_build_array(
  (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.financial_gl_lines l JOIN public.financial_gl_entries e ON e.id=l.entry_id WHERE e.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(c) ORDER BY c.operation_id) FROM public.financial_deposit_receipt_corrections_cba c WHERE c.tenant_id=tenant)) INTO after_rows;
 IF (replay->>'replayed')::boolean IS DISTINCT FROM true OR (replay->>'refundPaymentId')::bigint IS DISTINCT FROM refund_id
 OR (replay->>'refundGLEntryId')::bigint IS DISTINCT FROM refund_entry OR before_rows IS DISTINCT FROM after_rows
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_COMPENSATION_REPLAY_MUTATED'; END IF;
 report:=public.powerhub_financial_gl_subledger_reconciliation(tenant,site,to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM'));
 IF (report->'securityDepositAccounting'->>'candidateNumericallyMatched')::boolean IS DISTINCT FROM true
 OR (report->'securityDepositAccounting'->>'ledgerNet')::numeric IS DISTINCT FROM 0::numeric
 OR (report->'securityDepositAccounting'->>'glLiabilityNet')::numeric IS DISTINCT FROM 0::numeric
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_COMPENSATION_RECONCILIATION'; END IF;
 -- A compensated source cannot be reused under a different correction intent.
 rejected:=false;
 BEGIN
  PERFORM public.powerhub_cba_deposit_receipt_correction_request(tenant,site,rec.payment_id,maker,gen_random_uuid(),'Second correction of same receipt','CB-A-REFUND-DOC-002');
 EXCEPTION WHEN SQLSTATE '23505' THEN
  IF SQLERRM='CBA_DEPOSIT_CORRECTION_REQUEST_CONFLICT' THEN rejected:=true; ELSE RAISE; END IF;
 END;
 IF NOT rejected THEN RAISE EXCEPTION 'CB_A_DEPOSIT_DUPLICATE_CORRECTION_ACCEPTED'; END IF;
 RAISE NOTICE 'PR359_CBA_UNUSED_RECEIPT_COMPENSATION_PASS; maker/checker; atomic source and GL; exact replay; no outbound payment event; NOT_CERTIFIED';
END $deposit_compensation$;
-- A new unused receipt may be compensated even when earlier receipt lots are
-- fully exhausted. A competing available receipt must block approval.
DO $deposit_history_compensation$
DECLARE tenant bigint; site bigint; maker bigint; checker bigint; account bigint; subscriber bigint;
 op uuid:=gen_random_uuid(); rec record; extra record; post jsonb; outcome jsonb; rejected boolean:=false;
 before_rows jsonb; after_rows jsonb;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-a2-deposit-gl-fixture';
 SELECT id INTO STRICT maker FROM public.users WHERE email='cba-a2-receipt@example.invalid';
 SELECT id INTO STRICT checker FROM public.users WHERE email='cba-a2-gl-reviewer@example.invalid';
 SELECT id INTO STRICT account FROM public.company_accounts WHERE tenant_id=tenant AND name='CB-A deposit GL cash';
 SELECT id INTO STRICT subscriber FROM public.subscribers WHERE tenant_id=tenant AND site_id=site AND phone='0000000925';
 SELECT * INTO STRICT rec FROM public.powerhub_record_security_deposit_receipt(
  tenant,site,maker,subscriber,'CBA-HISTORY-'||op::text,20,account,'cash',NULL,gen_random_uuid());
 post:=public.powerhub_financial_gl_post_source(tenant,site,'payment',rec.payment_id,checker);
 PERFORM public.powerhub_cba_deposit_receipt_correction_request(tenant,site,rec.payment_id,maker,op,'New duplicate receipt after settled history','CB-A-REFUND-DOC-003');
 SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) INTO before_rows FROM public.subscriber_balance_ledger l
 WHERE l.tenant_id=tenant AND l.site_id=site AND l.subscriber_id=subscriber;
 BEGIN
  SELECT * INTO STRICT extra FROM public.powerhub_record_security_deposit_receipt(
   tenant,site,maker,subscriber,'CBA-COMPETING-'||op::text,5,account,'cash',NULL,gen_random_uuid());
  BEGIN
   PERFORM public.powerhub_cba_deposit_receipt_correction_approve(tenant,site,op,checker);
  EXCEPTION WHEN SQLSTATE '22023' THEN
   IF SQLERRM='CBA_DEPOSIT_CORRECTION_REQUIRES_UNUSED_SINGLE_RECEIPT' THEN rejected:=true; ELSE RAISE; END IF;
  END;
  IF NOT rejected OR EXISTS(SELECT 1 FROM public.financial_deposit_receipt_corrections_cba c WHERE c.operation_id=op AND c.approved_by IS NOT NULL)
  THEN RAISE EXCEPTION 'CB_A_COMPETING_RECEIPT_NOT_BLOCKED'; END IF;
  RAISE EXCEPTION 'CB_A_COMPETING_FIXTURE_ROLLBACK' USING ERRCODE='P0002';
 EXCEPTION WHEN SQLSTATE 'P0002' THEN
  IF SQLERRM IS DISTINCT FROM 'CB_A_COMPETING_FIXTURE_ROLLBACK' THEN RAISE; END IF;
 END;
 SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) INTO after_rows FROM public.subscriber_balance_ledger l
 WHERE l.tenant_id=tenant AND l.site_id=site AND l.subscriber_id=subscriber;
 IF before_rows IS DISTINCT FROM after_rows THEN RAISE EXCEPTION 'CB_A_COMPETING_RECEIPT_ROLLBACK'; END IF;
 outcome:=public.powerhub_cba_deposit_receipt_correction_approve(tenant,site,op,checker);
 IF outcome->>'status' IS DISTINCT FROM 'compensated'
 OR (SELECT coalesce(sum(CASE l.direction WHEN 'credit' THEN l.amount ELSE -l.amount END),0)
    FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant AND l.site_id=site
      AND l.subscriber_id=subscriber AND l.balance_type='security_deposit')<>0
 OR EXISTS(SELECT 1 FROM jsonb_array_elements(before_rows) j
   WHERE NOT EXISTS(SELECT 1 FROM public.subscriber_balance_ledger l WHERE l.id=(j->>'id')::bigint AND to_jsonb(l)=j))
 THEN RAISE EXCEPTION 'CB_A_HISTORICAL_RECEIPT_COMPENSATION'; END IF;
 RAISE NOTICE 'PR359_CBA_SETTLED_HISTORY_COMPENSATION_PASS; competing receipt blocked; old rows preserved; exact balance';
END $deposit_history_compensation$;
-- A recovered payout is a new incoming receipt, backed by an independently
-- attested reference. Test the existing wallet lifecycle without dispatch.
DO $deposit_refund_recovery$
DECLARE tenant bigint; site bigint; maker bigint; checker bigint; original_refund bigint;
 op uuid:=gen_random_uuid(); reference text:='CBA-RECOVERY-'||gen_random_uuid()::text;
 requested jsonb; approved jsonb; replay jsonb; receipt_id bigint; gl_id bigint; report jsonb;
 before_rows jsonb; after_rows jsonb; rejected boolean;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role' THEN RAISE EXCEPTION 'disposable recovery only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-a2-deposit-gl-fixture';
 SELECT id INTO STRICT maker FROM public.users WHERE email='cba-a2-receipt@example.invalid';
 SELECT id INTO STRICT checker FROM public.users WHERE email='cba-a2-gl-reviewer@example.invalid';
 SELECT p.id INTO STRICT original_refund FROM public.payments p
 WHERE p.tenant_id=tenant AND p.site_id=site AND p.payment_purpose='security_deposit_refund'
   AND p.payment_method='jawwal_pay' AND p.amount=45;
 requested:=public.powerhub_cba_deposit_refund_recovery_request(tenant,site,original_refund,maker,op,
  'Synthetic confirmed return of erroneous payout',reference);
 IF requested->>'status' IS DISTINCT FROM 'pending_review' OR (requested->>'replayed')::boolean IS DISTINCT FROM false
 THEN RAISE EXCEPTION 'CB_A_REFUND_RECOVERY_REQUEST'; END IF;
 rejected:=false;
 BEGIN
  PERFORM public.powerhub_cba_deposit_refund_recovery_approve(tenant,site,op,maker);
 EXCEPTION WHEN SQLSTATE '22023' THEN
  IF SQLERRM='CBA_REFUND_RECOVERY_SELF_APPROVAL' THEN rejected:=true; ELSE RAISE; END IF;
 END;
 IF NOT rejected THEN RAISE EXCEPTION 'CB_A_REFUND_RECOVERY_SELF_APPROVAL'; END IF;
 approved:=public.powerhub_cba_deposit_refund_recovery_approve(tenant,site,op,checker);
 receipt_id:=(approved->>'recoveryPaymentId')::bigint; gl_id:=(approved->>'recoveryGLEntryId')::bigint;
 IF approved->>'status' IS DISTINCT FROM 'recovered' OR (approved->>'replayed')::boolean IS DISTINCT FROM false
 OR approved->>'accountingCertification' IS DISTINCT FROM 'NOT_CERTIFIED'
 OR receipt_id IS NULL OR receipt_id=original_refund OR gl_id IS NULL
 OR (SELECT count(*) FROM public.financial_deposit_refund_recoveries_cba c WHERE c.operation_id=op
    AND c.refund_payment_id=original_refund AND c.recovery_payment_id=receipt_id AND c.recovery_gl_id=gl_id
    AND c.requested_by=maker AND c.approved_by=checker)<>1
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_events_v2 e WHERE e.payment_id=original_refund)
 OR (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 e WHERE e.payment_id=receipt_id)<>1
 THEN RAISE EXCEPTION 'CB_A_REFUND_RECOVERY_RESULT'; END IF;
 SELECT jsonb_build_array(
  (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.financial_gl_lines l JOIN public.financial_gl_entries e ON e.id=l.entry_id WHERE e.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(c) ORDER BY c.operation_id) FROM public.financial_deposit_refund_recoveries_cba c WHERE c.tenant_id=tenant)) INTO before_rows;
 replay:=public.powerhub_cba_deposit_refund_recovery_approve(tenant,site,op,checker);
 SELECT jsonb_build_array(
  (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.financial_gl_lines l JOIN public.financial_gl_entries e ON e.id=l.entry_id WHERE e.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(c) ORDER BY c.operation_id) FROM public.financial_deposit_refund_recoveries_cba c WHERE c.tenant_id=tenant)) INTO after_rows;
 IF (replay->>'replayed')::boolean IS DISTINCT FROM true OR (replay->>'recoveryPaymentId')::bigint IS DISTINCT FROM receipt_id
 OR (replay->>'recoveryGLEntryId')::bigint IS DISTINCT FROM gl_id OR before_rows IS DISTINCT FROM after_rows
 THEN RAISE EXCEPTION 'CB_A_REFUND_RECOVERY_REPLAY_MUTATED'; END IF;
 report:=public.powerhub_financial_gl_subledger_reconciliation(tenant,site,to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM'));
 IF (report->'securityDepositAccounting'->>'candidateNumericallyMatched')::boolean IS DISTINCT FROM true
 OR (report->'securityDepositAccounting'->>'ledgerNet')::numeric IS DISTINCT FROM 45::numeric
 OR (report->'securityDepositAccounting'->>'glLiabilityNet')::numeric IS DISTINCT FROM 45::numeric
 THEN RAISE EXCEPTION 'CB_A_REFUND_RECOVERY_RECONCILIATION'; END IF;
 rejected:=false;
 BEGIN
  PERFORM public.powerhub_cba_deposit_refund_recovery_request(tenant,site,original_refund,maker,gen_random_uuid(),
   'Duplicate recovery of original payout','CBA-RECOVERY-'||gen_random_uuid()::text);
 EXCEPTION WHEN SQLSTATE '23505' THEN
  IF SQLERRM='CBA_REFUND_RECOVERY_REQUEST_CONFLICT' THEN rejected:=true; ELSE RAISE; END IF;
 END;
 IF NOT rejected THEN RAISE EXCEPTION 'CB_A_DUPLICATE_REFUND_RECOVERY_ACCEPTED'; END IF;
 -- The actual recovered receipt remains discoverable after an exact replay.
 -- The historical outgoing payout must never enter the incoming page.
 IF (SELECT count(*) FROM public.powerhub_message_automations a
    CROSS JOIN LATERAL public.powerhub_payment_completion_page_v2(tenant,site,a.id,'cba-recovery-reconcile',0) p
    WHERE a.tenant_id=tenant AND a.site_id=site AND a.name='CB-A deposit receipt messaging' AND p.id=receipt_id)<>1
 OR EXISTS(SELECT 1 FROM public.powerhub_message_automations a
    CROSS JOIN LATERAL public.powerhub_payment_completion_page_v2(tenant,site,a.id,'cba-recovery-reconcile',0) p
    WHERE a.tenant_id=tenant AND a.site_id=site AND a.name='CB-A deposit receipt messaging' AND p.id=original_refund)
 THEN RAISE EXCEPTION 'CB_A_RECOVERY_INCOMING_PAGE_MISMATCH'; END IF;
 -- Exercise the actual queue writer for the recovered incoming payment.
 DECLARE
  automation bigint; template bigint; actor bigint; subscriber bigint; phone text;
  occurrence text:='cba-recovery-queue'; attempt uuid:=gen_random_uuid(); v_operation_key text; page jsonb;
 BEGIN
  SELECT a.id,a.template_id INTO STRICT automation,template FROM public.powerhub_message_automations a
   WHERE a.tenant_id=tenant AND a.site_id=site AND a.name='CB-A deposit receipt messaging';
  SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-queue@example.invalid';
  SELECT p.subscriber_id,s.phone INTO STRICT subscriber,phone FROM public.payments p JOIN public.subscribers s ON s.id=p.subscriber_id
   WHERE p.id=receipt_id AND p.tenant_id=tenant AND p.site_id=site AND s.tenant_id=tenant AND s.site_id=site;
  v_operation_key:=format('automation:%s:payment:%s',automation,receipt_id);
  page:=jsonb_build_array(jsonb_build_object('subscriber_id',subscriber,'payment_id',receipt_id,
   'operation_key',v_operation_key,'event_type','payment_received','template_id',template,'recipient',phone,
   'scheduled_at',now(),'payload',jsonb_build_object('operationKey',v_operation_key,'automationId',automation,
   'occurrenceKey',occurrence,'renderedText','Disposable recovered receipt')));
  IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,occurrence,attempt) IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'CB_A_RECOVERY_QUEUE_CLAIM'; END IF;
  PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,occurrence,attempt,actor,page);
  PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,occurrence,attempt,actor,page);
  IF (SELECT count(*) FROM public.notification_messages m WHERE m.tenant_id=tenant AND m.automation_id=automation
     AND m.payment_id=receipt_id AND m.status='pending' AND m.operation_key=v_operation_key)<>1
   OR EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.tenant_id=tenant AND m.automation_id=automation AND m.payment_id=original_refund)
   OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-recovery-next',0) p WHERE p.id=receipt_id)
  THEN RAISE EXCEPTION 'CB_A_RECOVERY_QUEUE_RECONCILIATION'; END IF;
  PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,occurrence,attempt,'completed',1,1,0,0,NULL);
 END;
 RAISE NOTICE 'PR359_CBA_RECOVERY_QUEUE_EXACT_REPLAY_PASS; one pending receipt; no dispatch';
 RAISE NOTICE 'PR359_CBA_CORRECTION_DUPLICATE_INTENT_AND_INCOMING_PAGE_PASS; no dispatch';
 RAISE NOTICE 'PR359_CBA_REFUND_RECOVERY_PASS; wallet=45; source and GL; exact replay; new actual incoming event; no dispatch; NOT_CERTIFIED';
END $deposit_refund_recovery$;
DO $deposit_application_correction_intent$
DECLARE tenant bigint; site bigint; maker bigint; reviewer bigint; adjustment bigint; op uuid:=gen_random_uuid();
 requested jsonb; replay jsonb; preview jsonb; before_rows jsonb; after_rows jsonb; rejected boolean:=false;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role' THEN RAISE EXCEPTION 'disposable correction intent only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-a2-deposit-gl-fixture';
 SELECT id INTO STRICT maker FROM public.users WHERE email='cba-a2-receipt@example.invalid';
 SELECT id INTO STRICT reviewer FROM public.users WHERE email='cba-a2-gl-reviewer@example.invalid';
 SELECT b.id INTO STRICT adjustment FROM public.billing_adjustments b
 WHERE b.tenant_id=tenant AND b.site_id=site AND b.adjustment_type='security_deposit_applied' AND b.state='applied' AND b.amount=50;
 SELECT jsonb_build_array(
  (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(i) ORDER BY i.id) FROM public.invoices i WHERE i.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(b) ORDER BY b.id) FROM public.billing_adjustments b WHERE b.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant)) INTO before_rows;
 requested:=public.powerhub_cba_deposit_application_correction_request(tenant,site,adjustment,maker,op,'Synthetic application correction review');
 replay:=public.powerhub_cba_deposit_application_correction_request(tenant,site,adjustment,maker,op,'Synthetic application correction review');
 IF requested->>'status' IS DISTINCT FROM 'pending_review'
 OR (requested->>'replayed')::boolean IS DISTINCT FROM false
 OR (replay->>'replayed')::boolean IS DISTINCT FROM true
 OR (requested->>'executionAuthorized')::boolean IS DISTINCT FROM false
 OR (replay->>'executionAuthorized')::boolean IS DISTINCT FROM false
 OR (SELECT count(*) FROM public.financial_deposit_application_corrections_cba c
    WHERE c.operation_id=op AND c.tenant_id=tenant AND c.site_id=site AND c.adjustment_id=adjustment
      AND c.amount=50 AND c.requested_by=maker AND jsonb_array_length(c.source_snapshot->'lots')>=1)<>1
 THEN RAISE EXCEPTION 'CB_A_APPLICATION_CORRECTION_INTENT_RESULT'; END IF;
 BEGIN
  PERFORM public.powerhub_cba_deposit_application_correction_request(tenant,site,adjustment,maker,op,'Changed correction review reason');
 EXCEPTION WHEN SQLSTATE '23505' THEN
  IF SQLERRM='CBA_APPLICATION_CORRECTION_REQUEST_CONFLICT' THEN rejected:=true; ELSE RAISE; END IF;
 END;
 IF NOT rejected THEN RAISE EXCEPTION 'CB_A_APPLICATION_CORRECTION_CHANGED_INTENT'; END IF;
 preview:=public.powerhub_cba_deposit_application_correction_preview(tenant,site,op,reviewer);
 IF preview->>'status' IS DISTINCT FROM 'preview_only' OR (preview->>'executionAuthorized')::boolean IS DISTINCT FROM false
 OR (preview->>'invoiceCreditBefore')::numeric IS DISTINCT FROM 50::numeric
 OR (preview->>'invoiceCreditAfter')::numeric IS DISTINCT FROM 0::numeric
 OR (preview->>'receivableBefore')::numeric IS DISTINCT FROM 30::numeric
 OR (preview->>'receivableAfter')::numeric IS DISTINCT FROM 80::numeric
 OR (preview->>'depositBefore')::numeric IS DISTINCT FROM 0::numeric
 OR (preview->>'depositAfter')::numeric IS DISTINCT FROM 50::numeric
 OR (preview->>'cashDelta')::numeric IS DISTINCT FROM 0::numeric
 OR (preview->>'paymentDelta')::numeric IS DISTINCT FROM 0::numeric
 OR (preview->>'paymentCompletionEventDelta')::numeric IS DISTINCT FROM 0::numeric
 OR preview->'proposedLines' IS DISTINCT FROM '[{"code":"1200","side":"debit","amount":50},{"code":"2260","side":"credit","amount":50}]'::jsonb
 OR (SELECT sum((j->>'amount')::numeric) FROM jsonb_array_elements(preview->'lotRestorations') j) IS DISTINCT FROM 50::numeric
 THEN RAISE EXCEPTION 'CB_A_APPLICATION_CORRECTION_PREVIEW_MISMATCH'; END IF;
 rejected:=false;
 BEGIN
  PERFORM public.powerhub_cba_deposit_application_correction_preview(tenant,site,op,maker);
 EXCEPTION WHEN SQLSTATE '22023' THEN
  IF SQLERRM='CBA_APPLICATION_PREVIEW_SELF_REVIEW' THEN rejected:=true; ELSE RAISE; END IF;
 END;
 IF NOT rejected THEN RAISE EXCEPTION 'CB_A_APPLICATION_PREVIEW_SELF_REVIEW_ACCEPTED'; END IF;
 RAISE NOTICE 'PR359_CBA_APPLICATION_CORRECTION_PREVIEW_PASS; AR 30 to 80; deposit 0 to 50; cash and payments unchanged; execution pending';

 SELECT jsonb_build_array(
  (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(i) ORDER BY i.id) FROM public.invoices i WHERE i.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(b) ORDER BY b.id) FROM public.billing_adjustments b WHERE b.tenant_id=tenant),
  (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant)) INTO after_rows;
 IF before_rows IS DISTINCT FROM after_rows THEN RAISE EXCEPTION 'CB_A_APPLICATION_CORRECTION_INTENT_MUTATED_SOURCE'; END IF;
 RAISE NOTICE 'PR359_CBA_APPLICATION_CORRECTION_INTENT_PASS; source verified; immutable request replay; no financial mutation; execution pending';
END $deposit_application_correction_intent$;
RESET ROLE;
-- Exercise the restored-lot proof only in a rolled-back synthetic
-- subtransaction. No operational approval or financial mutation is retained.
DO $restored_lot_proof$
DECLARE c public.financial_deposit_application_corrections_cba%ROWTYPE;
 a public.subscriber_balance_ledger%ROWTYPE; r public.subscriber_balance_ledger%ROWTYPE;
 restored_at timestamptz:=clock_timestamp(); credit_id bigint; rejected boolean:=false; maker bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 THEN RAISE EXCEPTION 'disposable restoration proof only'; END IF;
 SELECT x.* INTO STRICT c FROM public.financial_deposit_application_corrections_cba x
 JOIN public.tenants t ON t.id=x.tenant_id WHERE t.slug='cba-a2-deposit-gl-fixture' AND x.amount=50;
 SELECT l.* INTO STRICT a FROM public.subscriber_balance_ledger l
 WHERE l.id=(c.source_snapshot->'lots'->0->'allocation'->>'id')::bigint;
 SELECT l.* INTO STRICT r FROM public.subscriber_balance_ledger l WHERE l.id=a.source_ledger_id;
 IF public.powerhub_cba_deposit_receipt_lot_balance(r.tenant_id,r.site_id,r.subscriber_id,r.id,'infinity'::timestamptz) IS DISTINCT FROM 0::numeric
 THEN RAISE EXCEPTION 'CB_A_RESTORED_LOT_INITIAL_BALANCE'; END IF;
 IF NOT has_table_privilege('service_role','public.financial_deposit_application_lot_restorations_cba','SELECT')
 OR NOT has_table_privilege('service_role','public.financial_deposit_application_lot_restorations_cba','INSERT')
 OR has_table_privilege('service_role','public.financial_deposit_application_lot_restorations_cba','UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
 THEN RAISE EXCEPTION 'CB_A_RESTORED_LOT_INITIAL_ACL'; END IF;
 BEGIN
  INSERT INTO public.financial_deposit_application_executions_cba(operation_id,approved_by,approved_at,period)
  SELECT c.operation_id,u.id,restored_at,to_char(restored_at AT TIME ZONE 'Asia/Gaza','YYYY-MM')
  FROM public.users u WHERE u.email='cba-a2-gl-reviewer@example.invalid';
  INSERT INTO public.subscriber_balance_ledger(tenant_id,site_id,subscriber_id,balance_type,entry_type,direction,amount,
   idempotency_key,created_by_user_id,metadata,created_at)
  VALUES(r.tenant_id,r.site_id,r.subscriber_id,'security_deposit','reversal','credit',a.amount,
   'cba-lot-restoration-proof:'||c.operation_id::text,c.requested_by,
   jsonb_build_object('correctionOperationId',c.operation_id,'allocationId',a.id,'receiptId',r.id),restored_at)
  RETURNING id INTO credit_id;
  INSERT INTO public.financial_deposit_application_lot_restorations_cba(allocation_id,receipt_id,correction_operation_id,tenant_id,site_id,
   subscriber_id,amount,restoration_ledger_id,created_at)
  VALUES(a.id,r.id,c.operation_id,r.tenant_id,r.site_id,r.subscriber_id,a.amount,credit_id,restored_at);
  IF public.powerhub_cba_deposit_receipt_lot_balance(r.tenant_id,r.site_id,r.subscriber_id,r.id,restored_at) IS DISTINCT FROM 0::numeric
   OR public.powerhub_cba_deposit_receipt_lot_balance(r.tenant_id,r.site_id,r.subscriber_id,r.id,restored_at+interval '1 second') IS DISTINCT FROM a.amount
  THEN RAISE EXCEPTION 'CB_A_RESTORED_LOT_CUTOFF_MISMATCH'; END IF;
  BEGIN
   UPDATE public.financial_deposit_application_lot_restorations_cba SET amount=amount+1 WHERE allocation_id=a.id;
   PERFORM public.powerhub_cba_deposit_receipt_lot_balance(r.tenant_id,r.site_id,r.subscriber_id,r.id,'infinity'::timestamptz);
  EXCEPTION WHEN SQLSTATE '23514' THEN
   IF SQLERRM='CBA_LOT_RESTORATION_INVALID' THEN rejected:=true; ELSE RAISE; END IF;
  END;
  IF NOT rejected THEN RAISE EXCEPTION 'CB_A_RESTORED_LOT_INVALID_AMOUNT_ACCEPTED'; END IF;
  RAISE EXCEPTION 'CB_A_RESTORATION_FIXTURE_ROLLBACK' USING ERRCODE='P0002';
 EXCEPTION WHEN SQLSTATE 'P0002' THEN
  IF SQLERRM IS DISTINCT FROM 'CB_A_RESTORATION_FIXTURE_ROLLBACK' THEN RAISE; END IF;
 END;
 IF EXISTS(SELECT 1 FROM public.financial_deposit_application_lot_restorations_cba)
 OR EXISTS(SELECT 1 FROM public.financial_deposit_application_executions_cba)
 OR EXISTS(SELECT 1 FROM public.subscriber_balance_ledger l WHERE l.idempotency_key='cba-lot-restoration-proof:'||c.operation_id::text)
 OR public.powerhub_cba_deposit_receipt_lot_balance(r.tenant_id,r.site_id,r.subscriber_id,r.id,'infinity'::timestamptz) IS DISTINCT FROM 0::numeric
 THEN RAISE EXCEPTION 'CB_A_RESTORED_LOT_ROLLBACK_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_RESTORED_LOT_CUTOFF_PROOF_PASS; no financial mutation retained; execution pending';
END $restored_lot_proof$;

-- Actual noncash correction using the service role, including a rolled-back
-- attempt, exact replay and reuse of the restored original receipt.
SET LOCAL ROLE service_role;
DO $application_reversal_execution$
DECLARE c public.financial_deposit_application_corrections_cba%ROWTYPE;
 checker bigint; subscriber bigint; account bigint; payment_count bigint; cash_count bigint;
 event_count bigint; queue_count bigint; old_gl bigint; before_rows jsonb; after_rows jsonb;
 result jsonb; replay jsonb; posted jsonb; report jsonb; integrity jsonb; coverage jsonb;
 v_entry bigint; applied record; adjustment bigint; op uuid:=gen_random_uuid(); rejected boolean:=false;
 second_op uuid:=gen_random_uuid(); second_result jsonb; second_gl bigint; second_original_gl bigint;
 period_key text:=to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM');
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role'
 THEN RAISE EXCEPTION 'disposable reversal only'; END IF;
 SELECT x.* INTO STRICT c FROM public.financial_deposit_application_corrections_cba x
 JOIN public.tenants t ON t.id=x.tenant_id WHERE t.slug='cba-a2-deposit-gl-fixture' AND x.amount=50;
 SELECT id INTO STRICT checker FROM public.users WHERE email='cba-a2-gl-reviewer@example.invalid';
 subscriber:=(c.source_snapshot->'invoice'->>'subscriber_id')::bigint;
 SELECT id INTO STRICT account FROM public.company_accounts WHERE tenant_id=c.tenant_id AND name='CB-A deposit GL cash';
 SELECT count(*) INTO payment_count FROM public.payments p WHERE p.tenant_id=c.tenant_id AND p.site_id=c.site_id;
 SELECT count(*) INTO cash_count FROM public.account_transactions p WHERE p.tenant_id=c.tenant_id AND p.site_id=c.site_id;
 SELECT count(*) INTO event_count FROM public.powerhub_payment_completion_events_v2 p WHERE p.tenant_id=c.tenant_id AND p.site_id=c.site_id;
 SELECT count(*) INTO queue_count FROM public.notification_messages p WHERE p.tenant_id=c.tenant_id;
 SELECT count(*) INTO old_gl FROM public.financial_gl_entries p WHERE p.tenant_id=c.tenant_id AND p.site_id=c.site_id;
 SELECT jsonb_build_array((SELECT to_jsonb(i) FROM public.invoices i WHERE i.id=c.invoice_id),
   (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=c.tenant_id AND l.subscriber_id=subscriber),
   (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.financial_gl_entries e WHERE e.tenant_id=c.tenant_id AND e.site_id=c.site_id)) INTO before_rows;
 BEGIN
  PERFORM public.powerhub_cba_deposit_application_correction_approve(c.tenant_id,c.site_id,c.operation_id,c.requested_by);
 EXCEPTION WHEN SQLSTATE '22023' THEN
  IF SQLERRM='CBA_APPLICATION_PREVIEW_SELF_REVIEW' THEN rejected:=true; ELSE RAISE; END IF;
 END;
 IF NOT rejected THEN RAISE EXCEPTION 'CB_A_APPLICATION_REVERSAL_SELF_APPROVAL'; END IF;
 BEGIN
  result:=public.powerhub_cba_deposit_application_correction_approve(c.tenant_id,c.site_id,c.operation_id,checker);
  IF result->>'status' IS DISTINCT FROM 'corrected' THEN RAISE EXCEPTION 'CB_A_APPLICATION_REVERSAL_FIRST_ATTEMPT'; END IF;
  RAISE EXCEPTION 'CB_A_APPLICATION_EXECUTION_ROLLBACK' USING ERRCODE='P0002';
 EXCEPTION WHEN SQLSTATE 'P0002' THEN
  IF SQLERRM IS DISTINCT FROM 'CB_A_APPLICATION_EXECUTION_ROLLBACK' THEN RAISE; END IF;
 END;
 SELECT jsonb_build_array((SELECT to_jsonb(i) FROM public.invoices i WHERE i.id=c.invoice_id),
   (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=c.tenant_id AND l.subscriber_id=subscriber),
   (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.financial_gl_entries e WHERE e.tenant_id=c.tenant_id AND e.site_id=c.site_id)) INTO after_rows;
 IF before_rows IS DISTINCT FROM after_rows
 OR EXISTS(SELECT 1 FROM public.financial_deposit_application_executions_cba x WHERE x.operation_id=c.operation_id)
 OR EXISTS(SELECT 1 FROM public.financial_deposit_application_lot_restorations_cba x WHERE x.correction_operation_id=c.operation_id)
 THEN RAISE EXCEPTION 'CB_A_APPLICATION_REVERSAL_ATOMIC_ROLLBACK'; END IF;
 result:=public.powerhub_cba_deposit_application_correction_approve(c.tenant_id,c.site_id,c.operation_id,checker);
 replay:=public.powerhub_cba_deposit_application_correction_approve(c.tenant_id,c.site_id,c.operation_id,checker);
 v_entry:=(result->>'glEntryId')::bigint;
 IF result->>'status' IS DISTINCT FROM 'corrected'
 OR (result->>'replayed')::boolean IS DISTINCT FROM false
 OR (replay->>'replayed')::boolean IS DISTINCT FROM true
 OR (replay->>'glEntryId')::bigint IS DISTINCT FROM v_entry
 OR NOT EXISTS(SELECT 1 FROM public.invoices i WHERE i.id=c.invoice_id AND i.credit_applied_amount=0 AND i.balance_due=80 AND i.paid_amount=0 AND i.status='issued')
 OR (SELECT q.security_deposit FROM public.powerhub_subscriber_balance_snapshot(c.tenant_id,c.site_id,subscriber) q) IS DISTINCT FROM 50::numeric
 OR (SELECT count(*) FROM public.financial_gl_entries e WHERE e.tenant_id=c.tenant_id AND e.site_id=c.site_id)<>old_gl+1
 OR public.powerhub_financial_gl_reversal_source_proof(c.tenant_id,c.site_id,c.original_gl_id,v_entry) IS DISTINCT FROM 'SOURCE_BACKED_REVERSAL_VALID'
 OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=v_entry AND l.amount=50
   AND ((l.account_code='1200' AND l.side='debit') OR (l.account_code='2260' AND l.side='credit')))<>2
 OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=v_entry)<>2
 THEN RAISE EXCEPTION 'CB_A_APPLICATION_REVERSAL_EXECUTION_MISMATCH'; END IF;
 posted:=public.powerhub_financial_gl_post_source(c.tenant_id,c.site_id,'deposit_application',c.adjustment_id,checker);
 IF (posted->>'alreadyPosted')::boolean IS DISTINCT FROM true OR (posted->>'entryId')::bigint IS DISTINCT FROM c.original_gl_id
 THEN RAISE EXCEPTION 'CB_A_APPLICATION_REVERSAL_ORIGINAL_REPLAY'; END IF;
 posted:=public.powerhub_financial_gl_post_source(c.tenant_id,c.site_id,'invoice',c.invoice_id,checker);
 IF (posted->>'alreadyPosted')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'CB_A_APPLICATION_REVERSAL_INVOICE_REPLAY'; END IF;
 report:=public.powerhub_financial_gl_subledger_reconciliation(c.tenant_id,c.site_id,period_key);
 integrity:=public.powerhub_financial_gl_source_integrity(c.tenant_id,c.site_id,period_key);
 coverage:=public.powerhub_financial_gl_source_coverage_raw(c.tenant_id,c.site_id,period_key);
 IF (report->'securityDepositAccounting'->>'candidateNumericallyMatched')::boolean IS DISTINCT FROM true
 OR (integrity->>'isClean')::boolean IS DISTINCT FROM true
 OR (coverage->'sources'->'depositApplicationReversals'->>'throughPeriod')::bigint IS DISTINCT FROM 1::bigint
 OR (coverage->'sources'->'depositApplicationReversals'->>'missingGL')::bigint IS DISTINCT FROM 0::bigint
 THEN RAISE EXCEPTION 'CB_A_APPLICATION_REVERSAL_REPORT_MISMATCH'; END IF;
 SELECT * INTO STRICT applied FROM public.powerhub_refund_subscriber_security_deposit(c.tenant_id,c.site_id,checker,subscriber,50,
   'CBA-REAPPLY-'||op::text,account,'cash',NULL,op,false);
 IF applied.replayed IS DISTINCT FROM false OR applied.payment_id IS NOT NULL
 OR applied.applied_to_invoices IS DISTINCT FROM 50::numeric OR applied.refunded_amount IS DISTINCT FROM 0::numeric
 OR applied.security_deposit_balance IS DISTINCT FROM 0::numeric OR applied.remaining_outstanding IS DISTINCT FROM 30::numeric
 THEN RAISE EXCEPTION 'CB_A_APPLICATION_REVERSAL_REUSE'; END IF;
 SELECT b.id INTO STRICT adjustment FROM public.billing_adjustments b WHERE b.tenant_id=c.tenant_id AND b.site_id=c.site_id AND b.invoice_id=c.invoice_id
  AND b.adjustment_type='security_deposit_applied' AND b.metadata->>'operationId'=op::text;
 posted:=public.powerhub_financial_gl_post_source(c.tenant_id,c.site_id,'deposit_application',adjustment,checker);
 replay:=public.powerhub_cba_deposit_application_correction_approve(c.tenant_id,c.site_id,c.operation_id,checker);
 report:=public.powerhub_financial_gl_subledger_reconciliation(c.tenant_id,c.site_id,period_key);
 integrity:=public.powerhub_financial_gl_source_integrity(c.tenant_id,c.site_id,period_key);
 IF posted->>'status' IS DISTINCT FROM 'posted' OR (replay->>'replayed')::boolean IS DISTINCT FROM true
 OR (replay->>'glEntryId')::bigint IS DISTINCT FROM v_entry
 OR (report->'securityDepositAccounting'->>'candidateNumericallyMatched')::boolean IS DISTINCT FROM true
 OR (integrity->>'isClean')::boolean IS DISTINCT FROM true
 OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=c.tenant_id AND p.site_id=c.site_id)<>payment_count
 OR (SELECT count(*) FROM public.account_transactions p WHERE p.tenant_id=c.tenant_id AND p.site_id=c.site_id)<>cash_count
 OR (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 p WHERE p.tenant_id=c.tenant_id AND p.site_id=c.site_id)<>event_count
 OR (SELECT count(*) FROM public.notification_messages p WHERE p.tenant_id=c.tenant_id)<>queue_count
 THEN RAISE EXCEPTION 'CB_A_APPLICATION_REVERSAL_REUSE_RECONCILIATION'; END IF;
 RAISE NOTICE 'PR359_CBA_APPLICATION_REVERSAL_EXECUTION_PASS; atomic rollback; AR 30 to 80; deposit 0 to 50; original GL preserved; restored lot reused; zero cash/payment/event/queue delta; NOT_CERTIFIED';
 -- Reverse the reapplication itself; earlier posted corrections must not
 -- artificially inflate the number of effective applications on this invoice.
 second_original_gl:=(posted->>'entryId')::bigint;
 second_result:=public.powerhub_cba_deposit_application_correction_request(c.tenant_id,c.site_id,adjustment,c.requested_by,second_op,'Synthetic correction of reapplied deposit');
 IF second_result->>'status' IS DISTINCT FROM 'pending_review' THEN RAISE EXCEPTION 'CB_A_SECOND_APPLICATION_REQUEST'; END IF;
 second_result:=public.powerhub_cba_deposit_application_correction_approve(c.tenant_id,c.site_id,second_op,checker);
 second_gl:=(second_result->>'glEntryId')::bigint;
 replay:=public.powerhub_cba_deposit_application_correction_approve(c.tenant_id,c.site_id,second_op,checker);
 report:=public.powerhub_financial_gl_subledger_reconciliation(c.tenant_id,c.site_id,period_key);
 integrity:=public.powerhub_financial_gl_source_integrity(c.tenant_id,c.site_id,period_key);
 coverage:=public.powerhub_financial_gl_source_coverage_raw(c.tenant_id,c.site_id,period_key);
 IF second_result->>'status' IS DISTINCT FROM 'corrected' OR second_gl IS NULL OR second_gl=v_entry
 OR (replay->>'glEntryId')::bigint IS DISTINCT FROM second_gl OR (replay->>'replayed')::boolean IS DISTINCT FROM true
 OR public.powerhub_financial_gl_reversal_source_proof(c.tenant_id,c.site_id,second_original_gl,second_gl) IS DISTINCT FROM 'SOURCE_BACKED_REVERSAL_VALID'
 OR public.powerhub_financial_gl_reversal_source_proof(c.tenant_id,c.site_id,c.original_gl_id,v_entry) IS DISTINCT FROM 'SOURCE_BACKED_REVERSAL_VALID'
 OR NOT EXISTS(SELECT 1 FROM public.invoices i WHERE i.id=c.invoice_id AND i.credit_applied_amount=0 AND i.balance_due=80 AND i.paid_amount=0)
 OR (SELECT q.security_deposit FROM public.powerhub_subscriber_balance_snapshot(c.tenant_id,c.site_id,subscriber) q) IS DISTINCT FROM 50::numeric
 OR (report->'securityDepositAccounting'->>'candidateNumericallyMatched')::boolean IS DISTINCT FROM true
 OR (integrity->>'isClean')::boolean IS DISTINCT FROM true
 OR (coverage->'sources'->'depositApplicationReversals'->>'throughPeriod')::bigint IS DISTINCT FROM 2::bigint
 OR (coverage->'sources'->'depositApplicationReversals'->>'missingGL')::bigint IS DISTINCT FROM 0::bigint
 OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=c.tenant_id AND p.site_id=c.site_id)<>payment_count
 OR (SELECT count(*) FROM public.account_transactions p WHERE p.tenant_id=c.tenant_id AND p.site_id=c.site_id)<>cash_count
 OR (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 p WHERE p.tenant_id=c.tenant_id AND p.site_id=c.site_id)<>event_count
 OR (SELECT count(*) FROM public.notification_messages p WHERE p.tenant_id=c.tenant_id)<>queue_count
 THEN RAISE EXCEPTION 'CB_A_SECOND_APPLICATION_REVERSAL_RECONCILIATION'; END IF;
 RAISE NOTICE 'PR359_CBA_SECOND_APPLICATION_REVERSAL_PASS; two distinct corrections; both original journals preserved; no cash or event delta';
END $application_reversal_execution$;
RESET ROLE;

-- A3: installed candidate correction functions are distinct from HTTP closure.
-- Check source call order in the installed catalog, not just the source fixture.
DO $correction_contracts$
DECLARE sig text; fn regprocedure; b text; a integer; z integer; x integer; y integer;
BEGIN
 FOREACH sig IN ARRAY ARRAY[
 'public.powerhub_cba_deposit_unused_receipt_source(bigint,bigint,bigint)',
 'public.powerhub_cba_deposit_receipt_correction_request(bigint,bigint,bigint,bigint,uuid,text,text)',
 'public.powerhub_cba_deposit_receipt_correction_approve(bigint,bigint,uuid,bigint)',
 'public.powerhub_cba_deposit_refund_recovery_request(bigint,bigint,bigint,bigint,uuid,text,text)',
 'public.powerhub_cba_deposit_refund_recovery_approve(bigint,bigint,uuid,bigint)',
 'public.powerhub_cba_deposit_application_correction_request(bigint,bigint,bigint,bigint,uuid,text)',
 'public.powerhub_cba_deposit_application_correction_preview(bigint,bigint,uuid,bigint)',
 'public.powerhub_cba_deposit_receipt_lot_balance(bigint,bigint,bigint,bigint,timestamptz)',
 'public.powerhub_cba_deposit_application_correction_approve(bigint,bigint,uuid,bigint)',
 'public.powerhub_cba_deposit_application_reversal_payload(bigint,bigint,bigint)',
 'public.powerhub_cba_deposit_receipt_lot_valid(bigint,bigint,bigint,bigint,timestamptz)'
 ] LOOP
  fn:=to_regprocedure(sig);
  IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_LOCAL_CORRECTION_MISSING: %',sig; END IF;
  IF NOT has_function_privilege('service_role',fn,'EXECUTE')
    OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
    OR EXISTS(SELECT 1 FROM pg_proc p WHERE p.oid=fn AND p.prosecdef)
  THEN RAISE EXCEPTION 'CB_A_LOCAL_CORRECTION_CONTRACT_DRIFT: %',sig; END IF;
 END LOOP;
 FOREACH sig IN ARRAY ARRAY[
 'public.powerhub_cba_deposit_receipt_correction_approve(bigint,bigint,uuid,bigint)',
 'public.powerhub_cba_deposit_refund_recovery_approve(bigint,bigint,uuid,bigint)'
 ] LOOP
  SELECT prosrc INTO STRICT b FROM pg_proc WHERE oid=to_regprocedure(sig);
  a:=strpos(b,'powerhub:accrual-period:');
  z:=strpos(b,'powerhub:gl-site:');
  x:=CASE WHEN sig LIKE '%receipt_correction%' THEN strpos(b,'powerhub:cba-deposit-correction:')
     ELSE strpos(b,'powerhub:cba-deposit-recovery:') END;
  y:=strpos(b,'FOR UPDATE;');
  IF a=0 OR z<=a OR x<=z OR y<=x THEN RAISE EXCEPTION 'CB_A_LOCAL_CORRECTION_LOCK_ORDER_DRIFT: %',sig; END IF;
  IF strpos(b,'public.powerhub_financial_gl_post_source(')=0
    OR (sig LIKE '%receipt_correction%' AND strpos(b,'public.powerhub_refund_subscriber_security_deposit(')=0)
    OR (sig LIKE '%refund_recovery%' AND strpos(b,'public.powerhub_record_security_deposit_receipt(')=0)
  THEN RAISE EXCEPTION 'CB_A_LOCAL_CORRECTION_WRITER_DRIFT: %',sig; END IF;
 END LOOP;
 -- Default privileges may grant service_role more than the explicit GRANT.
 -- Check effective permissions, including inheritance, on every new table.
 FOR sig IN SELECT unnest(ARRAY['financial_deposit_receipt_corrections_cba','financial_deposit_refund_recoveries_cba',
 'financial_deposit_application_corrections_cba','financial_deposit_application_lot_restorations_cba','financial_deposit_application_executions_cba']) LOOP
  IF NOT has_table_privilege('service_role','public.'||sig,'SELECT')
    OR has_table_privilege('service_role','public.'||sig,'DELETE,TRUNCATE,REFERENCES,TRIGGER')
    OR has_table_privilege('anon','public.'||sig,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
    OR has_table_privilege('authenticated','public.'||sig,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
    OR NOT EXISTS(SELECT 1 FROM pg_class q WHERE q.oid=to_regclass('public.'||sig) AND q.relrowsecurity)
  THEN RAISE EXCEPTION 'CB_A_CORRECTION_EFFECTIVE_ACL: %',sig; END IF;
  IF sig IN ('financial_deposit_application_lot_restorations_cba','financial_deposit_application_executions_cba','financial_deposit_application_corrections_cba') THEN
   IF NOT has_table_privilege('service_role','public.'||sig,'INSERT') OR has_table_privilege('service_role','public.'||sig,'UPDATE')
   THEN RAISE EXCEPTION 'CB_A_CORRECTION_INTENT_ACL'; END IF;
  ELSE
   IF NOT has_table_privilege('service_role','public.'||sig,'INSERT') OR NOT has_table_privilege('service_role','public.'||sig,'UPDATE')
   THEN RAISE EXCEPTION 'CB_A_CORRECTION_WRITER_ACL'; END IF;
  END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_CORRECTION_EFFECTIVE_ACL_PASS; five tables; least privilege';
 SELECT prosrc INTO STRICT b FROM pg_proc WHERE oid=to_regprocedure('public.powerhub_cba_deposit_application_correction_approve(bigint,bigint,uuid,bigint)');
 a:=strpos(b,'powerhub:accrual-period:'); z:=strpos(b,'powerhub:gl-site:'); x:=strpos(b,'powerhub:cba-application-correction:'); y:=strpos(b,'FOR UPDATE;');
 IF a=0 OR z<=a OR x<=z OR y<=x OR strpos(b,'public.powerhub_cba_deposit_application_correction_preview(')<=y
    OR strpos(b,'public.powerhub_financial_gl_post_source(')<=y
    OR strpos(b,'public.powerhub_financial_gl_subledger_reconciliation(')<=strpos(b,'public.powerhub_financial_gl_post_source(')
 THEN RAISE EXCEPTION 'CB_A_NONCASH_APPROVAL_LOCK_ORDER_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_LOCAL_CORRECTION_CATALOG_ORDER_PASS; contracts=11; approval paths=3; lexical order only; HTTP and global locks pending';
END $correction_contracts$;

-- Verify the installed bodies as well as the pinned historical call sites.
-- This is an observation on the composed schema, not global lock approval.
DO $internal_call_contract$
DECLARE body text;
BEGIN
 SELECT prosrc INTO STRICT body FROM pg_proc WHERE oid=
  'public.powerhub_create_subscriber_with_security_deposit(bigint,bigint,bigint,text,text,text,text,text,uuid,integer,numeric,timestamptz,text,text,boolean,uuid,uuid,text,numeric,bigint,text,text,text,uuid)'::regprocedure;
 IF strpos(body,'public.powerhub_record_security_deposit_receipt(')=0
 THEN RAISE EXCEPTION 'CB_A_INSTALLED_DEPOSIT_INTERNAL_CALL_MISSING'; END IF;
 SELECT prosrc INTO STRICT body FROM pg_proc WHERE oid=
  'public.powerhub_financial_gl_correction_readiness(bigint,bigint,text,integer,bigint)'::regprocedure;
 IF (length(body)-length(replace(body,'public.powerhub_financial_gl_reversal_source_proof(','')))/length('public.powerhub_financial_gl_reversal_source_proof(')<>2
 THEN RAISE EXCEPTION 'CB_A_INSTALLED_REVERSAL_INTERNAL_CALL_MISSING'; END IF;
 RAISE NOTICE 'PR359_CBA_INSTALLED_INTERNAL_SQL_CALLS_PASS contracts=2; no global caller approval';
END $internal_call_contract$;
ROLLBACK;
