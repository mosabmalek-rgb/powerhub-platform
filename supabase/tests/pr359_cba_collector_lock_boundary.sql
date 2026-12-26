-- A normal receipt and collector close on the independently restored clone.
-- Validate close totals, exact replay, and no new receipt after close.
BEGIN;
DO $guard$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
    OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_COLLECTOR_BOUNDARY_DISPOSABLE_ONLY'; END IF;
END $guard$;
SET LOCAL ROLE service_role;
DO $boundary$
DECLARE
 tenant_key bigint; site_key bigint; actor bigint; account_key bigint;
 subscriber_key bigint; session_key bigint; receipt record; replay record; totals record;
 operation_key uuid:=gen_random_uuid(); receipt_no constant text:='CBA-COLLECTOR-LOCK-RECEIPT';
 denied boolean:=false;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant_key,site_key FROM public.tenants t
 JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-a2-vis-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-vis@example.invalid';
 SELECT id INTO STRICT account_key FROM public.company_accounts WHERE tenant_id=tenant_key AND name='CB-A receipt cash';
 SELECT id INTO STRICT subscriber_key FROM public.subscribers
 WHERE tenant_id=tenant_key AND site_id=site_key AND phone='0000000122';
 SELECT session_id INTO STRICT session_key
 FROM public.powerhub_open_collector_session(tenant_key,site_key,actor,5,'Disposable CB-A collector lock');
 SELECT * INTO STRICT receipt FROM public.powerhub_create_payment(tenant_key,site_key,actor,
 subscriber_key,NULL,receipt_no,12,'cash',account_key,NULL,NULL,NULL,NULL,NULL,session_key,operation_key);
 SELECT * INTO STRICT totals FROM public.powerhub_close_collector_session(tenant_key,site_key,actor,
 session_key,17,NULL,false);
 SELECT * INTO STRICT replay FROM public.powerhub_create_payment(tenant_key,site_key,actor,
 subscriber_key,NULL,receipt_no,12,'cash',account_key,NULL,NULL,NULL,NULL,NULL,session_key,operation_key);
 BEGIN
  PERFORM * FROM public.powerhub_create_payment(tenant_key,site_key,actor,subscriber_key,NULL,
   'CBA-COLLECTOR-LOCK-LATE',12,'cash',account_key,NULL,NULL,NULL,NULL,NULL,session_key,gen_random_uuid());
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM IS DISTINCT FROM 'COLLECTOR_SESSION_NOT_OPEN' THEN RAISE; END IF;
  denied:=true;
 END;
 IF receipt.payment_id IS NULL OR receipt.replayed IS DISTINCT FROM false
    OR replay.payment_id IS DISTINCT FROM receipt.payment_id OR replay.replayed IS DISTINCT FROM true
    OR totals.expected_cash IS DISTINCT FROM 17::numeric OR totals.variance_amount IS DISTINCT FROM 0::numeric
    OR NOT denied OR (SELECT count(*) FROM public.payments WHERE tenant_id=tenant_key AND site_id=site_key
        AND collector_session_id=session_key)<>1 THEN
  RAISE EXCEPTION 'CB_A_COLLECTOR_LOCK_BOUNDARY_MISMATCH';
 END IF;
 RAISE NOTICE 'PR359_CBA_RESTORED_COLLECTOR_LOCK_BOUNDARY_PASS; receipt and close cash match; exact replay; no late receipt; no global lock certification';
END $boundary$;
ROLLBACK;
