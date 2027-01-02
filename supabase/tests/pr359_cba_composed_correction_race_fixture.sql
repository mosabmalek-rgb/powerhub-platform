-- Independent multi-session fixture. Only the disposable candidate clone.
-- Committed because other sessions must observe it; the entire clone is dropped.
BEGIN;
-- Inspect the installed bodies, not the source file alone.
DO $correction_period_order$
DECLARE fn regprocedure; body text; original_lock integer; current_lock integer;
 site_lock integer; period_check integer; nested_post integer;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable correction period proof only'; END IF;
 FOREACH fn IN ARRAY ARRAY[
  'public.powerhub_cba_deposit_receipt_correction_approve(bigint,bigint,uuid,bigint)'::regprocedure,
  'public.powerhub_cba_deposit_refund_recovery_approve(bigint,bigint,uuid,bigint)'::regprocedure
 ] LOOP
  SELECT p.prosrc INTO STRICT body FROM pg_proc p WHERE p.oid=fn::oid;
  original_lock:=strpos(body,$anchor$pg_advisory_xact_lock(hashtextextended('powerhub:accrual-period:'||p_tenant||':'||p_site||':'||original_period,0))$anchor$);
  current_lock:=strpos(body,$anchor$pg_advisory_xact_lock(hashtextextended('powerhub:accrual-period:'||p_tenant||':'||p_site||':'||period_key,0))$anchor$);
  site_lock:=strpos(body,$anchor$pg_advisory_xact_lock(hashtextextended('powerhub:gl-site:'||p_tenant||':'||p_site,0))$anchor$);
  period_check:=strpos(body,'CBA_CORRECTION_ORIGINAL_PERIOD_CHANGED');
  nested_post:=strpos(body,'original_post:=public.powerhub_financial_gl_post_source(');
  IF NOT (original_lock>0 AND original_lock<current_lock AND current_lock<site_lock AND site_lock<period_check AND period_check<nested_post)
   OR strpos(body,'original_period>period_key')=0
   OR strpos(body,$anchor$to_char(source_payment.paid_at AT TIME ZONE 'Asia/Gaza','YYYY-MM')=original_period$anchor$)=0
   OR strpos(body,'FOR SHARE;')=0
  THEN RAISE EXCEPTION 'CB_A_CORRECTION_SOURCE_PERIOD_ORDER_DRIFT: %',fn; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_CORRECTION_SOURCE_PERIOD_CATALOG_ORDER_PASS contracts=2; installed-source proof; cross-period live contention separately required';
END $correction_period_order$;
DO $fixture$
DECLARE package text; tenant bigint; site bigint; template bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN
  RAISE EXCEPTION 'disposable automation fixture only';
 END IF;
 IF EXISTS(SELECT 1 FROM public.tenants WHERE slug='cba-correction-race-fixture') THEN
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
 VALUES('CB-A correction race fixture','cba-correction-race-fixture','active',package) RETURNING id INTO tenant;
 INSERT INTO public.sites(tenant_id,name,code,status)
 VALUES(tenant,'CB-A correction race site','CBA-CR-'||tenant::text,'active') RETURNING id INTO site;
 INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body)
 VALUES(tenant,'CB-A payment template','sms','payment_received','Disposable acceptance text') RETURNING id INTO template;
 INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type)
 VALUES(tenant,site,template,'CB-A automatic payment','payment_received','automatic');
