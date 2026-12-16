-- Fresh sources only. Requests and approval must be created by the application
-- HTTP adapter, not by this fixture. Disposable independent clone only.
BEGIN;
DO $guard$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR pg_is_in_recovery() THEN RAISE EXCEPTION 'CB_A_TRPC_FRESH_DISPOSABLE_ONLY'; END IF;
END $guard$;
DO $wallet$
DECLARE t bigint; s bigint; a bigint;
BEGIN
 SELECT x.id,y.id INTO STRICT t,s FROM public.tenants x JOIN public.sites y ON y.tenant_id=x.id WHERE x.slug='cba-correction-race-fixture';
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active)
 VALUES(t,'CB-A fresh correction wallet','jawwal_pay',0,'#64748b',true) RETURNING id INTO a;
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(t,a,s);
END $wallet$;
SET LOCAL ROLE service_role;
DO $sources$
DECLARE tenant bigint; site bigint; maker bigint; checker bigint; account bigint; wallet bigint; receipt_account bigint; receipt_method text;
 sub record; rec record; refund record; applied record; posted jsonb;
 invoice bigint; adjustment bigint; apply_op uuid; n integer; amount numeric;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-correction-race-fixture';
 SELECT id INTO STRICT maker FROM public.users WHERE email='cba-correction-race-maker@example.invalid';
 SELECT id INTO STRICT checker FROM public.users WHERE email='cba-correction-race-checker@example.invalid';
 SELECT id INTO STRICT account FROM public.company_accounts WHERE tenant_id=tenant AND name='CB-A receipt cash';
 SELECT id INTO STRICT wallet FROM public.company_accounts WHERE tenant_id=tenant AND name='CB-A fresh correction wallet';
 IF EXISTS(SELECT 1 FROM public.subscribers s WHERE s.tenant_id=tenant AND s.phone IN ('0000000941','0000000942','0000000943'))
 THEN RAISE EXCEPTION 'CB_A_TRPC_FRESH_SOURCE_COLLISION'; END IF;
 FOR n IN 941..943 LOOP
  amount:=n-900;
  receipt_account:=CASE WHEN n=942 THEN wallet ELSE account END;
  receipt_method:=CASE WHEN n=942 THEN 'jawwal_pay' ELSE 'cash' END;
  SELECT * INTO STRICT sub FROM public.powerhub_create_subscriber(tenant,site,maker,'CB-A HTTP fresh '||n,
   '0000000'||n,NULL,NULL,'residential',gen_random_uuid(),9999);
  IF sub.subscriber_id IS NULL OR sub.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_TRPC_FRESH_SUBSCRIBER'; END IF;
  SELECT * INTO STRICT rec FROM public.powerhub_record_security_deposit_receipt(tenant,site,maker,sub.subscriber_id,
   'CBA-HTTP-FRESH-RECEIPT-'||n,amount,receipt_account,receipt_method,NULL,gen_random_uuid());
  posted:=public.powerhub_financial_gl_post_source(tenant,site,'payment',rec.payment_id,checker);
  IF posted->>'status' IS DISTINCT FROM 'posted' THEN RAISE EXCEPTION 'CB_A_TRPC_FRESH_RECEIPT_POST'; END IF;
  IF n=942 THEN
   SELECT * INTO STRICT refund FROM public.powerhub_refund_subscriber_security_deposit(tenant,site,maker,sub.subscriber_id,amount,
    'CBA-HTTP-FRESH-REFUND-'||n,receipt_account,receipt_method,NULL,gen_random_uuid(),false);
   IF refund.payment_id IS NULL OR refund.refunded_amount IS DISTINCT FROM amount OR refund.applied_to_invoices IS DISTINCT FROM 0::numeric
   THEN RAISE EXCEPTION 'CB_A_TRPC_FRESH_REFUND'; END IF;
   posted:=public.powerhub_financial_gl_post_source(tenant,site,'payment',refund.payment_id,checker);
   IF posted->>'status' IS DISTINCT FROM 'posted' THEN RAISE EXCEPTION 'CB_A_TRPC_FRESH_REFUND_POST'; END IF;
  ELSIF n=943 THEN
   INSERT INTO public.invoices(tenant_id,site_id,subscriber_id,invoice_no,billing_period,due_date,
    previous_reading,current_reading,consumption_kwh,price_per_kwh,total_amount,paid_amount,balance_due,
    status,created_by_user_id,cycle_start_at,cycle_end_at,tax_amount,credit_applied_amount)
   VALUES(tenant,site,sub.subscriber_id,'CBA-HTTP-FRESH-INVOICE-943',to_char(now(),'YYYY-MM'),now()+interval '10 days',
    10,20,10,8,80,0,80,'issued',maker,now()-interval '1 hour',now(),0,0) RETURNING id INTO invoice;
   posted:=public.powerhub_financial_gl_post_source(tenant,site,'invoice',invoice,checker);
   IF posted->>'status' IS DISTINCT FROM 'posted' THEN RAISE EXCEPTION 'CB_A_TRPC_FRESH_INVOICE_POST'; END IF;
   apply_op:=gen_random_uuid();
   SELECT * INTO STRICT applied FROM public.powerhub_refund_subscriber_security_deposit(tenant,site,maker,sub.subscriber_id,amount,
    'CBA-HTTP-FRESH-APPLICATION-943',account,'cash',NULL,apply_op,false);
   IF applied.payment_id IS NOT NULL OR applied.applied_to_invoices IS DISTINCT FROM amount OR applied.refunded_amount IS DISTINCT FROM 0::numeric
   THEN RAISE EXCEPTION 'CB_A_TRPC_FRESH_APPLICATION'; END IF;
   SELECT b.id INTO STRICT adjustment FROM public.billing_adjustments b
   WHERE b.tenant_id=tenant AND b.site_id=site AND b.invoice_id=invoice AND b.adjustment_type='security_deposit_applied'
    AND b.metadata->>'operationId'=apply_op::text;
   posted:=public.powerhub_financial_gl_post_source(tenant,site,'deposit_application',adjustment,checker);
   IF posted->>'status' IS DISTINCT FROM 'posted' THEN RAISE EXCEPTION 'CB_A_TRPC_FRESH_APPLICATION_POST'; END IF;
  END IF;
 END LOOP;
END $sources$;
RESET ROLE;
COMMIT;
