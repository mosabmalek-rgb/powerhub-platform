-- Exercise the installed ordinary refund RPC without changing a routine or ACL.
-- Only the independent runner's synthetic clone and its alternate name qualify.
BEGIN;
SET LOCAL statement_timeout='12s';
SET LOCAL lock_timeout='3s';
DO $only_clone$
BEGIN
 IF current_user<>'postgres' OR current_database() NOT IN
 ('pr359_runtime_integration_test','pr359_cba_refund_name_only')
 OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 THEN RAISE EXCEPTION 'CB_A_REFUND_NAME_DISPOSABLE_ONLY'; END IF;
END
$only_clone$;
\if :{?cba_refund_local_overlay}
  \if :cba_refund_local_overlay
    \if :{?cba_refund_epoch_match}
    \else
      \set cba_refund_epoch_match true
    \endif
-- The actual refund guard relies on protected target metadata, not a session
-- flag. This schema, all evidence rows, and the body change roll back.
CREATE SCHEMA cba_refund_epoch_probe;
REVOKE ALL ON SCHEMA cba_refund_epoch_probe FROM PUBLIC,anon,authenticated,service_role;
CREATE TABLE cba_refund_epoch_probe.seal(
 singleton bool PRIMARY KEY CHECK(singleton),db_oid oid NOT NULL,epoch int NOT NULL,
 project_ref text NOT NULL,app_revision text NOT NULL,baseline_sha256 text NOT NULL,is_clean bool NOT NULL);
REVOKE ALL ON TABLE cba_refund_epoch_probe.seal FROM PUBLIC,anon,authenticated,service_role;
INSERT INTO cba_refund_epoch_probe.seal
 SELECT true,oid,2,repeat('c',20),CASE WHEN :'cba_refund_epoch_match'::boolean
  THEN repeat('b',40) ELSE repeat('e',40) END,repeat('d',64),true
 FROM pg_database WHERE datname=current_database();
-- The binding expectation is used to assert the test state, never to admit a refund.
SELECT set_config('powerhub.cba_refund_fixture_expect_match', :'cba_refund_epoch_match', true);
-- Observe exactly three protected worker settings without granting any runtime
-- role pg_read_all_settings. The Boolean helper has no arguments, discloses no
-- settings, and is rolled back with the experiment.
CREATE FUNCTION public.cba_refund_disposable_workers_parked() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO pg_catalog
AS $worker_check$
 SELECT current_database()='pr359_cba_refund_name_only' AND inet_server_addr() IS NULL
 AND session_user='postgres' AND NOT pg_is_in_recovery()
 AND current_setting('cron.launch_active_jobs',true) IS NOT DISTINCT FROM 'off'
 AND current_setting('cron.database_name',true) IS NOT DISTINCT FROM 'pr359_cba_cron_idle'
 AND current_setting('pg_net.database_name',true) IS NOT DISTINCT FROM 'pr359_cba_cron_idle'
 AND EXISTS (SELECT FROM cba_refund_epoch_probe.seal s JOIN pg_catalog.pg_database d ON d.oid=s.db_oid
  WHERE s.singleton AND s.is_clean AND d.datname=current_database()
  AND (s.epoch,s.project_ref,s.app_revision,s.baseline_sha256)=(2,repeat('c',20),repeat('b',40),repeat('d',64)))
$worker_check$;
REVOKE ALL ON FUNCTION public.cba_refund_disposable_workers_parked() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cba_refund_disposable_workers_parked() TO service_role;
DO $overlay$
DECLARE target regprocedure:='public.powerhub_cba_deposit_receipt_lot_balance(bigint,bigint,bigint,bigint,timestamp with time zone)'::regprocedure;
 source_definition text; body text; metadata jsonb;
 old_guard constant text:=$guard$IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'CBA_DISPOSABLE_ONLY'; END IF;$guard$;
 test_guard constant text:=$guard$IF public.cba_refund_disposable_workers_parked() IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CBA_DISPOSABLE_ONLY'; END IF;$guard$;