END $fixture$;
DO $receipt_fixture$
DECLARE tenant bigint; site bigint; package text; actor bigint; account bigint; auth_id uuid:=gen_random_uuid();
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable receipt fixture only'; END IF;
 SELECT t.id,s.id,t.package_code INTO STRICT tenant,site,package FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 WHERE t.slug='cba-correction-race-fixture';
 INSERT INTO public.tenant_subscriptions(tenant_id,package_code,status,billing_cycle,started_at,ends_at,
 auto_renew,renewal_count,trial_duration_days,trial_enabled,trial_ends_at)
 VALUES(tenant,package,'active','monthly',now()-interval '1 day',now()+interval '20 days',false,0,NULL,false,NULL);
 INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status,limit_mode,manual_limit)
 VALUES(tenant,'subscriber_management','enabled','unlimited',NULL);
 INSERT INTO auth.users(id,email,aud,role)
 VALUES(auth_id,'cba-correction-race-maker@example.invalid','authenticated','authenticated');
 INSERT INTO public.users(auth_user_id,name,email,role,account_status)
 VALUES(auth_id,'CB-A receipt actor','cba-correction-race-maker@example.invalid','user','active') ON CONFLICT(auth_user_id) DO NOTHING;
 SELECT id INTO STRICT actor FROM public.users WHERE auth_user_id=auth_id AND role='user' AND account_status='active';
 INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status) VALUES(tenant,actor,'owner',true,'active');
 INSERT INTO public.staff_profiles(tenant_id,site_id,user_id,role,is_active) VALUES(tenant,site,actor,'owner',true);
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active)
 VALUES(tenant,'CB-A receipt cash','cash',0,'#64748b',true) RETURNING id INTO account;
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(tenant,account,site);
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active)
 VALUES(tenant,'CB-A visibility second cash','cash',0,'#64748b',true) RETURNING id INTO account;
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(tenant,account,site);
END $receipt_fixture$;
SET LOCAL ROLE service_role;
DO $subscriber$
DECLARE tenant bigint; site bigint; actor bigint; sub record; n integer;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-correction-race-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-correction-race-maker@example.invalid';
 SELECT * INTO STRICT sub FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A visibility subscriber','0000000931',NULL,NULL,'residential',gen_random_uuid(),9999);
 IF sub.subscriber_id IS NULL OR sub.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_VIS_FIXTURE_SUBSCRIBER'; END IF;
 SELECT * INTO STRICT sub FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A second visibility subscriber','0000000932',NULL,NULL,'residential',gen_random_uuid(),9999);
 IF sub.subscriber_id IS NULL OR sub.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_VIS_SECOND_SUBSCRIBER'; END IF;
 FOR n IN 933..936 LOOP
  SELECT * INTO STRICT sub FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A additional correction race subscriber '||n,
   '0000000'||n,NULL,NULL,'residential',gen_random_uuid(),9999);
  IF sub.subscriber_id IS NULL OR sub.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_CORRECTION_RACE_SUBSCRIBER'; END IF;
 END LOOP;
END $subscriber$;
RESET ROLE;
DO $reviewer$
DECLARE tenant bigint; auth_id uuid:=gen_random_uuid(); reviewer bigint;
BEGIN
 SELECT id INTO STRICT tenant FROM public.tenants WHERE slug='cba-correction-race-fixture';
 INSERT INTO auth.users(id,email,aud,role) VALUES(auth_id,'cba-correction-race-checker@example.invalid','authenticated','authenticated');
 INSERT INTO public.users(auth_user_id,name,email,role,account_status)
 VALUES(auth_id,'CB-A correction checker','cba-correction-race-checker@example.invalid','user','active') ON CONFLICT(auth_user_id) DO NOTHING;
 SELECT id INTO STRICT reviewer FROM public.users WHERE auth_user_id=auth_id;
 INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status) VALUES(tenant,reviewer,'owner',true,'active');
