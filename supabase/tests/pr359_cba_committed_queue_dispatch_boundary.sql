-- End-to-end local acceptance: previously committed payment -> canonical
-- automation queue -> shared SMS claim. No provider is configured or contacted.
BEGIN;
DO $guard$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_COMMITTED_QUEUE_DISPATCH_DISPOSABLE_ONLY'; END IF;
END $guard$;
-- The public HTTP payment-documentation bridge uses service-side calls.
-- The restored functions must not be executable directly by browser clients.
DO $public_payment_documentation_acl$
DECLARE r regprocedure;
BEGIN
 FOREACH r IN ARRAY ARRAY[
  'public.powerhub_get_public_payment_documentation_status(text)'::regprocedure,
  'public.powerhub_get_public_payment_documentation_context(text)'::regprocedure,
  'public.powerhub_get_public_payment_documentation_target(text)'::regprocedure,
  'public.powerhub_submit_public_payment_documentation(text,bigint,numeric,text,text,text,text,text,uuid)'::regprocedure
 ] LOOP
  IF NOT has_function_privilege('service_role',r,'EXECUTE')
     OR has_function_privilege('anon',r,'EXECUTE')
     OR has_function_privilege('authenticated',r,'EXECUTE')
     OR EXISTS (SELECT 1 FROM pg_proc p
       CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
       WHERE p.oid=r AND a.grantee=0 AND a.privilege_type='EXECUTE')
  THEN RAISE EXCEPTION 'CB_A_PUBLIC_PAYMENT_DOCUMENTATION_RPC_ACL_DRIFT: %',r; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_RESTORED_PUBLIC_PAYMENT_DOCUMENTATION_RPC_ACL_PASS exact_routes=4 hosted_verified=false';
END $public_payment_documentation_acl$;
SELECT id AS cba_preflight_tenant_id FROM public.tenants WHERE slug='cba-a2-vis-fixture' \gset
CREATE TEMP VIEW cba_a2_cutover_preflight AS
-- @CBA_PREFLIGHT_QUERY@
GRANT SELECT ON cba_a2_cutover_preflight TO service_role;
-- Exercise the persisted-drift diagnostic through a read-only projection.
-- Never alter the fenced message or disable its immutable producer guard.
CREATE TEMP TABLE cba_overdue_projection_keys(id bigint PRIMARY KEY);
-- The reminder/report block switches to service_role below. Its
-- synthetic selector and derived report exist only in this transaction.
GRANT SELECT, INSERT ON pg_temp.cba_overdue_projection_keys TO service_role;
CREATE TEMP VIEW cba_overdue_malformed_projection AS
SELECT m.id,m.tenant_id,m.automation_id,m.producer_attempt_id,m.provider_request_started_at,
 m.status,m.site_id,m.event_type,m.payment_id,m.subscriber_id,m.invoice_id,m.channel,
 m.operation_key,m.send_type,m.schedule_type,m.created_at,
 CASE WHEN k.id IS NULL THEN m.payload
      ELSE jsonb_set(m.payload,'{operationKey}',to_jsonb(m.operation_key||':wrong')) END AS payload
FROM public.notification_messages m LEFT JOIN pg_temp.cba_overdue_projection_keys k ON k.id=m.id;
CREATE TEMP VIEW cba_a2_cutover_projected_preflight AS
-- @CBA_PROJECTED_PREFLIGHT_QUERY@
GRANT SELECT ON pg_temp.cba_a2_cutover_projected_preflight TO service_role;

-- A JSON-only legacy receipt is not attributable to a trusted automation,
-- but the tenant-wide handoff must not discard evidence of its existence.
-- The candidate deliberately excludes the archived pre-V2 SMS queue.
-- This temporary empty fixture supplies only the unrelated COUNT(*) input.
CREATE TEMP TABLE cba_archived_sms_queue_count_fixture(id bigint);
CREATE TEMP VIEW cba_hosted_legacy_counts(report) AS
-- @CBA_HOSTED_LEGACY_COUNTS_QUERY@
CREATE TEMP TABLE cba_hosted_legacy_baseline AS
SELECT report::jsonb AS report FROM pg_temp.cba_hosted_legacy_counts;
SAVEPOINT json_only_receipt;
ALTER TABLE public.notification_messages DISABLE TRIGGER powerhub_guard_unified_automation_insert_cba;
INSERT INTO public.notification_messages(tenant_id,channel,event_type,recipient,status,
 send_type,schedule_type,template_id,payload)
SELECT m.tenant_id,m.channel,m.event_type,'0000000000','pending',m.send_type,m.schedule_type,m.template_id,
 jsonb_build_object('operationKey',m.operation_key,'renderedText','rollback-only legacy fixture')
FROM public.notification_messages m
WHERE m.tenant_id=:cba_preflight_tenant_id AND m.channel='sms' AND m.event_type='payment_received'
 AND m.producer_attempt_id IS NOT NULL
ORDER BY id LIMIT 1
RETURNING id AS json_only_receipt_id \gset
ALTER TABLE public.notification_messages ENABLE TRIGGER powerhub_guard_unified_automation_insert_cba;
DO $json_only$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM cba_a2_cutover_preflight WHERE automation_id IS NULL
   AND unfenced_messages=1 AND fenced_messages=0
   AND disposition='AUTOMATION_SCOPE_REQUIRES_RECONCILIATION' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_MISSED_JSON_ONLY_LEGACY_RECEIPT'; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_temp.cba_hosted_legacy_counts current_report
    CROSS JOIN pg_temp.cba_hosted_legacy_baseline original
    WHERE current_report.report::jsonb->>'format'='powerhub-cba-hosted-legacy-preflight-v2'
      AND (current_report.report::jsonb->>'jsonOnlyPaymentReceiptClaims')::int
        =(original.report->>'jsonOnlyPaymentReceiptClaims')::int+1
      AND (current_report.report::jsonb->>'automationMessages')::int
        =(original.report->>'automationMessages')::int+1
      AND current_report.report::jsonb->>'legacySmsRows'='0'
      AND (current_report.report::jsonb->>'cutoverAuthorized')::boolean IS FALSE)
 THEN RAISE EXCEPTION 'CB_A_HOSTED_INVENTORY_MISSED_JSON_ONLY_LEGACY_RECEIPT'; END IF;
END $json_only$;
UPDATE public.notification_messages
 SET payload=jsonb_set(payload,'{operationKey}',to_jsonb((payload->>'operationKey')||':unrelated'))
 WHERE id=:json_only_receipt_id AND tenant_id=:cba_preflight_tenant_id;
DO $nonmatching$
BEGIN
 IF EXISTS (SELECT 1 FROM cba_a2_cutover_preflight WHERE automation_id IS NULL)
 THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_FALSE_JSON_ONLY_LEGACY_CLAIM'; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_temp.cba_hosted_legacy_counts current_report
   CROSS JOIN pg_temp.cba_hosted_legacy_baseline original
   WHERE current_report.report::jsonb->'jsonOnlyPaymentReceiptClaims'=original.report->'jsonOnlyPaymentReceiptClaims'
     AND current_report.report::jsonb->'automationMessages'=original.report->'automationMessages')
 THEN RAISE EXCEPTION 'CB_A_HOSTED_INVENTORY_FALSE_JSON_ONLY_LEGACY_CLAIM'; END IF;
END $nonmatching$;
\echo PR359_CBA_HOSTED_LEGACY_COUNTS_JSON_ONLY_PASS exact_key_counted=true malformed_ignored=true no_provider_call=true

ROLLBACK TO SAVEPOINT json_only_receipt;
\echo PR359_CBA_RESTORED_PREFLIGHT_JSON_ONLY_LEGACY_RECEIPT_PASS exact_key_detected=true malformed_ignored=true isolated_rollback=true no_provider_call=true
SET LOCAL ROLE service_role;
DO $test$
DECLARE
 tenant_key bigint; site_key bigint; automation_key bigint; actor bigint;
 message record; current_message jsonb; expected_blocker text; blocked boolean;
 before_wallet jsonb; after_wallet jsonb; checked integer:=0;