BEGIN
 IF public.cba_refund_disposable_workers_parked() IS DISTINCT FROM
    current_setting('powerhub.cba_refund_fixture_expect_match')::boolean
  OR has_schema_privilege('service_role','cba_refund_epoch_probe','USAGE')
  OR EXISTS(SELECT FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) AS v(priv)
    WHERE has_table_privilege('service_role','cba_refund_epoch_probe.seal',v.priv))
  OR has_function_privilege('anon','public.cba_refund_disposable_workers_parked()','EXECUTE')
  OR has_function_privilege('authenticated','public.cba_refund_disposable_workers_parked()','EXECUTE')
  THEN RAISE EXCEPTION 'CB_A_REFUND_OVERLAY_WORKER_PROOF_OR_ACL'; END IF;
 SELECT pg_get_functiondef(p.oid),p.prosrc,to_jsonb(p)-'prosrc' INTO STRICT source_definition,body,metadata
 FROM pg_proc p WHERE p.oid=target::oid AND p.provolatile='s' AND NOT p.prosecdef
  AND has_function_privilege('service_role',p.oid,'EXECUTE')
  AND NOT has_function_privilege('anon',p.oid,'EXECUTE')
  AND NOT has_function_privilege('authenticated',p.oid,'EXECUTE');
 IF encode(sha256(convert_to(body,'UTF8')),'hex')<>'b7b56db212214a54b3021e109ab1dbcaf10d77cc6d71b3d0360b1ecf0da3cd08'
 OR cardinality(string_to_array(source_definition,old_guard))<>2 THEN
  RAISE EXCEPTION 'CB_A_REFUND_OVERLAY_SOURCE_DRIFT';
 END IF;
 EXECUTE replace(source_definition,old_guard,test_guard);
 IF NOT EXISTS(SELECT 1 FROM pg_proc p WHERE p.oid=target::oid
  AND to_jsonb(p)-'prosrc'=metadata AND p.prosrc=replace(body,old_guard,test_guard))
 THEN RAISE EXCEPTION 'CB_A_REFUND_OVERLAY_METADATA_DRIFT'; END IF;
END
$overlay$;
SELECT set_config('powerhub.cba_refund_test_only_overlay','true',true);
  \endif