END $reviewer$;
SET LOCAL ROLE service_role;
DO $opening_and_requests$
DECLARE tenant bigint; site bigint; maker bigint; checker bigint; account bigint; subscriber bigint;
 -- Give the two synthetic previous-month sources an earlier zero opening.
 cutoff date:=((date_trunc('month',now() AT TIME ZONE 'Asia/Gaza')-interval '1 month')::date-1);
 older_at timestamptz:=((date_trunc('month',now() AT TIME ZONE 'Asia/Gaza')-interval '15 days') AT TIME ZONE 'Asia/Gaza');
 dated_payment bigint; dated_at timestamptz;
 opening jsonb; opened jsonb; posted jsonb; requested jsonb; rec record; op uuid; amount numeric;
 invoice bigint; adjustment bigint; applied record; refund record; apply_op uuid; n integer;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-correction-race-fixture';
 SELECT id INTO STRICT maker FROM public.users WHERE email='cba-correction-race-maker@example.invalid';
 SELECT id INTO STRICT checker FROM public.users WHERE email='cba-correction-race-checker@example.invalid';
 SELECT id INTO STRICT account FROM public.company_accounts WHERE tenant_id=tenant AND name='CB-A receipt cash';
 IF public.powerhub_financial_gl_zero_opening_preflight(tenant,site,cutoff) IS DISTINCT FROM true THEN RAISE EXCEPTION 'CB_A_CORRECTION_RACE_OPENING_PRECONDITION'; END IF;
 opening:=public.powerhub_financial_gl_opening_create(tenant,site,maker,cutoff,'ZERO-OPENING:CB-A-CORRECTION-RACE','Synthetic correction race opening','cba-correction-race-opening','[]'::jsonb);
 opened:=public.powerhub_financial_gl_opening_post(tenant,site,(opening->>'openingId')::bigint,checker);
 IF opened->>'status' IS DISTINCT FROM 'posted' OR (opened->>'zeroOpening')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'CB_A_CORRECTION_RACE_OPENING'; END IF;
 FOR n IN 1..2 LOOP
  SELECT id INTO STRICT subscriber FROM public.subscribers WHERE tenant_id=tenant AND site_id=site AND phone=CASE n WHEN 1 THEN '0000000931' ELSE '0000000932' END;
  op:=CASE n WHEN 1 THEN 'cba00000-0000-4000-8000-000000000931'::uuid ELSE 'cba00000-0000-4000-8000-000000000932'::uuid END;
  amount:=CASE n WHEN 1 THEN 31 ELSE 32 END;
  SELECT * INTO STRICT rec FROM public.powerhub_record_security_deposit_receipt(tenant,site,maker,subscriber,'CBA-CR-RECEIPT-'||n,amount,account,'cash',NULL,gen_random_uuid());
  IF n=1 THEN
   EXECUTE 'RESET ROLE';
   dated_payment:=rec.payment_id; dated_at:=older_at;
   UPDATE public.payments p SET paid_at=dated_at WHERE p.tenant_id=tenant AND p.site_id=site AND p.id=dated_payment;
   IF NOT FOUND THEN RAISE EXCEPTION 'CB_A_CROSS_PERIOD_PAYMENT_NOT_FOUND'; END IF;
   UPDATE public.account_transactions a SET occurred_at=dated_at WHERE a.tenant_id=tenant AND a.site_id=site AND a.related_payment_id=dated_payment;
   IF NOT FOUND THEN RAISE EXCEPTION 'CB_A_CROSS_PERIOD_CASH_NOT_FOUND'; END IF;
   UPDATE public.subscriber_balance_ledger l SET created_at=dated_at WHERE l.tenant_id=tenant AND l.site_id=site AND l.payment_id=dated_payment AND l.balance_type='security_deposit';
   IF NOT FOUND THEN RAISE EXCEPTION 'CB_A_CROSS_PERIOD_LEDGER_NOT_FOUND'; END IF;
   EXECUTE 'SET LOCAL ROLE service_role';
  END IF;
  posted:=public.powerhub_financial_gl_post_source(tenant,site,'payment',rec.payment_id,checker);
  requested:=public.powerhub_cba_deposit_receipt_correction_request(tenant,site,rec.payment_id,maker,op,'Synthetic concurrent duplicate receipt correction','CB-A-RACE-REFUND-'||op::text);
  IF posted->>'status' IS DISTINCT FROM 'posted' OR requested->>'status' IS DISTINCT FROM 'pending_review'
  THEN RAISE EXCEPTION 'CB_A_CORRECTION_RACE_REQUEST'; END IF;
 END LOOP;
 -- Distinct subscribers for the two recovery and two noncash approval races.
 FOR n IN 933..936 LOOP
  SELECT id INTO STRICT subscriber FROM public.subscribers WHERE tenant_id=tenant AND site_id=site AND phone='0000000'||n;
  op:=('cba00000-0000-4000-8000-000000000'||n)::uuid;
  amount:=n-900;
  SELECT * INTO STRICT rec FROM public.powerhub_record_security_deposit_receipt(tenant,site,maker,subscriber,
   'CBA-CR-RECEIPT-'||n,amount,account,'cash',NULL,gen_random_uuid());
  IF n=933 THEN
   EXECUTE 'RESET ROLE';
   dated_payment:=rec.payment_id; dated_at:=older_at;
   UPDATE public.payments p SET paid_at=dated_at WHERE p.tenant_id=tenant AND p.site_id=site AND p.id=dated_payment;
   IF NOT FOUND THEN RAISE EXCEPTION 'CB_A_CROSS_PERIOD_PAYMENT_NOT_FOUND'; END IF;
   UPDATE public.account_transactions a SET occurred_at=dated_at WHERE a.tenant_id=tenant AND a.site_id=site AND a.related_payment_id=dated_payment;
   IF NOT FOUND THEN RAISE EXCEPTION 'CB_A_CROSS_PERIOD_CASH_NOT_FOUND'; END IF;
   UPDATE public.subscriber_balance_ledger l SET created_at=dated_at WHERE l.tenant_id=tenant AND l.site_id=site AND l.payment_id=dated_payment AND l.balance_type='security_deposit';
   IF NOT FOUND THEN RAISE EXCEPTION 'CB_A_CROSS_PERIOD_LEDGER_NOT_FOUND'; END IF;
   EXECUTE 'SET LOCAL ROLE service_role';
  END IF;
  posted:=public.powerhub_financial_gl_post_source(tenant,site,'payment',rec.payment_id,checker);
  IF posted->>'status' IS DISTINCT FROM 'posted' THEN RAISE EXCEPTION 'CB_A_CORRECTION_RACE_RECEIPT_POST'; END IF;
  IF n<=934 THEN
   SELECT * INTO STRICT refund FROM public.powerhub_refund_subscriber_security_deposit(tenant,site,maker,subscriber,amount,
    'CBA-CR-REFUND-'||n,account,'cash',NULL,gen_random_uuid(),false);
   IF refund.payment_id IS NULL OR refund.refunded_amount IS DISTINCT FROM amount OR refund.applied_to_invoices IS DISTINCT FROM 0::numeric
   THEN RAISE EXCEPTION 'CB_A_CORRECTION_RACE_REFUND'; END IF;
   IF n=933 THEN
   EXECUTE 'RESET ROLE';
   dated_payment:=refund.payment_id; dated_at:=older_at+interval '1 hour';
   UPDATE public.payments p SET paid_at=dated_at WHERE p.tenant_id=tenant AND p.site_id=site AND p.id=dated_payment;
   IF NOT FOUND THEN RAISE EXCEPTION 'CB_A_CROSS_PERIOD_PAYMENT_NOT_FOUND'; END IF;
   UPDATE public.account_transactions a SET occurred_at=dated_at WHERE a.tenant_id=tenant AND a.site_id=site AND a.related_payment_id=dated_payment;
   IF NOT FOUND THEN RAISE EXCEPTION 'CB_A_CROSS_PERIOD_CASH_NOT_FOUND'; END IF;
   UPDATE public.subscriber_balance_ledger l SET created_at=dated_at WHERE l.tenant_id=tenant AND l.site_id=site AND l.payment_id=dated_payment AND l.balance_type='security_deposit';
   IF NOT FOUND THEN RAISE EXCEPTION 'CB_A_CROSS_PERIOD_LEDGER_NOT_FOUND'; END IF;
   EXECUTE 'SET LOCAL ROLE service_role';
   END IF;
   IF n=933 AND NOT EXISTS (
    SELECT 1 FROM public.subscriber_balance_ledger debit
    JOIN public.subscriber_balance_ledger credit ON credit.id=debit.source_ledger_id
    JOIN public.financial_gl_entries e ON e.tenant_id=credit.tenant_id AND e.site_id=credit.site_id
      AND e.source_type='payment' AND e.source_id=credit.payment_id::text AND e.source_revision=1
    WHERE debit.tenant_id=tenant AND debit.site_id=site AND debit.subscriber_id=subscriber
      AND debit.payment_id=refund.payment_id AND debit.direction='debit'
      AND credit.tenant_id=tenant AND credit.site_id=site AND credit.subscriber_id=subscriber
      AND credit.payment_id=rec.payment_id AND credit.direction='credit'
      AND debit.created_at=older_at+interval '1 hour' AND credit.created_at=older_at
      AND e.period=to_char(older_at AT TIME ZONE 'Asia/Gaza','YYYY-MM')
   ) THEN RAISE EXCEPTION 'CB_A_CROSS_PERIOD_REFUND_FIXTURE_CHRONOLOGY'; END IF;
   posted:=public.powerhub_financial_gl_post_source(tenant,site,'payment',refund.payment_id,checker);
   requested:=public.powerhub_cba_deposit_refund_recovery_request(tenant,site,refund.payment_id,maker,op,
    'Synthetic concurrent confirmed returned funds','CBA-CR-RETURN-'||n);
  ELSE
   INSERT INTO public.invoices(tenant_id,site_id,subscriber_id,invoice_no,billing_period,due_date,
    previous_reading,current_reading,consumption_kwh,price_per_kwh,total_amount,paid_amount,balance_due,
    status,created_by_user_id,cycle_start_at,cycle_end_at,tax_amount,credit_applied_amount)
   VALUES(tenant,site,subscriber,'CBA-CR-INVOICE-'||n,to_char(now(),'YYYY-MM'),now()+interval '10 days',
    10,20,10,8,80,0,80,'issued',maker,now()-interval '1 hour',now(),0,0) RETURNING id INTO invoice;
   posted:=public.powerhub_financial_gl_post_source(tenant,site,'invoice',invoice,checker);
   IF posted->>'status' IS DISTINCT FROM 'posted' THEN RAISE EXCEPTION 'CB_A_CORRECTION_RACE_INVOICE_POST'; END IF;
   apply_op:=gen_random_uuid();
   SELECT * INTO STRICT applied FROM public.powerhub_refund_subscriber_security_deposit(tenant,site,maker,subscriber,amount,
    'CBA-CR-APPLICATION-'||n,account,'cash',NULL,apply_op,false);
   IF applied.payment_id IS NOT NULL OR applied.applied_to_invoices IS DISTINCT FROM amount OR applied.refunded_amount IS DISTINCT FROM 0::numeric
   THEN RAISE EXCEPTION 'CB_A_CORRECTION_RACE_APPLICATION'; END IF;
   SELECT b.id INTO STRICT adjustment FROM public.billing_adjustments b
   WHERE b.tenant_id=tenant AND b.site_id=site AND b.invoice_id=invoice AND b.adjustment_type='security_deposit_applied'
    AND b.metadata->>'operationId'=apply_op::text;
   posted:=public.powerhub_financial_gl_post_source(tenant,site,'deposit_application',adjustment,checker);
   requested:=public.powerhub_cba_deposit_application_correction_request(tenant,site,adjustment,maker,op,'Synthetic concurrent application reversal');
  END IF;
  IF posted->>'status' IS DISTINCT FROM 'posted' OR requested->>'status' IS DISTINCT FROM 'pending_review'
  THEN RAISE EXCEPTION 'CB_A_CORRECTION_RACE_ADDITIONAL_REQUEST'; END IF;
 END LOOP;
END $opening_and_requests$;
RESET ROLE;
COMMIT;
\echo PR359_CBA_CORRECTION_RACE_FIXTURE_READY