BEGIN
 SELECT t.id,s.id,a.id INTO STRICT tenant_key,site_key,automation_key
 FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id
 WHERE t.slug='cba-a2-vis-fixture' AND a.name='CB-A automatic payment';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-baseline-author@example.invalid'
 AND platform_role='platform_admin' AND account_status='active';
 IF EXISTS(SELECT 1 FROM public.tenant_tweetsms_accounts a WHERE a.tenant_id=tenant_key)
 THEN RAISE EXCEPTION 'CB_A_COMMITTED_QUEUE_DISPATCH_PROVIDER_PRESENT'; END IF;
 SELECT to_jsonb(w) INTO before_wallet FROM public.tenant_sms_wallets w WHERE w.tenant_id=tenant_key;
 SELECT CASE WHEN coalesce(p.eligible,false) AND coalesce(p.enabled,false)
        THEN 'TWEETSMS_ACCOUNT_NOT_ACTIVE' ELSE 'SMS_FEATURE_DISABLED' END
 INTO STRICT expected_blocker FROM public.powerhub_resolve_tenant_feature_policy(tenant_key,'sms') p;

 FOR message IN
  SELECT m.id,to_jsonb(m) AS stored_message
  FROM public.notification_messages m JOIN public.payments p ON p.id=m.payment_id
  WHERE m.tenant_id=tenant_key AND m.automation_id=automation_key
  AND m.channel='sms' AND m.event_type='payment_received' AND m.status='pending'
  AND m.provider_request_started_at IS NULL
  AND m.operation_key=format('automation:%s:payment:%s',automation_key,p.id)
  AND p.tenant_id=tenant_key AND p.site_id=site_key AND p.status='completed'
  ORDER BY m.id
 LOOP
  blocked:=false;
  BEGIN
   PERFORM * FROM public.powerhub_claim_sms_notification(actor,message.id);
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
   IF SQLERRM IS DISTINCT FROM expected_blocker THEN RAISE; END IF;
   blocked:=true;
  END;
  IF NOT blocked THEN RAISE EXCEPTION 'CB_A_COMMITTED_QUEUE_DISPATCH_UNEXPECTED_CLAIM'; END IF;
  SELECT to_jsonb(m) INTO STRICT current_message FROM public.notification_messages m WHERE m.id=message.id;
  IF current_message IS DISTINCT FROM message.stored_message
  OR EXISTS(SELECT 1 FROM public.audit_logs a WHERE a.tenant_id=tenant_key
    AND a.entity_type='notification_message' AND a.entity_id=message.id::text AND a.action='sms_dispatch_claimed')
  THEN RAISE EXCEPTION 'CB_A_COMMITTED_QUEUE_DISPATCH_UNEXPECTED_CUSTODY'; END IF;
  checked:=checked+1;
 END LOOP;

 SELECT to_jsonb(w) INTO after_wallet FROM public.tenant_sms_wallets w WHERE w.tenant_id=tenant_key;
 IF checked<>3 OR before_wallet IS DISTINCT FROM after_wallet
 THEN RAISE EXCEPTION 'CB_A_COMMITTED_QUEUE_DISPATCH_MISMATCH checked=%',checked; END IF;
 RAISE NOTICE 'PR359_CBA_COMMITTED_QUEUE_DISPATCH_BOUNDARY_PASS messages=% blocker=% rows_unchanged=true wallet_unchanged=true no_provider_custody=true',checked,expected_blocker;
END $test$;
-- A producer attempt can be fenced while the delivery outcome remains
-- ambiguous. Rehearse that exact cutover blocker without a provider call,
-- then roll back the synthetic state before other transition proofs.
DO $provider_uncertain$
DECLARE tenant_key bigint; automation_key bigint; message_key bigint; original jsonb; restored jsonb;
BEGIN
 SELECT t.id,a.id INTO STRICT tenant_key,automation_key
 FROM public.tenants t JOIN public.powerhub_message_automations a ON a.tenant_id=t.id
 WHERE t.slug='cba-a2-vis-fixture' AND a.name='CB-A automatic payment';
 SELECT m.id,to_jsonb(m) INTO STRICT message_key,original
 FROM public.notification_messages m
 WHERE m.tenant_id=tenant_key AND m.automation_id=automation_key
   AND m.status='pending' AND m.producer_attempt_id IS NOT NULL
   AND m.provider_request_started_at IS NULL
 ORDER BY m.id LIMIT 1;
 BEGIN
  UPDATE public.notification_messages SET status='needs_review',
    provider_request_started_at=clock_timestamp()
  WHERE id=message_key AND tenant_id=tenant_key;
  IF NOT EXISTS (
   SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
     AND q.fenced_messages=3 AND q.unfenced_messages=0
     AND q.disposition='FENCED_PROVIDER_ATTEMPT_REQUIRES_RECONCILIATION'
     AND NOT q.cutover_authorized
  ) THEN RAISE EXCEPTION 'CB_A_RESTORED_PREFLIGHT_MISSED_FENCED_PROVIDER_UNCERTAINTY'; END IF;
  RAISE EXCEPTION 'CB_A_FENCED_PROVIDER_FIXTURE_ROLLBACK' USING ERRCODE='P0002';
 EXCEPTION WHEN SQLSTATE 'P0002' THEN
  IF SQLERRM IS DISTINCT FROM 'CB_A_FENCED_PROVIDER_FIXTURE_ROLLBACK' THEN RAISE; END IF;
 END;
 SELECT to_jsonb(m) INTO STRICT restored FROM public.notification_messages m WHERE m.id=message_key;
 IF restored IS DISTINCT FROM original OR NOT EXISTS (
  SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
    AND q.disposition='NO_BLOCKER_OBSERVED_IN_SNAPSHOT' AND NOT q.cutover_authorized
 ) THEN RAISE EXCEPTION 'CB_A_FENCED_PROVIDER_FIXTURE_ROLLBACK_FAILED'; END IF;
 RAISE NOTICE 'PR359_CBA_RESTORED_FENCED_PROVIDER_UNCERTAINTY_PASS synthetic_only=true rollback=true no_provider_call=true';
END $provider_uncertain$;
-- A completed payment can already be visible in the durable page while no
-- queue row exists. Neither an empty run list nor a three-message aggregate
-- is evidence that this automation has no outstanding work.
DO $payment_backlog$
DECLARE tenant_key bigint; site_key bigint; automation_key bigint; actor bigint;
 account_key bigint; subscriber_key bigint; paid record; original_messages jsonb;
 receipt_no constant text := 'CBA-RESTORED-PREFLIGHT-BACKLOG';