\endif
-- Use a fresh synthetic tenant and site. Cash reconciliation examines all
-- opening balances in the tenant, not only accounts linked to the new site.
DO $scope$
DECLARE tenant bigint; site bigint; maker bigint; checker bigint; account bigint; package text;
BEGIN
 SELECT package_code INTO STRICT package FROM public.tenants WHERE slug='cba-correction-race-fixture';
 SELECT id INTO STRICT maker FROM public.users WHERE email='cba-correction-race-maker@example.invalid';
 SELECT id INTO STRICT checker FROM public.users WHERE email='cba-correction-race-checker@example.invalid';
 INSERT INTO public.tenants(name,slug,status,package_code)
 VALUES('CB-A isolated refund name tenant','cba-isolated-refund-name','active',package) RETURNING id INTO tenant;
 INSERT INTO public.tenant_subscriptions(tenant_id,package_code,status,billing_cycle,started_at,ends_at,
  auto_renew,renewal_count,trial_duration_days,trial_enabled,trial_ends_at)
 VALUES(tenant,package,'active','monthly',now()-interval '1 day',now()+interval '20 days',false,0,NULL,false,NULL);
 INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status,limit_mode,manual_limit)
 VALUES(tenant,'subscriber_management','enabled','unlimited',NULL);
 INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status)
 VALUES(tenant,maker,'owner',true,'active'),(tenant,checker,'owner',true,'active');
 INSERT INTO public.sites(tenant_id,name,code,status)
 VALUES(tenant,'CB-A refund database name site','CBA-REFUND-NAME','active') RETURNING id INTO site;
 INSERT INTO public.staff_profiles(tenant_id,site_id,user_id,role,is_active)
 VALUES(tenant,site,maker,'owner',true);
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active)
 VALUES(tenant,'CB-A refund name cash','cash',0,'#64748b',true) RETURNING id INTO account;
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(tenant,account,site);
END
$scope$;
SET LOCAL ROLE service_role;
DO $proof$
DECLARE tenant bigint; site bigint; maker bigint; account bigint; movements_before bigint;
 sub record; receipt record; refund record; replay record; message text;
 checker bigint; opening jsonb; posted jsonb; posted_again jsonb; report jsonb;
 receipt_entry bigint; refund_entry bigint; period_key text:=to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM');
 cutoff date:=(now() AT TIME ZONE 'Asia/Gaza')::date-1;
 op uuid:=gen_random_uuid(); balance numeric; outside boolean:=current_database()='pr359_cba_refund_name_only';
 local_overlay boolean:=current_setting('powerhub.cba_refund_test_only_overlay',true) IS NOT DISTINCT FROM 'true';
 wrong_epoch boolean:=current_setting('powerhub.cba_refund_fixture_expect_match',true)='false';
 deny_refund boolean:=outside AND (NOT local_overlay OR coalesce(wrong_epoch,false));
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 WHERE t.slug='cba-isolated-refund-name' AND s.code='CBA-REFUND-NAME';
 SELECT id INTO STRICT maker FROM public.users WHERE email='cba-correction-race-maker@example.invalid';
 SELECT id INTO STRICT account FROM public.company_accounts WHERE tenant_id=tenant AND name='CB-A refund name cash';
 IF local_overlay AND NOT deny_refund THEN
  SELECT id INTO STRICT checker FROM public.users WHERE email='cba-correction-race-checker@example.invalid';
  IF public.powerhub_financial_gl_zero_opening_preflight(tenant,site,cutoff) IS DISTINCT FROM true
   THEN RAISE EXCEPTION 'CB_A_REFUND_OVERLAY_GL_NONEMPTY'; END IF;
  opening:=public.powerhub_financial_gl_opening_create(tenant,site,maker,cutoff,
   'ZERO-OPENING:CB-A-REFUND-NAME','Synthetic refund name opening','cba-refund-name-opening','[]'::jsonb);
  posted:=public.powerhub_financial_gl_opening_post(tenant,site,(opening->>'openingId')::bigint,checker);
  IF posted->>'status' IS DISTINCT FROM 'posted' OR (posted->>'zeroOpening')::boolean IS DISTINCT FROM true
   THEN RAISE EXCEPTION 'CB_A_REFUND_OVERLAY_GL_OPENING'; END IF;
 END IF;
 SELECT * INTO STRICT sub FROM public.powerhub_create_subscriber(tenant,site,maker,'CB-A refund name witness',
 '0000000987',NULL,NULL,'residential',gen_random_uuid(),9999);
 IF sub.subscriber_id IS NULL OR sub.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_REFUND_NAME_FIXTURE_DRIFT'; END IF;
 SELECT * INTO STRICT receipt FROM public.powerhub_record_security_deposit_receipt(tenant,site,maker,sub.subscriber_id,
 'CBA-REFUND-NAME-PROOF-RECEIPT',19.25,account,'cash',NULL,gen_random_uuid());
 IF receipt.payment_id IS NULL THEN RAISE EXCEPTION 'CB_A_REFUND_NAME_RECEIPT_MISSING'; END IF;
 IF local_overlay AND NOT deny_refund THEN
  posted:=public.powerhub_financial_gl_post_source(tenant,site,'payment',receipt.payment_id,checker);
  receipt_entry:=(posted->>'entryId')::bigint;
  IF posted->>'status' IS DISTINCT FROM 'posted'
   OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=receipt_entry)<>2
   OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=receipt_entry AND l.amount=19.25
    AND ((l.account_code='1010' AND l.side='debit') OR (l.account_code='2260' AND l.side='credit')))<>2
  THEN RAISE EXCEPTION 'CB_A_REFUND_OVERLAY_GL_RECEIPT'; END IF;
 END IF;
 SELECT count(*) INTO movements_before FROM public.account_transactions a WHERE a.tenant_id=tenant AND a.account_id=account;
 BEGIN
  SELECT * INTO STRICT refund FROM public.powerhub_refund_subscriber_security_deposit(tenant,site,maker,sub.subscriber_id,19.25,
   'CBA-REFUND-NAME-PROOF-REFUND',account,'cash',NULL,op,false);
  IF deny_refund OR refund.payment_id IS NULL OR refund.refunded_amount IS DISTINCT FROM 19.25::numeric
   OR refund.applied_to_invoices IS DISTINCT FROM 0::numeric
   THEN RAISE EXCEPTION 'CB_A_REFUND_NAME_UNEXPECTED_OUTCOME'; END IF;
 EXCEPTION WHEN raise_exception THEN
  GET STACKED DIAGNOSTICS message=MESSAGE_TEXT;
  IF NOT deny_refund OR message IS DISTINCT FROM 'CBA_DISPOSABLE_ONLY' THEN RAISE; END IF;
 END;
 SELECT sum(CASE l.direction WHEN 'credit' THEN l.amount ELSE -l.amount END) INTO balance
 FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant AND l.site_id=site AND l.subscriber_id=sub.subscriber_id
 AND l.balance_type='security_deposit';
 IF deny_refund THEN
  IF balance IS DISTINCT FROM 19.25::numeric
   OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant AND p.site_id=site AND p.subscriber_id=sub.subscriber_id)<>1
   OR EXISTS(SELECT 1 FROM public.offline_sync_operations o WHERE o.client_operation_id=op::text)
   OR (SELECT count(*) FROM public.account_transactions a WHERE a.tenant_id=tenant AND a.account_id=account)<>movements_before
   THEN RAISE EXCEPTION 'CB_A_REFUND_NAME_DENIED_SIDE_EFFECT'; END IF;
  RAISE NOTICE 'PR359_CBA_REFUND_ALTERNATE_DATABASE_BLOCKED receipt_preserved=true payment=false movement=false operation=false hosted=false';
  IF wrong_epoch THEN
   RAISE NOTICE 'PR359_CBA_REFUND_WRONG_EPOCH_NO_EFFECT_PASS receipt_preserved=true payment=false movement=false operation=false hosted=false';
  END IF;
 ELSE
  IF balance IS DISTINCT FROM 0::numeric OR
   NOT EXISTS(SELECT 1 FROM public.account_transactions a WHERE a.tenant_id=tenant AND a.account_id=account
    AND a.related_payment_id=refund.payment_id AND a.transaction_type='withdrawal' AND a.amount=19.25)
   THEN RAISE EXCEPTION 'CB_A_REFUND_NAME_POSITIVE_CONTROL_LEDGER_MISMATCH'; END IF;
  IF local_overlay THEN
   SELECT * INTO STRICT replay FROM public.powerhub_refund_subscriber_security_deposit(tenant,site,maker,sub.subscriber_id,19.25,
    'CBA-REFUND-NAME-PROOF-REFUND',account,'cash',NULL,op,false);
   IF refund.replayed IS DISTINCT FROM false OR replay.replayed IS DISTINCT FROM true
    OR replay.payment_id IS DISTINCT FROM refund.payment_id
    OR (SELECT count(*) FROM public.account_transactions a WHERE a.tenant_id=tenant AND a.account_id=account)<>movements_before+1
    OR (SELECT count(*) FROM public.offline_sync_operations o WHERE o.client_operation_id=op::text)<>1
   THEN RAISE EXCEPTION 'CB_A_REFUND_OVERLAY_REPLAY_DUPLICATED'; END IF;
   posted:=public.powerhub_financial_gl_post_source(tenant,site,'payment',refund.payment_id,checker);
   refund_entry:=(posted->>'entryId')::bigint;
   IF posted->>'status' IS DISTINCT FROM 'posted' OR refund_entry IS NOT DISTINCT FROM receipt_entry
    OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=refund_entry)<>2
    OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=refund_entry AND l.amount=19.25
     AND ((l.account_code='2260' AND l.side='debit') OR (l.account_code='1010' AND l.side='credit')))<>2
   THEN RAISE EXCEPTION 'CB_A_REFUND_OVERLAY_GL_REFUND'; END IF;
   posted_again:=public.powerhub_financial_gl_post_source(tenant,site,'payment',refund.payment_id,checker);
   IF (posted_again->>'alreadyPosted')::boolean IS DISTINCT FROM true
    OR (posted_again->>'entryId')::bigint IS DISTINCT FROM refund_entry
    OR (SELECT count(*) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant AND e.site_id=site
     AND e.source_type='payment' AND e.source_id IN (receipt.payment_id::text,refund.payment_id::text))<>2
    OR EXISTS(SELECT 1 FROM public.notification_messages n WHERE n.tenant_id=tenant AND n.payment_id=refund.payment_id)
   THEN RAISE EXCEPTION 'CB_A_REFUND_OVERLAY_GL_REPLAY_OR_MESSAGE'; END IF;
   report:=public.powerhub_financial_gl_subledger_reconciliation(tenant,site,period_key);
   IF (report->'securityDepositAccounting'->>'ledgerNet')::numeric IS DISTINCT FROM 0::numeric
    OR (report->'securityDepositAccounting'->>'glLiabilityNet')::numeric IS DISTINCT FROM 0::numeric
    OR (report->'securityDepositAccounting'->>'candidateNumericallyMatched')::boolean IS DISTINCT FROM true
    OR NOT EXISTS(SELECT 1 FROM jsonb_array_elements(report->'checks') c WHERE c->>'code'='1010'
     AND (c->>'glBalance')::numeric=0 AND (c->>'subledgerBalance')::numeric=0 AND c->>'status'='MATCHED')
    OR report->>'accountingCertification' IS DISTINCT FROM 'NOT_CERTIFIED'
   THEN
    RAISE EXCEPTION 'CB_A_REFUND_OVERLAY_GL_RECONCILIATION' USING DETAIL=jsonb_build_object(
     'deposit',report->'securityDepositAccounting',
     'cash',(SELECT jsonb_build_object('status',c->'status','glBalance',c->'glBalance',
      'subledgerBalance',c->'subledgerBalance','blockers',c->'blockers')
      FROM jsonb_array_elements(report->'checks') c WHERE c->>'code'='1010'),
     'scopedCashMovements',(SELECT count(*) FROM public.account_transactions a
      WHERE a.tenant_id=tenant AND a.site_id=site AND a.account_id=account),
     'unscopedCashMovements',(SELECT count(*) FROM public.account_transactions a
      WHERE a.tenant_id=tenant AND a.site_id IS NULL AND a.account_id=account),
     'unallocatableCompanyOpeningAccounts',report->'diagnostics'->'unallocatableCompanyOpeningAccounts',
     'accountingCertification',report->'accountingCertification')::text;
   END IF;
   RAISE NOTICE 'PR359_CBA_REFUND_BOUND_EPOCH_GL_PASS exact_binding=true original_acl_preserved=true accounting_certified=false hosted=false';
   RAISE NOTICE 'PR359_CBA_REFUND_ALTERNATE_LOCAL_GL_PASS receipt=19.25 refund=19.25 cash=0 liability=0 replayed=true messages=0 certified=false hosted=false';
   RAISE NOTICE 'PR359_CBA_REFUND_ALTERNATE_LOCAL_REPAIR_PASS replayed=true one_movement=true original_acl_preserved=true hosted=false';
  ELSE
  RAISE NOTICE 'PR359_CBA_REFUND_ORIGINAL_DATABASE_POSITIVE_CONTROL_PASS amount=19.25 hosted=false';
  END IF;
 END IF;
END
$proof$;
ROLLBACK;
DO $worker_helper_rolled_back$
BEGIN
 IF to_regnamespace('cba_refund_epoch_probe') IS NOT NULL
 OR to_regprocedure('public.cba_refund_disposable_workers_parked()') IS NOT NULL
 THEN RAISE EXCEPTION 'CB_A_REFUND_OVERLAY_HELPER_PERSISTED'; END IF;
END
$worker_helper_rolled_back$;
