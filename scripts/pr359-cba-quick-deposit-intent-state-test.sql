-- Disposable only. Requires :tenant, :site, :actor, :subscriber, :cash_account,
-- a fixture with no unresolved intent in that scope and an unlocked period.
\set ON_ERROR_STOP on
BEGIN;
SELECT pg_catalog.set_config('cba.fixture.tenant', :'tenant',true),
       pg_catalog.set_config('cba.fixture.site', :'site',true),
       pg_catalog.set_config('cba.fixture.actor', :'actor',true),
       pg_catalog.set_config('cba.fixture.other_actor', :'other_actor',true),
       pg_catalog.set_config('cba.fixture.subscriber', :'subscriber',true),
       pg_catalog.set_config('cba.fixture.account', :'cash_account',true);
DO $test$
DECLARE
  tenant bigint:=pg_catalog.current_setting('cba.fixture.tenant')::bigint;
  site bigint:=pg_catalog.current_setting('cba.fixture.site')::bigint;
  other_actor bigint:=pg_catalog.current_setting('cba.fixture.other_actor')::bigint;
  actor bigint:=pg_catalog.current_setting('cba.fixture.actor')::bigint;
  body jsonb:=pg_catalog.jsonb_build_object('subscriberId',pg_catalog.current_setting('cba.fixture.subscriber')::bigint,
    'accountId',pg_catalog.current_setting('cba.fixture.account')::bigint,'method','cash','amount',1.13);
  first_op uuid:=pg_catalog.gen_random_uuid();
  second_op uuid:=pg_catalog.gen_random_uuid();
  r record;
  expected bigint;
  sig text:='public.powerhub_cba_quick_deposit_intent(bigint,bigint,bigint,uuid,text,jsonb)';