BEGIN
 SELECT t.id,s.id,a.id INTO STRICT tenant_key,site_key,automation_key
 FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id
 WHERE t.slug='cba-a2-vis-fixture' AND a.name='CB-A automatic payment';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-vis@example.invalid';
 SELECT id INTO STRICT account_key FROM public.company_accounts WHERE tenant_id=tenant_key AND name='CB-A receipt cash';
 SELECT id INTO STRICT subscriber_key FROM public.subscribers
 WHERE tenant_id=tenant_key AND site_id=site_key AND phone='0000000122';
 SELECT jsonb_agg(to_jsonb(m) ORDER BY m.id) INTO STRICT original_messages
 FROM public.notification_messages m WHERE m.tenant_id=tenant_key;
 BEGIN
  SELECT * INTO STRICT paid FROM public.powerhub_create_payment(tenant_key,site_key,actor,subscriber_key,
    NULL,receipt_no,4,'cash',account_key,NULL,NULL,NULL,NULL,NULL,NULL,gen_random_uuid());
  IF paid.replayed IS DISTINCT FROM false OR NOT EXISTS(
    SELECT 1 FROM public.powerhub_payment_completion_page_v2(
      tenant_key,site_key,automation_key,'cba-preflight-backlog-observation',0) p WHERE p.id=paid.payment_id
  ) OR EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.tenant_id=tenant_key AND m.payment_id=paid.payment_id)
  OR NOT EXISTS (SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
     AND q.fenced_messages=3 AND q.unfenced_messages=0
     AND q.disposition='PAYMENT_TARGET_BACKLOG_REQUIRES_REVIEW' AND NOT q.cutover_authorized)
  THEN RAISE EXCEPTION 'CB_A_RESTORED_PREFLIGHT_MISSED_VISIBLE_PAYMENT_BACKLOG'; END IF;
  RAISE EXCEPTION 'CB_A_PAYMENT_BACKLOG_FIXTURE_ROLLBACK' USING ERRCODE='P0002';
 EXCEPTION WHEN SQLSTATE 'P0002' THEN
  IF SQLERRM IS DISTINCT FROM 'CB_A_PAYMENT_BACKLOG_FIXTURE_ROLLBACK' THEN RAISE; END IF;
 END;
 IF EXISTS (SELECT 1 FROM public.payments p WHERE p.tenant_id=tenant_key AND p.payment_no=receipt_no)
 OR (SELECT jsonb_agg(to_jsonb(m) ORDER BY m.id) FROM public.notification_messages m WHERE m.tenant_id=tenant_key)
   IS DISTINCT FROM original_messages
 OR NOT EXISTS (SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
     AND q.disposition='NO_BLOCKER_OBSERVED_IN_SNAPSHOT' AND NOT q.cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_RESTORED_PREFLIGHT_PAYMENT_BACKLOG_ROLLBACK_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_RESTORED_PAYMENT_TARGET_PREFLIGHT_BACKLOG_PASS; visible durable target without queue detected; clean after rollback; no dispatch; no cutover authorization';
END $payment_backlog$;
-- Subscriber creation has no durable target table. Confirm read-only
-- preflight reports the same eligible source as V2, and clears only when
-- the real queue writer records its fenced message. Everything rolls back.
DO $subscriber_backlog$
DECLARE tenant_key bigint; site_key bigint; automation_key bigint; actor bigint; subscriber_key bigint;
 template_key bigint; floor_time timestamptz; phone text; op text; original_messages jsonb;
 occurrence constant text:='cba-preflight-subscriber'; attempt uuid:=gen_random_uuid();
BEGIN
 SELECT t.id,s.id INTO STRICT tenant_key,site_key FROM public.tenants t
 JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-a2-vis-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-baseline-author@example.invalid'
   AND platform_role='platform_admin' AND account_status='active';
 SELECT s.id,s.created_at,s.phone INTO STRICT subscriber_key,floor_time,phone FROM public.subscribers s
   WHERE s.tenant_id=tenant_key AND s.site_id=site_key AND s.phone='0000000122';
 SELECT jsonb_agg(to_jsonb(m) ORDER BY m.id) INTO STRICT original_messages
   FROM public.notification_messages m WHERE m.tenant_id=tenant_key;
 BEGIN
  INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body)
   VALUES(tenant_key,'CB-A preflight subscriber template','sms','subscriber_created','Disposable fixture')
   RETURNING id INTO template_key;
  INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type,created_at,audience)
   VALUES(tenant_key,site_key,template_key,'CB-A preflight subscriber automation','subscriber_created','automatic',floor_time,
     jsonb_build_object('subscriberIds',jsonb_build_array(subscriber_key),'serviceStatus','active')) RETURNING id INTO automation_key;
  IF (SELECT array_agg(p.id ORDER BY p.id) FROM public.powerhub_subscriber_creation_page_v2(
      tenant_key,site_key,automation_key,occurrence,floor_time,0) p) IS DISTINCT FROM ARRAY[subscriber_key]::bigint[]
     OR NOT EXISTS(SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
       AND q.disposition='SUBSCRIBER_CREATION_BACKLOG_REQUIRES_REVIEW' AND q.fenced_messages=0
       AND NOT q.cutover_authorized)
  THEN RAISE EXCEPTION 'CB_A_RESTORED_PREFLIGHT_MISSED_SUBSCRIBER_BACKLOG'; END IF;
  IF public.powerhub_claim_unified_automation_run_v2(tenant_key,site_key,automation_key,occurrence,attempt)
     IS DISTINCT FROM true THEN RAISE EXCEPTION 'CB_A_SUBSCRIBER_BACKLOG_CLAIM'; END IF;
  op:=format('automation:%s:subscriber:%s',automation_key,subscriber_key);
  PERFORM public.powerhub_queue_automation_page_v2(tenant_key,site_key,automation_key,occurrence,attempt,actor,
    jsonb_build_array(jsonb_build_object('subscriber_id',subscriber_key,'operation_key',op,
      'event_type','subscriber_reference','template_id',template_key,'recipient',phone,'scheduled_at',now(),
      'payload',jsonb_build_object('operationKey',op,'automationId',automation_key,'occurrenceKey',occurrence,
         'renderedText','Disposable fixture'))));
  PERFORM public.powerhub_finish_unified_automation_run_v2(tenant_key,site_key,automation_key,occurrence,attempt,
     'completed',1,1,0,0,NULL);
  IF EXISTS(SELECT 1 FROM public.powerhub_subscriber_creation_page_v2(
      tenant_key,site_key,automation_key,'cba-preflight-next-subscriber',floor_time,0))
     OR NOT EXISTS(SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
       AND q.disposition='NO_BLOCKER_OBSERVED_IN_SNAPSHOT' AND q.fenced_messages=1
       AND NOT q.cutover_authorized)
  THEN RAISE EXCEPTION 'CB_A_RESTORED_PREFLIGHT_SUBSCRIBER_BACKLOG_DID_NOT_CLEAR'; END IF;
  -- Reconcile queued work if the subscriber is no longer active at
  -- the source; preserve the valid occurrence and original queue row.
  UPDATE public.subscribers SET archived_at=clock_timestamp()
   WHERE tenant_id=tenant_key AND site_id=site_key AND id=subscriber_key;
  IF NOT EXISTS(SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
    AND q.disposition='FENCED_SUBSCRIBER_SOURCE_REQUIRES_RECONCILIATION'
    AND q.fenced_messages=1 AND NOT q.cutover_authorized)
  THEN RAISE EXCEPTION 'CB_A_RESTORED_PREFLIGHT_MISSED_ARCHIVED_SUBSCRIBER_SOURCE'; END IF;
  RAISE NOTICE 'PR359_CBA_RESTORED_FENCED_SUBSCRIBER_SOURCE_PREFLIGHT_PASS; archived source detected; no dispatch';
  RAISE SQLSTATE 'A2002';
 EXCEPTION WHEN SQLSTATE 'A2002' THEN NULL;
 END;
 IF EXISTS(SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key)
    OR EXISTS(SELECT 1 FROM public.subscribers WHERE id=subscriber_key AND archived_at IS NOT NULL)
    OR (SELECT jsonb_agg(to_jsonb(m) ORDER BY m.id) FROM public.notification_messages m
      WHERE m.tenant_id=tenant_key) IS DISTINCT FROM original_messages
 THEN RAISE EXCEPTION 'CB_A_RESTORED_PREFLIGHT_SUBSCRIBER_BACKLOG_ROLLBACK_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_RESTORED_SUBSCRIBER_CREATION_PREFLIGHT_BACKLOG_PASS; eligible source detected, cleared by exact fenced message, rolled back, no dispatch';
END $subscriber_backlog$;
-- A fence is not enough if its originating occurrence cannot be matched.
-- Preserve valid queue evidence across an attempt rotation in the same run.
DO $occurrence_scope$
DECLARE tenant_key bigint; site_key bigint; automation_key bigint; run_key bigint;
 original_run jsonb; original_messages jsonb; malformed text; queued_at timestamptz;
