DO $fence_test$
DECLARE
 t bigint:=pg_catalog.current_setting('cba.fixture.tenant')::bigint;
 s bigint:=pg_catalog.current_setting('cba.fixture.site')::bigint;
 u bigint:=pg_catalog.current_setting('cba.fixture.actor')::bigint;
 sub bigint:=pg_catalog.current_setting('cba.fixture.subscriber')::bigint;
 a bigint:=pg_catalog.current_setting('cba.fixture.account')::bigint;
 prior uuid:=pg_catalog.gen_random_uuid(); dead uuid:=pg_catalog.gen_random_uuid();
 pending uuid:=pg_catalog.gen_random_uuid(); alias_id uuid; onboarding uuid:=pg_catalog.gen_random_uuid();
 signup uuid:=pg_catalog.gen_random_uuid(); signup_deposit uuid:=pg_catalog.gen_random_uuid();
 existing_id bigint; signup_id bigint; signup_payment_id bigint; result record;
 body jsonb:=pg_catalog.jsonb_build_object('subscriberId',sub,'accountId',a,'amount',1.13,'method','cash');
BEGIN
 IF pg_catalog.has_function_privilege('service_role','private.cba_post_security_deposit_receipt(bigint,bigint,bigint,bigint,text,numeric,bigint,text,text,uuid)','EXECUTE') THEN
  RAISE EXCEPTION 'private implementation exposed'; END IF;
 SELECT payment_id INTO STRICT existing_id FROM private.cba_post_security_deposit_receipt(t,s,u,sub,'DEP-'||prior,1.13,a,'cash',NULL,prior);
 SET LOCAL ROLE service_role;
 SELECT * INTO STRICT result FROM public.powerhub_record_security_deposit_receipt(t,s,u,sub,'DEP-'||prior,1.13,a,'cash',NULL,prior);
 IF result.payment_id<>existing_id OR result.replayed IS DISTINCT FROM true THEN RAISE EXCEPTION 'legacy exact replay failed'; END IF;
 BEGIN
  PERFORM public.powerhub_record_security_deposit_receipt(t,s,u,sub,'DEP-'||prior,2.13,a,'cash',NULL,prior);
  RAISE EXCEPTION 'legacy changed replay accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SECURITY_DEPOSIT_OPERATION_CONFLICT' THEN RAISE; END IF; END;
 PERFORM public.powerhub_cba_quick_deposit_intent(t,s,u,dead,'enroll',body);
 PERFORM public.powerhub_cba_quick_deposit_intent(t,s,u,dead,'cancel');
 PERFORM public.powerhub_cba_quick_deposit_intent(t,s,u,pending,'enroll',body);
 FOR alias_id IN SELECT * FROM unnest(ARRAY[dead,pending]) LOOP
  BEGIN
   PERFORM public.powerhub_record_security_deposit_receipt(t,s,u,sub,'DEP-20261224-A11A5001',1.13,a,'cash',NULL,alias_id);
   RAISE EXCEPTION 'intent UUID accepted through ordinary receipt alias';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
   IF SQLERRM<>'CBA_LEGACY_QUICK_DEPOSIT_REPLAY_ONLY' THEN RAISE; END IF;
  END;
 END LOOP;
 RESET ROLE;
 IF EXISTS (SELECT 1 FROM public.payments WHERE client_operation_id IN(dead::text,pending::text))
 OR EXISTS (SELECT 1 FROM public.offline_sync_operations WHERE client_operation_id IN(dead::text,pending::text))
 THEN RAISE EXCEPTION 'intent UUID alias denial left receipt state'; END IF;
 SET LOCAL ROLE service_role;
 FOR dead IN SELECT * FROM unnest(ARRAY[dead,pending,pg_catalog.gen_random_uuid()]) LOOP
  BEGIN
   PERFORM public.powerhub_record_security_deposit_receipt(t,s,u,sub,'DEP-'||dead,1.13,a,'cash',NULL,dead);
   RAISE EXCEPTION 'new or cancelled direct quick receipt accepted';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'CBA_LEGACY_QUICK_DEPOSIT_REPLAY_ONLY' THEN RAISE; END IF; END;
 END LOOP;
 BEGIN
  PERFORM public.powerhub_record_security_deposit_receipt(t,s,u,sub,pg_catalog.upper('DEP-'||prior),1.13,a,'cash',NULL,pending);
  RAISE EXCEPTION 'reserved namespace with mismatched UUID accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'CBA_LEGACY_QUICK_DEPOSIT_REPLAY_ONLY' THEN RAISE; END IF; END;
 SELECT * INTO STRICT result FROM public.powerhub_cba_quick_deposit_intent(t,s,u,pending,'submit');
 IF result.outcome<>'posted' OR result.payment_id IS NULL THEN RAISE EXCEPTION 'private submit failed'; END IF;
 SELECT * INTO STRICT result FROM public.powerhub_record_security_deposit_receipt(t,s,u,sub,'DEP-20261223-F17E570A',1.13,a,'cash',NULL,onboarding);
 IF result.payment_id IS NULL OR result.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'onboarding payment number denied'; END IF;
 BEGIN
  PERFORM public.powerhub_cba_quick_deposit_intent(t,s,u,onboarding,'enroll',body);
  RAISE EXCEPTION 'ordinary receipt UUID accepted for a new intent';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'QUICK_DEPOSIT_INTENT_INCONSISTENT' THEN RAISE; END IF; END;
 -- A stale/misrouted caller using the reserved quick namespace must
 -- not leave a subscriber, and must be retryable with the ordinary number.
 BEGIN
  PERFORM public.powerhub_create_subscriber_with_security_deposit(
   t,s,u,'CB-A Fenced Signup Deposit','0590000982','','','residential',signup,9999,NULL,NULL,NULL,NULL,false,
   NULL,NULL,NULL,1.13,a,'cash',pg_catalog.upper('DEP-'||signup_deposit),NULL,signup_deposit);
  RAISE EXCEPTION 'signup used the reserved quick receipt namespace';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM<>'CBA_LEGACY_QUICK_DEPOSIT_REPLAY_ONLY' THEN RAISE; END IF;
 END;
 RESET ROLE;
 IF EXISTS (SELECT 1 FROM public.subscribers WHERE tenant_id=t AND site_id=s AND phone='0590000982')
 OR EXISTS (SELECT 1 FROM public.payments WHERE tenant_id=t AND site_id=s AND client_operation_id=signup_deposit::text)
 THEN RAISE EXCEPTION 'reserved namespace rejection left signup state'; END IF;
 SET LOCAL ROLE service_role;
 -- Use the actual installed composite RPC with the server's ordinary signup namespace.
 SELECT * INTO STRICT result FROM public.powerhub_create_subscriber_with_security_deposit(t,s,u,'CB-A Fenced Signup Deposit','0590000982','','','residential',signup,9999,NULL,NULL,NULL,NULL,false,NULL,NULL,NULL,1.13,a,'cash','DEP-20261224-F17E570B',NULL,signup_deposit);
 IF result.subscriber_id IS NULL OR result.security_deposit_payment_id IS NULL OR result.replayed IS DISTINCT FROM false
 THEN RAISE EXCEPTION 'signup composite failed under quick replay fence'; END IF;
 signup_id:=result.subscriber_id; signup_payment_id:=result.security_deposit_payment_id;
 SELECT * INTO STRICT result FROM public.powerhub_create_subscriber_with_security_deposit(t,s,u,'CB-A Fenced Signup Deposit','0590000982','','','residential',signup,9999,NULL,NULL,NULL,NULL,false,NULL,NULL,NULL,1.13,a,'cash','DEP-20261224-F17E570B',NULL,signup_deposit);
 IF result.subscriber_id IS DISTINCT FROM signup_id OR result.security_deposit_payment_id IS DISTINCT FROM signup_payment_id OR result.replayed IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'signup composite replay failed under quick replay fence'; END IF;
 RESET ROLE;
 IF (SELECT count(*) FROM public.subscribers WHERE tenant_id=t AND site_id=s AND phone='0590000982')<>1
 OR (SELECT count(*) FROM public.payments WHERE tenant_id=t AND site_id=s AND subscriber_id=signup_id AND payment_purpose='security_deposit' AND id=signup_payment_id AND amount=1.13 AND invoice_id IS NULL)<>1
 OR (SELECT count(*) FROM public.payments WHERE tenant_id=t AND site_id=s AND subscriber_id=signup_id)<>1
 OR (SELECT count(*) FROM public.account_transactions WHERE tenant_id=t AND related_payment_id=signup_payment_id)<>1
 OR (SELECT count(*) FROM public.account_transactions WHERE tenant_id=t AND site_id=s AND related_payment_id=signup_payment_id AND account_id=a AND amount=1.13 AND transaction_type='deposit')<>1
 OR (SELECT count(*) FROM public.subscriber_balance_ledger WHERE tenant_id=t AND site_id=s AND subscriber_id=signup_id AND payment_id=signup_payment_id AND balance_type='security_deposit' AND entry_type='receipt' AND amount=1.13)<>1
 OR EXISTS (SELECT 1 FROM public.notification_messages WHERE tenant_id=t AND subscriber_id=signup_id)
 THEN RAISE EXCEPTION 'signup fence witness accounting mismatch'; END IF;
 RAISE NOTICE 'PR359_CBA_QUICK_INTENT_RECEIPT_UUID_FENCE_PASS ordinary_alias_denied=true ordinary_first_intent_denied=true private_submit_allowed=true disposable_only=true';
END $fence_test$;