BEGIN
  IF pg_catalog.has_function_privilege('anon',sig,'EXECUTE')
     OR pg_catalog.has_function_privilege('authenticated',sig,'EXECUTE')
     OR NOT pg_catalog.has_function_privilege('service_role',sig,'EXECUTE')
  THEN RAISE EXCEPTION 'unexpected execute grant'; END IF;
  SELECT * INTO STRICT r FROM public.powerhub_cba_quick_deposit_intent(tenant,site,actor,NULL,'pending');
  IF r.outcome <> 'none' OR r.operation_id IS NOT NULL THEN RAISE EXCEPTION 'not empty'; END IF;
  PERFORM public.powerhub_cba_quick_deposit_intent(tenant,site,actor,first_op,'enroll',body);
  PERFORM public.powerhub_cba_quick_deposit_intent(tenant,site,actor,first_op,'enroll',body);
  BEGIN
    PERFORM public.powerhub_cba_quick_deposit_intent(tenant,site,other_actor,first_op,'cancel');
    RAISE EXCEPTION 'same-site other actor cancelled enrolled UUID';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
    IF SQLERRM <> 'QUICK_DEPOSIT_INTENT_SCOPE' THEN RAISE; END IF;
  END;
  SELECT * INTO STRICT r FROM public.powerhub_cba_quick_deposit_intent(tenant,site,other_actor,NULL,'pending');
  IF r.outcome <> 'none' OR r.operation_id IS NOT NULL THEN RAISE EXCEPTION 'other actor saw enrolled UUID'; END IF;
  BEGIN
    PERFORM public.powerhub_cba_quick_deposit_intent(tenant,site,actor,first_op,'enroll',body||'{"amount":2.13}'::jsonb);
    RAISE EXCEPTION 'changed enrollment accepted';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
    IF SQLERRM <> 'QUICK_DEPOSIT_INTENT_CONFLICT' THEN RAISE; END IF;
  END;
  SELECT * INTO STRICT r FROM public.powerhub_cba_quick_deposit_intent(tenant,site,actor,first_op,'cancel');
  IF r.outcome <> 'cancelled' OR r.payment_id IS NOT NULL THEN RAISE EXCEPTION 'not cancelled'; END IF;
  SELECT * INTO STRICT r FROM public.powerhub_cba_quick_deposit_intent(tenant,site,actor,first_op,'submit');
  IF r.outcome <> 'cancelled' OR EXISTS (SELECT 1 FROM public.payments p WHERE p.client_operation_id=first_op::text)
  THEN RAISE EXCEPTION 'submit after cancellation posted'; END IF;

  PERFORM public.powerhub_cba_quick_deposit_intent(tenant,site,actor,second_op,'enroll',body);
  SELECT * INTO STRICT r FROM public.powerhub_cba_quick_deposit_intent(tenant,site,actor,second_op,'submit');
  expected := r.payment_id;
  IF r.outcome <> 'posted' OR expected IS NULL THEN RAISE EXCEPTION 'not posted'; END IF;
  SELECT * INTO STRICT r FROM public.powerhub_cba_quick_deposit_intent(tenant,site,actor,NULL,'pending');
  IF r.outcome <> 'posted' OR r.operation_id <> second_op OR r.payment_id <> expected
  THEN RAISE EXCEPTION 'lost confirmation not recoverable by scope'; END IF;
  BEGIN
    PERFORM public.powerhub_cba_quick_deposit_intent(tenant,site,actor,pg_catalog.gen_random_uuid(),'enroll',body);
    RAISE EXCEPTION 'second unresolved enrollment accepted';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  SELECT * INTO STRICT r FROM public.powerhub_cba_quick_deposit_intent(tenant,site,actor,second_op,'cancel');
  IF r.outcome <> 'posted' OR r.payment_id <> expected THEN RAISE EXCEPTION 'cancel replaced a receipt'; END IF;
  BEGIN
    UPDATE public.offline_sync_operations SET request_fingerprint='fixture-wrong-request'
    WHERE client_operation_id=second_op::text AND tenant_id=tenant AND user_id=actor;
    PERFORM public.powerhub_cba_quick_deposit_intent(tenant,site,actor,second_op,'ack');
    RAISE EXCEPTION 'different request fingerprint acknowledged';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
    IF SQLERRM <> 'QUICK_DEPOSIT_INTENT_INCONSISTENT' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE public.offline_sync_operations SET response=pg_catalog.jsonb_build_object('paymentId',expected::text)
    WHERE client_operation_id=second_op::text AND tenant_id=tenant AND user_id=actor;
    PERFORM public.powerhub_cba_quick_deposit_intent(tenant,site,actor,second_op,'status');
    RAISE EXCEPTION 'string-typed payment reference confirmed';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
    IF SQLERRM <> 'QUICK_DEPOSIT_INTENT_INCONSISTENT' THEN RAISE; END IF;
  END;
  -- Inject duplicate original evidence in nested savepoints. Exception
  -- rollback leaves the valid receipt and its original rows untouched.
  BEGIN
    INSERT INTO public.account_transactions (tenant_id,site_id,account_id,transaction_type,amount,description,reference_no,related_payment_id,created_by_user_id,occurred_at)
     SELECT t.tenant_id,t.site_id,t.account_id,t.transaction_type,t.amount,t.description,t.reference_no,t.related_payment_id,t.created_by_user_id,t.occurred_at
     FROM public.account_transactions t WHERE t.related_payment_id=expected AND t.transaction_type='deposit';
    PERFORM public.powerhub_cba_quick_deposit_intent(tenant,site,actor,second_op,'ack');
    RAISE EXCEPTION 'duplicate cash movement acknowledged';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
    IF SQLERRM <> 'QUICK_DEPOSIT_INTENT_INCONSISTENT' THEN RAISE; END IF;
  END;
  BEGIN
    INSERT INTO public.subscriber_balance_ledger (tenant_id,site_id,subscriber_id,balance_type,entry_type,direction,amount,payment_id,idempotency_key,created_by_user_id,metadata)
     SELECT l.tenant_id,l.site_id,l.subscriber_id,l.balance_type,l.entry_type,l.direction,l.amount,l.payment_id,
            'fixture-duplicate:'||second_op::text,l.created_by_user_id,l.metadata
     FROM public.subscriber_balance_ledger l WHERE l.payment_id=expected AND l.balance_type='security_deposit' AND l.entry_type='receipt';
    PERFORM public.powerhub_cba_quick_deposit_intent(tenant,site,actor,second_op,'status');
    RAISE EXCEPTION 'duplicate liability reported confirmed';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
    IF SQLERRM <> 'QUICK_DEPOSIT_INTENT_INCONSISTENT' THEN RAISE; END IF;
  END;
  SELECT * INTO STRICT r FROM public.powerhub_cba_quick_deposit_intent(tenant,site,actor,NULL,'pending');
  IF r.outcome <> 'posted' OR r.payment_id <> expected
  THEN RAISE EXCEPTION 'duplicate witness changed the original receipt or freed the scope'; END IF;
  PERFORM public.powerhub_cba_quick_deposit_intent(tenant,site,actor,second_op,'ack');
  SELECT * INTO STRICT r FROM public.powerhub_cba_quick_deposit_intent(tenant,site,actor,NULL,'pending');
  IF r.outcome <> 'none' THEN RAISE EXCEPTION 'receipt acknowledgement did not free scope'; END IF;
  IF (SELECT count(*) FROM public.payments p WHERE p.client_operation_id=second_op::text) <> 1
  THEN RAISE EXCEPTION 'receipt duplicate or missing'; END IF;
END;
$test$;
ROLLBACK;
\echo PR359_CBA_QUICK_DEPOSIT_INTENT_STATE_PASS