BEGIN
 SELECT a.tenant_id,a.site_id,a.id INTO STRICT tenant_key,site_key,automation_key
 FROM public.powerhub_message_automations a JOIN public.tenants t ON t.id=a.tenant_id
 WHERE t.slug='cba-a2-vis-fixture' AND a.name='CB-A automatic payment';
 SELECT r.id,to_jsonb(r) INTO STRICT run_key,original_run FROM public.powerhub_message_automation_runs r
 WHERE r.tenant_id=tenant_key AND r.site_id=site_key AND r.automation_id=automation_key
   AND r.occurrence_key='cba-independent-committed-queue' AND r.status='completed';
 SELECT jsonb_agg(to_jsonb(m) ORDER BY m.id) INTO STRICT original_messages
 FROM public.notification_messages m WHERE m.tenant_id=tenant_key;
 BEGIN
  UPDATE public.powerhub_message_automation_runs SET producer_attempt_id=gen_random_uuid() WHERE id=run_key;
  IF NOT EXISTS(SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
      AND q.disposition='NO_BLOCKER_OBSERVED_IN_SNAPSHOT' AND q.fenced_messages=3 AND NOT q.cutover_authorized)
  THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_REJECTED_ATTEMPT_ROTATION'; END IF;
  BEGIN
   UPDATE public.powerhub_message_automation_runs
   SET started_at=(SELECT min(m.created_at)-interval '2 seconds' FROM public.notification_messages m
      WHERE m.tenant_id=tenant_key AND m.automation_id=automation_key),
       finished_at=(SELECT min(m.created_at)-interval '1 second' FROM public.notification_messages m
      WHERE m.tenant_id=tenant_key AND m.automation_id=automation_key)
   WHERE id=run_key;
   IF NOT EXISTS(SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
       AND q.disposition='FENCED_MESSAGE_OCCURRENCE_REQUIRES_RECONCILIATION'
       AND q.fenced_messages=3 AND NOT q.cutover_authorized)
   THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_MISSED_PREMATURE_V2_FINALIZATION'; END IF;
   RAISE SQLSTATE 'A2073';
  EXCEPTION WHEN SQLSTATE 'A2073' THEN NULL;
  END;
  RAISE NOTICE 'PR359_CBA_PREMATURE_V2_FINALIZATION_DENIED_PASS exact_occurrence=true no_dispatch=true cutover_authorized=false';
  SELECT max(m.created_at) INTO STRICT queued_at FROM public.notification_messages m
  WHERE m.tenant_id=tenant_key AND m.automation_id=automation_key;
  BEGIN
   UPDATE public.powerhub_message_automation_runs
   SET started_at=queued_at+interval '1 microsecond',
       finished_at=greatest(clock_timestamp(),queued_at+interval '1 microsecond')
   WHERE id=run_key;
   IF NOT EXISTS(SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
     AND q.disposition='NO_BLOCKER_OBSERVED_IN_SNAPSHOT' AND q.fenced_messages=3 AND NOT q.cutover_authorized)
   THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_REJECTED_QUEUE_FROM_PREVIOUS_ATTEMPT'; END IF;
   RAISE SQLSTATE 'A2074';
  EXCEPTION WHEN SQLSTATE 'A2074' THEN NULL;
  END;
  FOREACH malformed IN ARRAY ARRAY['missing-finish','future-finish','processing-finished','finish-before-takeover'] LOOP
   BEGIN
    UPDATE public.powerhub_message_automation_runs
    SET status=CASE WHEN malformed='processing-finished' THEN 'processing' ELSE 'completed' END,
        started_at=CASE WHEN malformed='finish-before-takeover' THEN queued_at+interval '1 second' ELSE started_at END,
        finished_at=CASE malformed WHEN 'missing-finish' THEN NULL
          WHEN 'future-finish' THEN clock_timestamp()+interval '1 hour'
          WHEN 'finish-before-takeover' THEN queued_at ELSE finished_at END
    WHERE id=run_key;
    IF NOT EXISTS(SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
       AND q.disposition='FENCED_MESSAGE_OCCURRENCE_REQUIRES_RECONCILIATION'
       AND q.fenced_messages=3 AND NOT q.cutover_authorized)
    THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_MISSED_V2_OCCURRENCE_TIME: %',malformed; END IF;
    RAISE SQLSTATE 'A2075';
   EXCEPTION WHEN SQLSTATE 'A2075' THEN NULL;
   END;
  END LOOP;
  RAISE NOTICE 'PR359_CBA_V2_OCCURRENCE_TIME_BOUNDARY_PASS takeover_preserved=true malformed_cases=4 no_dispatch=true cutover_authorized=false';
  UPDATE public.powerhub_message_automation_runs SET occurrence_key='cba-displaced-occurrence' WHERE id=run_key;
  IF NOT EXISTS(SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
      AND q.disposition='FENCED_MESSAGE_OCCURRENCE_REQUIRES_RECONCILIATION'
      AND q.fenced_messages=3 AND NOT q.cutover_authorized)
  THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_MISSED_DISPLACED_OCCURRENCE'; END IF;
  UPDATE public.powerhub_message_automation_runs SET site_id=NULL WHERE id=run_key;
  IF NOT EXISTS(SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
      AND q.disposition='V2_RUN_BRANCH_REQUIRES_RECONCILIATION' AND NOT q.cutover_authorized)
  THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_MISSED_UNSCOPED_V2_RUN'; END IF;
  RAISE SQLSTATE 'A2003';
 EXCEPTION WHEN SQLSTATE 'A2003' THEN NULL;
 END;
 IF (SELECT to_jsonb(r) FROM public.powerhub_message_automation_runs r WHERE r.id=run_key) IS DISTINCT FROM original_run
    OR (SELECT jsonb_agg(to_jsonb(m) ORDER BY m.id) FROM public.notification_messages m
         WHERE m.tenant_id=tenant_key) IS DISTINCT FROM original_messages
    OR NOT EXISTS(SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
       AND q.disposition='NO_BLOCKER_OBSERVED_IN_SNAPSHOT' AND NOT q.cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_OCCURRENCE_SCOPE_ROLLBACK_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_RESTORED_FENCED_OCCURRENCE_PREFLIGHT_PASS; attempt rotation accepted, displaced occurrence and unscoped run detected, no dispatch';
END $occurrence_scope$;
-- An explicitly different branch must not borrow valid same-tenant
-- payment and occurrence evidence. The fixture never dispatches.
DO $message_branch$
DECLARE tenant_key bigint; site_key bigint; other_site bigint; automation_key bigint;
 message_key bigint; original_message jsonb;
BEGIN
 SELECT a.tenant_id,a.site_id,a.id INTO STRICT tenant_key,site_key,automation_key
 FROM public.powerhub_message_automations a JOIN public.tenants t ON t.id=a.tenant_id
 WHERE t.slug='cba-a2-vis-fixture' AND a.name='CB-A automatic payment';
 SELECT m.id,to_jsonb(m) INTO STRICT message_key,original_message FROM public.notification_messages m
 WHERE m.tenant_id=tenant_key AND m.automation_id=automation_key
   AND m.status='pending' AND m.producer_attempt_id IS NOT NULL ORDER BY m.id LIMIT 1;
 BEGIN
  INSERT INTO public.sites(tenant_id,name,code,status)
  VALUES(tenant_key,'Disposable preflight sibling','CBA-A2-SIBLING-'||tenant_key::text,'active') RETURNING id INTO other_site;
  UPDATE public.notification_messages SET site_id=site_key WHERE id=message_key;
  IF NOT EXISTS(SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
    AND q.disposition='NO_BLOCKER_OBSERVED_IN_SNAPSHOT' AND q.fenced_messages=3 AND NOT q.cutover_authorized)
  THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_REJECTED_MATCHING_MESSAGE_BRANCH'; END IF;
  UPDATE public.notification_messages SET site_id=other_site WHERE id=message_key;
  IF NOT EXISTS(SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
    AND q.disposition='FENCED_MESSAGE_OCCURRENCE_REQUIRES_RECONCILIATION'
    AND q.fenced_messages=3 AND NOT q.cutover_authorized)
  THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_MISSED_WRONG_MESSAGE_BRANCH'; END IF;
  RAISE SQLSTATE 'A2005';
 EXCEPTION WHEN SQLSTATE 'A2005' THEN NULL;
 END;
 IF (SELECT to_jsonb(m) FROM public.notification_messages m WHERE m.id=message_key)
      IS DISTINCT FROM original_message
 OR EXISTS(SELECT 1 FROM public.sites s WHERE s.tenant_id=tenant_key AND s.code='CBA-A2-SIBLING-'||tenant_key::text)
 OR NOT EXISTS(SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
   AND q.disposition='NO_BLOCKER_OBSERVED_IN_SNAPSHOT' AND NOT q.cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_MESSAGE_BRANCH_ROLLBACK_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_RESTORED_FENCED_MESSAGE_BRANCH_PREFLIGHT_PASS; matching branch accepted; sibling branch blocked; rollback; no dispatch';
END $message_branch$;
-- A valid occurrence is not sufficient if a pending payment loses its target.
DO $payment_source_scope$
DECLARE tenant_key bigint; automation_key bigint; payment_key bigint; before_target jsonb;
BEGIN
 SELECT a.tenant_id,a.id INTO STRICT tenant_key,automation_key
 FROM public.powerhub_message_automations a JOIN public.tenants t ON t.id=a.tenant_id
 WHERE t.slug='cba-a2-vis-fixture' AND a.name='CB-A automatic payment';
 SELECT m.payment_id INTO STRICT payment_key FROM public.notification_messages m
 WHERE m.tenant_id=tenant_key AND m.automation_id=automation_key
   AND m.status='pending' AND m.producer_attempt_id IS NOT NULL ORDER BY m.id LIMIT 1;
 SELECT to_jsonb(t) INTO STRICT before_target FROM public.powerhub_payment_completion_targets_v2 t
 WHERE t.tenant_id=tenant_key AND t.automation_id=automation_key AND t.payment_id=payment_key;
 BEGIN
  DELETE FROM public.powerhub_payment_completion_targets_v2
  WHERE tenant_id=tenant_key AND automation_id=automation_key AND payment_id=payment_key;
  IF NOT EXISTS(SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
    AND q.disposition='FENCED_PAYMENT_SOURCE_REQUIRES_RECONCILIATION'
    AND q.fenced_messages=3 AND NOT q.cutover_authorized)
  THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_MISSED_PENDING_PAYMENT_SOURCE'; END IF;
  RAISE SQLSTATE 'A2004';
 EXCEPTION WHEN SQLSTATE 'A2004' THEN NULL;
 END;
 IF (SELECT to_jsonb(t) FROM public.powerhub_payment_completion_targets_v2 t
     WHERE t.tenant_id=tenant_key AND t.automation_id=automation_key AND t.payment_id=payment_key)
       IS DISTINCT FROM before_target
 OR NOT EXISTS(SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
    AND q.disposition='NO_BLOCKER_OBSERVED_IN_SNAPSHOT' AND NOT q.cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_PAYMENT_SOURCE_ROLLBACK_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_RESTORED_FENCED_PAYMENT_SOURCE_PREFLIGHT_PASS; missing target detected; rollback preserved source; no dispatch';
END $payment_source_scope$;
-- A stale runner snapshot must not queue a reminder (or keep its share
-- link) after the invoice is paid. Exercise the actual queue writer in place.
DO $settled_reminder$
DECLARE tenant_key bigint; site_key bigint; subscriber_key bigint; template_key bigint; automation_key bigint; actor bigint;
 invoice_key bigint; op text; phone text; page jsonb; before_links bigint; after_links bigint; rejected boolean:=false;
 message_key bigint; before_message jsonb; claim_denied boolean:=false; start_denied boolean:=false;
 occurrence constant text:='cba-preflight-settled-reminder'; attempt uuid:=gen_random_uuid();
BEGIN
 SELECT t.id,s.id INTO STRICT tenant_key,site_key FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
   WHERE t.slug='cba-a2-vis-fixture';
 SELECT s.id,s.phone INTO STRICT subscriber_key,phone FROM public.subscribers s
   WHERE s.tenant_id=tenant_key AND s.site_id=site_key AND s.phone='0000000122';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-baseline-author@example.invalid'
   AND platform_role='platform_admin' AND account_status='active';
 BEGIN
  INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body)
   VALUES(tenant_key,'CB-A restored overdue template','sms','invoice_overdue','Disposable fixture') RETURNING id INTO template_key;
  INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type,schedule_type)
   VALUES(tenant_key,site_key,template_key,'CB-A restored overdue automation','invoice_overdue','automatic','none')
   RETURNING id INTO automation_key;
  INSERT INTO public.invoices(tenant_id,site_id,subscriber_id,invoice_no,billing_period,due_date,
     previous_reading,current_reading,consumption_kwh,price_per_kwh,total_amount,paid_amount,balance_due,status,created_by_user_id)
   VALUES(tenant_key,site_key,subscriber_key,'CBA-RESTORED-OVERDUE-SETTLED',to_char(now(),'YYYY-MM'),
     now()-interval '3 days',0,10,10,1,10,10,0,'paid',actor) RETURNING id INTO invoice_key;
  IF public.powerhub_claim_unified_automation_run_v2(tenant_key,site_key,automation_key,occurrence,attempt)
     IS DISTINCT FROM true THEN RAISE EXCEPTION 'CB_A_OVERDUE_REMINDER_CLAIM'; END IF;
  op:=format('automation:%s:invoice:%s:eligible',automation_key,invoice_key);
  page:=jsonb_build_array(jsonb_build_object('subscriber_id',subscriber_key,'invoice_id',invoice_key,
    'operation_key',op,'event_type','invoice_overdue','template_id',template_key,'recipient',phone,'scheduled_at',now(),
    'link_token_hash',repeat('e',64),'link_token_preview','CbARem01','payload',
    jsonb_build_object('operationKey',op,'automationId',automation_key,'occurrenceKey',occurrence,'renderedText','Disposable fixture')));
  SELECT count(*) INTO before_links FROM public.invoice_share_links l WHERE l.tenant_id=tenant_key AND l.invoice_id=invoice_key;
  BEGIN
   PERFORM public.powerhub_queue_automation_page_v2(tenant_key,site_key,automation_key,occurrence,attempt,actor,page);
  EXCEPTION WHEN SQLSTATE '55000' THEN
   IF SQLERRM IS DISTINCT FROM 'OVERDUE_INVOICE_NO_LONGER_ELIGIBLE' THEN RAISE; END IF;
   rejected:=true;
  END;
  IF NOT rejected OR EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.tenant_id=tenant_key AND m.operation_key=op)
   OR (SELECT count(*) FROM public.invoice_share_links l WHERE l.tenant_id=tenant_key AND l.invoice_id=invoice_key)<>before_links
  THEN RAISE EXCEPTION 'CB_A_OVERDUE_SETTLED_REMINDER_SIDE_EFFECT'; END IF;
  -- Keep the same invoice ID and scoped operation. An open outstanding
  -- balance is queueable; the attempt/operation can be reused after rollback.
  UPDATE public.invoices SET status='partially_paid',paid_amount=5,balance_due=5
   WHERE id=invoice_key AND tenant_id=tenant_key AND site_id=site_key;
  PERFORM public.powerhub_queue_automation_page_v2(tenant_key,site_key,automation_key,occurrence,attempt,actor,page);
  PERFORM public.powerhub_queue_automation_page_v2(tenant_key,site_key,automation_key,occurrence,attempt,actor,page);
  SELECT count(*) INTO after_links FROM public.invoice_share_links l WHERE l.tenant_id=tenant_key AND l.invoice_id=invoice_key;
  IF after_links<>before_links+1 OR (SELECT count(*) FROM public.notification_messages m
      WHERE m.tenant_id=tenant_key AND m.operation_key=op AND m.status='pending' AND m.provider_request_started_at IS NULL)<>1
  THEN RAISE EXCEPTION 'CB_A_OVERDUE_ELIGIBLE_REMINDER_REPLAY_MISMATCH'; END IF;
  DECLARE link_before jsonb; ctx jsonb; target jsonb; public_status jsonb;
  BEGIN
   SELECT to_jsonb(l) INTO STRICT link_before FROM public.invoice_share_links l
    WHERE l.tenant_id=tenant_key AND l.invoice_id=invoice_key AND l.token_hash=repeat('e',64);
   SET LOCAL ROLE service_role;
   ctx:=public.powerhub_get_public_payment_documentation_context(repeat('e',64));
   target:=public.powerhub_get_public_payment_documentation_target(repeat('e',64));
   public_status:=public.powerhub_get_public_payment_documentation_status(repeat('e',64));
   RESET ROLE;
   IF (ctx#>>'{invoice,id}')::bigint IS DISTINCT FROM invoice_key
    OR (ctx#>>'{invoice,subscriberId}')::bigint IS DISTINCT FROM subscriber_key
    OR (ctx->>'siteId')::bigint IS DISTINCT FROM site_key
    OR (target#>>'{invoice,id}')::bigint IS DISTINCT FROM invoice_key
    OR (target->>'siteId')::bigint IS DISTINCT FROM site_key
    OR (target#>>'{invoice,balanceDue}')::numeric IS DISTINCT FROM 5::numeric
    OR (public_status->>'hasPendingSubmission')::boolean IS DISTINCT FROM false
    OR (SELECT to_jsonb(l) FROM public.invoice_share_links l WHERE l.tenant_id=tenant_key
        AND l.invoice_id=invoice_key AND l.token_hash=repeat('e',64)) IS DISTINCT FROM link_before
   THEN RAISE EXCEPTION 'CB_A_RESTORED_PUBLIC_DOCUMENTATION_LINK_SCOPE_MISMATCH'; END IF;
   BEGIN
    UPDATE public.invoice_share_links SET revoked_at=clock_timestamp()
     WHERE tenant_id=tenant_key AND invoice_id=invoice_key AND token_hash=repeat('e',64);
    SET LOCAL ROLE service_role;
    PERFORM public.powerhub_get_public_payment_documentation_target(repeat('e',64));
    RAISE EXCEPTION 'CB_A_RESTORED_REVOKED_PUBLIC_DOCUMENTATION_TARGET_RETURNED';
   EXCEPTION WHEN SQLSTATE 'P0001' THEN
    IF SQLERRM IS DISTINCT FROM 'SHARE_LINK_NOT_FOUND' THEN RAISE; END IF;
   END;
   IF (SELECT to_jsonb(l) FROM public.invoice_share_links l WHERE l.tenant_id=tenant_key
        AND l.invoice_id=invoice_key AND l.token_hash=repeat('e',64)) IS DISTINCT FROM link_before
   THEN RAISE EXCEPTION 'CB_A_RESTORED_PUBLIC_DOCUMENTATION_REVOKE_ROLLBACK_MISMATCH'; END IF;
  END;
  RAISE NOTICE 'PR359_CBA_RESTORED_PUBLIC_PAYMENT_DOCUMENTATION_READ_SCOPE_PASS installed_reads=3 revoked_target_denied=true rollback=true';
  PERFORM public.powerhub_finish_unified_automation_run_v2(tenant_key,site_key,automation_key,occurrence,attempt,
     'completed',1,1,0,0,NULL);
  IF NOT EXISTS(SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
    AND q.disposition='NO_BLOCKER_OBSERVED_IN_SNAPSHOT' AND q.fenced_messages=1 AND NOT q.cutover_authorized)
  THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_REJECTED_ELIGIBLE_OVERDUE_SOURCE'; END IF;
  SELECT m.id,to_jsonb(m) INTO STRICT message_key,before_message FROM public.notification_messages m
   WHERE m.tenant_id=tenant_key AND m.operation_key=op;
  -- The live guard rejects these changes. A read-only projection simulates
  -- carried-forward data drift without mutating the message.
  BEGIN
   UPDATE public.notification_messages SET payload=jsonb_set(payload,'{operationKey}',to_jsonb(op||':wrong'))
    WHERE id=message_key AND tenant_id=tenant_key;
   RAISE EXCEPTION 'CB_A_FENCED_OVERDUE_MUTATION_NOT_BLOCKED';
  EXCEPTION WHEN SQLSTATE '55000' THEN
   IF SQLERRM IS DISTINCT FROM 'AUTOMATION_PRODUCER_IDENTITY_IMMUTABLE' THEN RAISE; END IF;
  END;
  BEGIN
   INSERT INTO pg_temp.cba_overdue_projection_keys VALUES(message_key);
   IF NOT EXISTS(SELECT 1 FROM cba_a2_cutover_projected_preflight q WHERE q.automation_id=automation_key
     AND q.disposition='FENCED_OVERDUE_SOURCE_REQUIRES_RECONCILIATION'
     AND q.fenced_messages=1 AND NOT q.cutover_authorized)
   THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_MISSED_OVERDUE_KEY_MISMATCH'; END IF;
   IF NOT EXISTS(SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
     AND q.disposition='NO_BLOCKER_OBSERVED_IN_SNAPSHOT' AND NOT q.cutover_authorized)
   THEN RAISE EXCEPTION 'CB_A_OVERDUE_PROJECTION_TOUCHED_ACTUAL_QUEUE'; END IF;
   RAISE EXCEPTION USING ERRCODE='ZC201', MESSAGE='ROLLBACK_OVERDUE_KEY_FIXTURE';
  EXCEPTION WHEN SQLSTATE 'ZC201' THEN NULL;
  END;
  IF EXISTS(SELECT 1 FROM pg_temp.cba_overdue_projection_keys)
    OR (SELECT to_jsonb(m) FROM public.notification_messages m WHERE m.id=message_key) IS DISTINCT FROM before_message
    OR NOT EXISTS(SELECT 1 FROM cba_a2_cutover_projected_preflight q WHERE q.automation_id=automation_key
     AND q.disposition='NO_BLOCKER_OBSERVED_IN_SNAPSHOT' AND NOT q.cutover_authorized)
  THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_OVERDUE_KEY_ROLLBACK_MISMATCH'; END IF;
  RAISE NOTICE 'PR359_CBA_RESTORED_FENCED_OVERDUE_IDENTITY_PASS mismatched_key_reported=true immutable_guard_intact=true queue_unchanged=true no_provider_call=true';
  UPDATE public.invoices SET status='paid',paid_amount=10,balance_due=0
   WHERE id=invoice_key AND tenant_id=tenant_key AND site_id=site_key;
  IF NOT EXISTS(SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
    AND q.disposition='FENCED_OVERDUE_SOURCE_REQUIRES_RECONCILIATION'
    AND q.fenced_messages=1 AND NOT q.cutover_authorized)
  THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_MISSED_SETTLED_OVERDUE_SOURCE'; END IF;
  BEGIN
   PERFORM * FROM public.powerhub_claim_sms_notification(actor,message_key);
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
   IF SQLERRM IS DISTINCT FROM 'SMS_OVERDUE_INVOICE_NO_LONGER_ELIGIBLE' THEN RAISE; END IF;
   claim_denied:=true;
  END;
  IF NOT claim_denied OR (SELECT to_jsonb(m) FROM public.notification_messages m WHERE m.id=message_key)
     IS DISTINCT FROM before_message
  THEN RAISE EXCEPTION 'CB_A_OVERDUE_SETTLED_SMS_CLAIM_EFFECT'; END IF;
  -- Disposable, inactive synthetic custody emulates a reminder claimed
  -- before settlement. No endpoint or provider runner is used here.
  UPDATE public.notification_messages SET status='processing',attempts=1 WHERE id=message_key;
  INSERT INTO public.tenant_tweetsms_accounts(tenant_id,monthly_limit,is_active,api_endpoint,
    credential_ciphertext,credential_iv,sender_name,sms_dispatch_lease_notification_id,sms_dispatch_lease_until)
   VALUES(tenant_key,100,false,'https://sms.invalid','fixture-only','fixture-only','TEST',
     message_key,now()+interval '5 minutes');
  BEGIN
   PERFORM public.powerhub_mark_sms_provider_request_started(actor,message_key,1);
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
   IF SQLERRM IS DISTINCT FROM 'SMS_OVERDUE_INVOICE_NO_LONGER_ELIGIBLE' THEN RAISE; END IF;
   start_denied:=true;
  END;
  IF NOT start_denied OR EXISTS(SELECT 1 FROM public.notification_messages m
      WHERE m.id=message_key AND m.provider_request_started_at IS NOT NULL)
    OR EXISTS(SELECT 1 FROM public.audit_logs a WHERE a.tenant_id=tenant_key AND a.site_id=site_key
      AND a.entity_type='notification_message' AND a.entity_id=message_key::text
      AND a.action IN ('sms_dispatch_claimed','sms_provider_request_started'))
  THEN RAISE EXCEPTION 'CB_A_OVERDUE_SETTLED_SMS_PROVIDER_START_EFFECT'; END IF;
  RAISE SQLSTATE 'A2004';
 EXCEPTION WHEN SQLSTATE 'A2004' THEN NULL;
 END;
 IF EXISTS(SELECT 1 FROM public.invoices i WHERE i.tenant_id=tenant_key AND i.invoice_no='CBA-RESTORED-OVERDUE-SETTLED')
    OR EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.tenant_id=tenant_key AND m.operation_key=op)
    OR EXISTS(SELECT 1 FROM public.tenant_tweetsms_accounts a WHERE a.tenant_id=tenant_key)
 THEN RAISE EXCEPTION 'CB_A_OVERDUE_SETTLED_REMINDER_FIXTURE_ROLLBACK_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_RESTORED_OVERDUE_SETTLED_REMINDER_PASS; paid invoice refused atomically, outstanding reminder replay deduplicates, no dispatch';
 RAISE NOTICE 'PR359_CBA_RESTORED_OVERDUE_SOURCE_PREFLIGHT_PASS; settled source detected; queue untouched; no dispatch';
 RAISE NOTICE 'PR359_CBA_RESTORED_OVERDUE_SMS_CUSTODY_PASS; settlement blocks claim and provider start; no provider contact';
END $settled_reminder$;
-- A retained journal event with no target must still be reconciled if the
-- scoped source is gone. It must not contaminate a valid automation row.
DO $orphan_event$
DECLARE tenant_key bigint; site_key bigint; automation_key bigint;
 payment_key constant bigint:=9223372036854775807;
BEGIN
 SELECT a.tenant_id,a.site_id,a.id INTO STRICT tenant_key,site_key,automation_key
 FROM public.powerhub_message_automations a JOIN public.tenants t ON t.id=a.tenant_id
 WHERE t.slug='cba-a2-vis-fixture' AND a.name='CB-A automatic payment';
 IF EXISTS(SELECT 1 FROM public.payments p WHERE p.id=payment_key) THEN
  RAISE EXCEPTION 'CB_A_ORPHAN_EVENT_ID_NOT_DISPOSABLE';
 END IF;
 BEGIN
  INSERT INTO public.powerhub_payment_completion_events_v2(payment_id,tenant_id,site_id)
  VALUES (payment_key,tenant_key,site_key);
  IF (SELECT count(*) FROM cba_a2_cutover_preflight q
      WHERE q.tenant_id=tenant_key AND q.automation_id IS NULL
        AND q.disposition='PAYMENT_EVENT_SOURCE_REQUIRES_RECONCILIATION'
        AND NOT q.cutover_authorized)<>1
   OR NOT EXISTS(SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
       AND q.disposition='NO_BLOCKER_OBSERVED_IN_SNAPSHOT' AND NOT q.cutover_authorized)
  THEN RAISE EXCEPTION 'CB_A_RESTORED_PREFLIGHT_MISSED_ORPHAN_EVENT'; END IF;
  RAISE SQLSTATE 'A2001';
 EXCEPTION WHEN SQLSTATE 'A2001' THEN NULL;
 END;
 IF EXISTS(SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id IS NULL)
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_events_v2 e WHERE e.payment_id=payment_key)
 THEN RAISE EXCEPTION 'CB_A_RESTORED_ORPHAN_EVENT_ROLLBACK_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_RESTORED_TARGETLESS_PAYMENT_EVENT_SCOPE_PASS; unresolved source; tenant-only; rollback; no dispatch';
END $orphan_event$;
-- Rehearse the clean-start boundary after independent restore. Insert and
-- roll back the synthetic blocker before verifying the clean-start path.
DO $transition$
DECLARE
 tenant_key bigint; site_key bigint; automation_key bigint; blocker_id bigint; independent_key bigint;
 requested_key constant text := 'cba-restored-v2-transition';
 legacy_key constant text := 'cba-restored-legacy-processing';
 expired_v2_key constant text := 'cba-restored-expired-fenced-attempt';
 attempt_key uuid := gen_random_uuid();
 expired_v2_attempt uuid := gen_random_uuid(); replacement_attempt uuid := gen_random_uuid();
 blocker_before jsonb; blocker_after jsonb; terminal_snapshot jsonb; messages_before jsonb; messages_after jsonb;
 retired integer := 0;
BEGIN
 SELECT t.id,s.id,a.id INTO STRICT tenant_key,site_key,automation_key
 FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id
 WHERE t.slug='cba-a2-vis-fixture' AND a.name='CB-A automatic payment';
 SELECT jsonb_agg(to_jsonb(m) ORDER BY m.id) INTO STRICT messages_before
 FROM public.notification_messages m WHERE m.tenant_id=tenant_key;

 BEGIN
 INSERT INTO public.powerhub_message_automation_runs
  (tenant_id,site_id,automation_id,occurrence_key,status,started_at,lease_until,producer_attempt_id)
 VALUES(tenant_key,site_key,automation_key,legacy_key,'processing',statement_timestamp()-interval '2 hours',statement_timestamp()-interval '1 hour',NULL)
 RETURNING id INTO STRICT blocker_id;
 IF NOT EXISTS (
  SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
   AND q.legacy_processing=1 AND q.legacy_processing_expired=1 AND q.fenced_messages=3
   AND q.unfenced_messages=0 AND q.disposition='LEGACY_RUN_REQUIRES_RECONCILIATION'
   AND NOT q.cutover_authorized
 ) THEN RAISE EXCEPTION 'CB_A_RESTORED_PREFLIGHT_MISSED_LEGACY_BLOCKER'; END IF;
 SELECT to_jsonb(r) INTO STRICT blocker_before
 FROM public.powerhub_message_automation_runs r WHERE r.id=blocker_id;

 BEGIN
  PERFORM public.powerhub_claim_unified_automation_run(tenant_key,site_key,automation_key,requested_key);
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM IS DISTINCT FROM 'AUTOMATION_LEGACY_PRODUCER_RETIRED' THEN RAISE; END IF;
  retired:=retired+1;
 END;
 BEGIN
  PERFORM public.powerhub_touch_unified_automation_run(tenant_key,automation_key,legacy_key);
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM IS DISTINCT FROM 'AUTOMATION_LEGACY_PRODUCER_RETIRED' THEN RAISE; END IF;
  retired:=retired+1;
 END;
 BEGIN
  PERFORM public.powerhub_finish_unified_automation_run(tenant_key,automation_key,legacy_key,'completed',0,0,0,0,NULL);
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM IS DISTINCT FROM 'AUTOMATION_LEGACY_PRODUCER_RETIRED' THEN RAISE; END IF;
  retired:=retired+1;
 END;
 IF retired<>3 THEN RAISE EXCEPTION 'CB_A_RESTORED_TRANSITION_LEGACY_RPC_ACTIVE'; END IF;
 IF public.powerhub_claim_unified_automation_run_v2(tenant_key,site_key,automation_key,legacy_key,attempt_key) IS DISTINCT FROM false
 THEN RAISE EXCEPTION 'CB_A_RESTORED_TRANSITION_ACCEPTED_UNRESOLVED_LEGACY'; END IF;
 IF public.powerhub_claim_unified_automation_run_v2(tenant_key,site_key,automation_key,requested_key,attempt_key) IS DISTINCT FROM false
 OR EXISTS(SELECT 1 FROM public.powerhub_message_automation_runs r WHERE r.automation_id=automation_key AND r.occurrence_key=requested_key)
 THEN RAISE EXCEPTION 'CB_A_RESTORED_TRANSITION_ALLOWED_WORK_BEFORE_DRAIN'; END IF;
 SELECT to_jsonb(r) INTO STRICT blocker_after
 FROM public.powerhub_message_automation_runs r WHERE r.id=blocker_id;
 IF blocker_before IS DISTINCT FROM blocker_after THEN RAISE EXCEPTION 'CB_A_RESTORED_TRANSITION_CHANGED_LEGACY'; END IF;
 -- Active work on a different automation in the same tenant/site keeps
 -- moving. Do not run any queue producer or contact a provider.
 INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type)
 SELECT tenant_id,site_id,template_id,'CB-A independent automation fixture',event_type,send_type
 FROM public.powerhub_message_automations WHERE id=automation_key
 RETURNING id INTO STRICT independent_key;
 IF public.powerhub_claim_unified_automation_run_v2(tenant_key,site_key,independent_key,requested_key,attempt_key) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_RESTORED_TRANSITION_UNRELATED_AUTOMATION_BLOCKED'; END IF;
 IF NOT EXISTS (
  SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=independent_key
   AND q.legacy_processing=0 AND q.v2_processing=1 AND q.fenced_messages=0
   AND q.disposition='V2_RUN_IN_PROGRESS' AND NOT q.cutover_authorized
 ) OR NOT EXISTS (
  SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
   AND q.legacy_processing=1 AND q.v2_processing=0 AND q.fenced_messages=3
   AND q.disposition='LEGACY_RUN_REQUIRES_RECONCILIATION' AND NOT q.cutover_authorized
 ) THEN RAISE EXCEPTION 'CB_A_RESTORED_PREFLIGHT_ACTIVE_V2_SCOPE_MISMATCH'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(tenant_key,site_key,independent_key,requested_key,attempt_key,'completed',0,0,0,0,NULL);
 -- A fenced attempt with an expired lease is not an active producer.
 -- Retain the snapshot and report it for review without taking over the run.
 INSERT INTO public.powerhub_message_automation_runs
  (tenant_id,site_id,automation_id,occurrence_key,status,lease_until,producer_attempt_id)
 VALUES(tenant_key,site_key,independent_key,expired_v2_key,
   'processing',statement_timestamp()-interval '1 second',expired_v2_attempt);
 IF NOT EXISTS (
  SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=independent_key
   AND q.legacy_processing=0 AND q.v2_processing=1 AND q.v2_processing_expired=1
   AND q.v2_processing_missing_lease=0 AND q.disposition='V2_RUN_LEASE_EXPIRED_REQUIRES_REVIEW'
   AND NOT q.cutover_authorized
 ) THEN RAISE EXCEPTION 'CB_A_RESTORED_PREFLIGHT_MISCLASSIFIED_EXPIRED_V2'; END IF;
 -- Reclaim through the installed producer protocol, not by deleting or
 -- resetting the expired row. The old worker must not finish the new run.
 IF public.powerhub_claim_unified_automation_run_v2(
    tenant_key,site_key,independent_key,expired_v2_key,replacement_attempt) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_RESTORED_TRANSITION_V2_RECLAIM_FAILED'; END IF;
 IF NOT EXISTS (
  SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=independent_key
   AND q.v2_processing=1 AND q.v2_processing_expired=0 AND q.v2_processing_missing_lease=0
   AND q.disposition='V2_RUN_IN_PROGRESS' AND NOT q.cutover_authorized
 ) THEN RAISE EXCEPTION 'CB_A_RESTORED_PREFLIGHT_MISSED_REPLACEMENT'; END IF;
 BEGIN
  PERFORM public.powerhub_finish_unified_automation_run_v2(
   tenant_key,site_key,independent_key,expired_v2_key,expired_v2_attempt,'completed',0,0,0,0,NULL);
  RAISE EXCEPTION 'CB_A_RESTORED_TRANSITION_STALE_V2_FINISH_ACCEPTED';
 EXCEPTION WHEN OTHERS THEN
  IF SQLERRM IS DISTINCT FROM 'AUTOMATION_RUN_LEASE_LOST' THEN RAISE; END IF;
 END;
 PERFORM public.powerhub_finish_unified_automation_run_v2(
  tenant_key,site_key,independent_key,expired_v2_key,replacement_attempt,'completed',0,0,0,0,NULL);
 IF NOT EXISTS (
  SELECT 1 FROM public.powerhub_message_automation_runs r
  WHERE r.tenant_id=tenant_key AND r.site_id=site_key AND r.automation_id=independent_key
   AND r.occurrence_key=expired_v2_key AND r.producer_attempt_id=replacement_attempt
   AND r.status='completed'
 ) THEN RAISE EXCEPTION 'CB_A_RESTORED_TRANSITION_V2_REPLACEMENT_NOT_TERMINAL'; END IF;

 IF NOT EXISTS (
  SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=independent_key
   AND q.legacy_terminal=0 AND q.v2_processing=0 AND q.unfenced_messages=0
   AND q.disposition='NO_BLOCKER_OBSERVED_IN_SNAPSHOT' AND NOT q.cutover_authorized
 ) THEN RAISE EXCEPTION 'CB_A_RESTORED_PREFLIGHT_STALE_ACTIVE_V2'; END IF;

 -- Synthetic evidence of an already resolved historical run. This direct
 -- fixture write is not an operator workflow or permission to drain real work.
 UPDATE public.powerhub_message_automation_runs r
 SET status='skipped',finished_at=statement_timestamp()
 WHERE r.id=blocker_id AND r.status='processing' AND r.producer_attempt_id IS NULL
 RETURNING to_jsonb(r) INTO STRICT terminal_snapshot;
 IF NOT EXISTS (
  SELECT 1 FROM cba_a2_cutover_preflight q WHERE q.automation_id=automation_key
   AND q.legacy_processing=0 AND q.legacy_terminal=1 AND q.fenced_messages=3
   AND q.disposition='NO_BLOCKER_OBSERVED_IN_SNAPSHOT' AND NOT q.cutover_authorized
 ) THEN RAISE EXCEPTION 'CB_A_RESTORED_PREFLIGHT_LOST_TERMINAL_HISTORY'; END IF;
 IF public.powerhub_claim_unified_automation_run_v2(tenant_key,site_key,automation_key,legacy_key,attempt_key) IS DISTINCT FROM false
 THEN RAISE EXCEPTION 'CB_A_RESTORED_TRANSITION_ADOPTED_TERMINAL_HISTORY'; END IF;
 IF public.powerhub_claim_unified_automation_run_v2(tenant_key,site_key,automation_key,requested_key,attempt_key) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_RESTORED_TRANSITION_TERMINAL_HISTORY_BLOCKED'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(tenant_key,site_key,automation_key,requested_key,attempt_key,'completed',0,0,0,0,NULL);
 SELECT to_jsonb(r) INTO STRICT blocker_after
 FROM public.powerhub_message_automation_runs r WHERE r.id=blocker_id;
 IF terminal_snapshot IS DISTINCT FROM blocker_after OR NOT EXISTS(
  SELECT 1 FROM public.powerhub_message_automation_runs r
  WHERE r.automation_id=independent_key AND r.occurrence_key=requested_key
  AND r.producer_attempt_id=attempt_key AND r.status='completed'
 ) THEN RAISE EXCEPTION 'CB_A_RESTORED_TRANSITION_SCOPE_OR_HISTORY_CHANGED'; END IF;


 RAISE EXCEPTION 'CB_A_RESTORED_TRANSITION_FIXTURE_ROLLBACK' USING ERRCODE='P0002';
 EXCEPTION WHEN SQLSTATE 'P0002' THEN
  IF SQLERRM IS DISTINCT FROM 'CB_A_RESTORED_TRANSITION_FIXTURE_ROLLBACK' THEN RAISE; END IF;
 END;
 IF EXISTS(SELECT 1 FROM public.powerhub_message_automation_runs r WHERE r.automation_id=automation_key AND r.occurrence_key=legacy_key)
 THEN RAISE EXCEPTION 'CB_A_RESTORED_TRANSITION_ROLLBACK_FAILED'; END IF;
 IF public.powerhub_claim_unified_automation_run_v2(tenant_key,site_key,automation_key,requested_key,attempt_key) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_RESTORED_TRANSITION_CLEAN_START_FAILED'; END IF;
 IF public.powerhub_touch_unified_automation_run_v2(tenant_key,site_key,automation_key,requested_key,attempt_key) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_RESTORED_TRANSITION_CLEAN_TOUCH_FAILED'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(tenant_key,site_key,automation_key,requested_key,attempt_key,'completed',0,0,0,0,NULL);
 SELECT jsonb_agg(to_jsonb(m) ORDER BY m.id) INTO STRICT messages_after
 FROM public.notification_messages m WHERE m.tenant_id=tenant_key;
 IF messages_before IS DISTINCT FROM messages_after OR NOT EXISTS (
  SELECT 1 FROM public.powerhub_message_automation_runs r WHERE r.automation_id=automation_key
   AND r.occurrence_key=requested_key AND r.producer_attempt_id=attempt_key AND r.status='completed'
 )
 THEN RAISE EXCEPTION 'CB_A_RESTORED_TRANSITION_FINAL_STATE'; END IF;
 RAISE NOTICE 'PR359_CBA_RESTORED_A2_TERMINAL_LEGACY_SCOPE_PASS unresolved_blocks_affected_automation=true unrelated_automation_completes=true terminal_history_retained=true queue_unchanged=true; synthetic fixture, no live cutover';
 RAISE NOTICE 'PR359_CBA_RESTORED_A2_PREFLIGHT_PASS expired_blocker_visible=true terminal_history_visible=true fenced_messages=3 cutover_authorized=false active_v2_scope_visible=true completed_v2_clears=true expired_v2_requires_review=true replacement_v2_completed=true stale_attempt_fenced=true';
 RAISE NOTICE 'PR359_CBA_RESTORED_A2_CLEAN_TRANSITION_BOUNDARY_PASS retired_rpc=3 expired_legacy_blocked=true clean_v2_lifecycle=true queue_unchanged=true; no live cutover';
END $transition$;
ROLLBACK;
