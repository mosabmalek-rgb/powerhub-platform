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
  PERFORM public.powerhub_cba_quick_deposit_intent(tenant,site,actor,second_op,'ack');
  SELECT * INTO STRICT r FROM public.powerhub_cba_quick_deposit_intent(tenant,site,actor,NULL,'pending');
  IF r.outcome <> 'none' THEN RAISE EXCEPTION 'receipt acknowledgement did not free scope'; END IF;
  IF (SELECT count(*) FROM public.payments p WHERE p.client_operation_id=second_op::text) <> 1
  THEN RAISE EXCEPTION 'receipt duplicate or missing'; END IF;
END;
$test$;
ROLLBACK;
\echo PR359_CBA_QUICK_DEPOSIT_INTENT_STATE_PASS
