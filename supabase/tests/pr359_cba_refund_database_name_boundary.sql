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
-- Earlier witnesses close this tenant's original site for the period.
-- Use a fresh site so neither control changes or circumvents a period lock.
DO $scope$
DECLARE tenant bigint; site bigint; maker bigint; account bigint;
BEGIN
 SELECT id INTO STRICT tenant FROM public.tenants WHERE slug='cba-correction-race-fixture';
 SELECT id INTO STRICT maker FROM public.users WHERE email='cba-correction-race-maker@example.invalid';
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
 sub record; receipt record; refund record; message text;
 op uuid:=gen_random_uuid(); balance numeric; outside boolean:=current_database()='pr359_cba_refund_name_only';
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 WHERE t.slug='cba-correction-race-fixture' AND s.code='CBA-REFUND-NAME';
 SELECT id INTO STRICT maker FROM public.users WHERE email='cba-correction-race-maker@example.invalid';
 SELECT id INTO STRICT account FROM public.company_accounts WHERE tenant_id=tenant AND name='CB-A refund name cash';
 SELECT * INTO STRICT sub FROM public.powerhub_create_subscriber(tenant,site,maker,'CB-A refund name witness',
 '0000000987',NULL,NULL,'residential',gen_random_uuid(),9999);
 IF sub.subscriber_id IS NULL OR sub.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_REFUND_NAME_FIXTURE_DRIFT'; END IF;
 SELECT * INTO STRICT receipt FROM public.powerhub_record_security_deposit_receipt(tenant,site,maker,sub.subscriber_id,
 'CBA-REFUND-NAME-PROOF-RECEIPT',19.25,account,'cash',NULL,gen_random_uuid());
 IF receipt.payment_id IS NULL THEN RAISE EXCEPTION 'CB_A_REFUND_NAME_RECEIPT_MISSING'; END IF;
 SELECT count(*) INTO movements_before FROM public.account_transactions a WHERE a.tenant_id=tenant AND a.account_id=account;
 BEGIN
  SELECT * INTO STRICT refund FROM public.powerhub_refund_subscriber_security_deposit(tenant,site,maker,sub.subscriber_id,19.25,
   'CBA-REFUND-NAME-PROOF-REFUND',account,'cash',NULL,op,false);
  IF outside OR refund.payment_id IS NULL OR refund.refunded_amount IS DISTINCT FROM 19.25::numeric
   OR refund.applied_to_invoices IS DISTINCT FROM 0::numeric
   THEN RAISE EXCEPTION 'CB_A_REFUND_NAME_UNEXPECTED_OUTCOME'; END IF;
 EXCEPTION WHEN raise_exception THEN
  GET STACKED DIAGNOSTICS message=MESSAGE_TEXT;
  IF NOT outside OR message IS DISTINCT FROM 'CBA_DISPOSABLE_ONLY' THEN RAISE; END IF;
 END;
 SELECT sum(CASE l.direction WHEN 'credit' THEN l.amount ELSE -l.amount END) INTO balance
 FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant AND l.site_id=site AND l.subscriber_id=sub.subscriber_id
 AND l.balance_type='security_deposit';
 IF outside THEN
  IF balance IS DISTINCT FROM 19.25::numeric
   OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant AND p.site_id=site AND p.subscriber_id=sub.subscriber_id)<>1
   OR EXISTS(SELECT 1 FROM public.offline_sync_operations o WHERE o.client_operation_id=op::text)
   OR (SELECT count(*) FROM public.account_transactions a WHERE a.tenant_id=tenant AND a.account_id=account)<>movements_before
   THEN RAISE EXCEPTION 'CB_A_REFUND_NAME_DENIED_SIDE_EFFECT'; END IF;
  RAISE NOTICE 'PR359_CBA_REFUND_ALTERNATE_DATABASE_BLOCKED receipt_preserved=true payment=false movement=false operation=false hosted=false';
 ELSE
  IF balance IS DISTINCT FROM 0::numeric OR
   NOT EXISTS(SELECT 1 FROM public.account_transactions a WHERE a.tenant_id=tenant AND a.account_id=account
    AND a.related_payment_id=refund.payment_id AND a.transaction_type='withdrawal' AND a.amount=19.25)
   THEN RAISE EXCEPTION 'CB_A_REFUND_NAME_POSITIVE_CONTROL_LEDGER_MISMATCH'; END IF;
  RAISE NOTICE 'PR359_CBA_REFUND_ORIGINAL_DATABASE_POSITIVE_CONTROL_PASS amount=19.25 hosted=false';
 END IF;
END
$proof$;
ROLLBACK;
