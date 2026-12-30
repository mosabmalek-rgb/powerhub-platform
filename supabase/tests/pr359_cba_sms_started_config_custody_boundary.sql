-- Include after existing $after$ proof and before ROLLBACK in the same
-- disposable transaction. No actual provider request or account credentials.
-- Legacy 1st overlay demonstrably allows rotation after lease expiry even
-- while a provider-start marker remains unresolved; roll that mutation back.
SET LOCAL ROLE service_role;
DO $legacy_expiry$
DECLARE t bigint; actor bigint; n bigint; before_account jsonb; before_message jsonb;
 a_count bigint; started boolean;
BEGIN
 SELECT id INTO STRICT t FROM public.tenants WHERE slug='cba-a2-vis-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-baseline-author@example.invalid'
  AND account_status='active' AND platform_role='platform_admin';
 SELECT id INTO STRICT n FROM public.notification_messages WHERE tenant_id=t
  AND operation_key='cba-disposable-provider-config-lease';
 SELECT to_jsonb(a) INTO STRICT before_account FROM public.tenant_tweetsms_accounts a WHERE a.tenant_id=t;
 SELECT to_jsonb(m) INTO STRICT before_message FROM public.notification_messages m WHERE m.id=n;
 SELECT count(*) INTO a_count FROM public.audit_logs a WHERE a.tenant_id=t;
 BEGIN
  UPDATE public.tenant_tweetsms_accounts SET sms_dispatch_lease_notification_id=n,
   sms_dispatch_lease_until=clock_timestamp()+interval '10 minutes' WHERE tenant_id=t;
  SELECT public.powerhub_mark_sms_provider_request_started(actor,n,1) INTO STRICT started;
  IF started IS DISTINCT FROM true THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_LEGACY_START'; END IF;
  -- now() is stable for the whole outer fixture transaction. Force both
  -- clocks to observe the same expired lease without a wait.
  UPDATE public.tenant_tweetsms_accounts SET sms_dispatch_lease_until=least(now(),clock_timestamp())-interval '1 second' WHERE tenant_id=t;
  PERFORM * FROM public.powerhub_save_tenant_tweetsms_account(actor,t,'https://expiry-old.invalid',
   'fixture-expiry-legacy','fixture-expiry-legacy','LEGACY_EXPIRY',100,true);
  IF NOT EXISTS(SELECT FROM public.tenant_tweetsms_accounts a WHERE a.tenant_id=t AND a.sender_name='LEGACY_EXPIRY')
    OR NOT EXISTS(SELECT FROM public.notification_messages m WHERE m.id=n AND m.status='processing'
      AND m.provider_request_started_at IS NOT NULL)
  THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_LEGACY_NOT_REPRODUCED'; END IF;
  RAISE SQLSTATE 'ZC221';
 EXCEPTION WHEN SQLSTATE 'ZC221' THEN NULL;
 END;
 IF (SELECT to_jsonb(a) FROM public.tenant_tweetsms_accounts a WHERE a.tenant_id=t) IS DISTINCT FROM before_account
 OR (SELECT to_jsonb(m) FROM public.notification_messages m WHERE m.id=n) IS DISTINCT FROM before_message
 OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=t)<>a_count
 THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_LEGACY_ROLLBACK'; END IF;
 RAISE NOTICE 'PR359_CBA_SMS_STARTED_CUSTODY_LEGACY_EXPIRY_REPRODUCED unresolved_started_rotation=true rollback=true provider_calls=0';
END $legacy_expiry$;
RESET ROLE;
-- @CBA_SMS_STARTED_CONFIG_CUSTODY_CANDIDATE@
SET LOCAL ROLE service_role;
DO $custody$
DECLARE t bigint; other_t bigint; actor bigint; n bigint; started boolean; denied boolean;
 before_account jsonb; before_message jsonb; audit_before bigint; updated timestamptz; phase int; variant int;
BEGIN
 SELECT id INTO STRICT t FROM public.tenants WHERE slug='cba-a2-vis-fixture';
 SELECT id INTO STRICT other_t FROM public.tenants WHERE slug='cba-correction-race-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-baseline-author@example.invalid'
  AND account_status='active' AND platform_role='platform_admin';
 SELECT id INTO STRICT n FROM public.notification_messages WHERE tenant_id=t
  AND operation_key='cba-disposable-provider-config-lease';
 IF EXISTS(SELECT FROM public.tenant_tweetsms_accounts WHERE tenant_id=other_t)
 THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_OTHER_TENANT_COLLISION'; END IF;
 -- Begin before expiry, then expire account lease by wall clock while
 -- transaction timestamp remains fixed. No premature start marker is allowed.
 IF current_setting('transaction_isolation') IS DISTINCT FROM 'read committed' THEN
  RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_FIXTURE_ISOLATION'; END IF;
 IF clock_timestamp()<=now()+interval '2 milliseconds' THEN PERFORM pg_sleep(0.005); END IF;
 UPDATE public.tenant_tweetsms_accounts SET sms_dispatch_lease_notification_id=n,
  sms_dispatch_lease_until=clock_timestamp()-interval '1 millisecond' WHERE tenant_id=t;
 IF NOT EXISTS(SELECT FROM public.tenant_tweetsms_accounts a WHERE a.tenant_id=t
   AND a.sms_dispatch_lease_until>now() AND a.sms_dispatch_lease_until<clock_timestamp())
 THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_FIXTURE_CLOCK_BOUNDARY'; END IF;
 denied:=false;
 BEGIN
  SELECT public.powerhub_mark_sms_provider_request_started(actor,n,1) INTO STRICT started;
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM<>'SMS_DISPATCH_LEASE_LOST' THEN RAISE; END IF; denied:=true;
 END;
 IF NOT denied OR EXISTS(SELECT FROM public.notification_messages m WHERE m.id=n AND m.provider_request_started_at IS NOT NULL)
 THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_EXPIRED_START_ACCEPTED'; END IF;
 UPDATE public.tenant_tweetsms_accounts SET sms_dispatch_lease_until=clock_timestamp()+interval '10 minutes'
  WHERE tenant_id=t;
 SELECT public.powerhub_mark_sms_provider_request_started(actor,n,1) INTO STRICT started;
 IF started IS DISTINCT FROM true OR NOT EXISTS(SELECT FROM public.notification_messages m
   WHERE m.id=n AND m.provider_request_started_at IS NOT NULL)
 THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_VALID_START_DENIED'; END IF;
 -- Expire both leases. Reclaim uses now(), so choose an earlier timestamp
 -- than both clocks; subsequent guards must not rely on the stale pointer.
 UPDATE public.notification_messages SET lease_until=least(now(),clock_timestamp())-interval '1 second' WHERE id=n;
 UPDATE public.tenant_tweetsms_accounts SET sms_dispatch_lease_until=least(now(),clock_timestamp())-interval '1 second'
  WHERE tenant_id=t;
 FOR phase IN 1..2 LOOP
  IF phase=2 THEN
   PERFORM public.powerhub_reclaim_stale_sms_notifications(1000);
   IF NOT EXISTS(SELECT FROM public.notification_messages m WHERE m.id=n AND m.status='needs_review'
        AND m.provider_request_started_at IS NOT NULL)
    OR EXISTS(SELECT FROM public.tenant_tweetsms_accounts a WHERE a.tenant_id=t
        AND (a.sms_dispatch_lease_notification_id IS NOT NULL OR a.sms_dispatch_lease_until IS NOT NULL))
   THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_RECLAIM_UNEXPECTED'; END IF;
  END IF;
  SELECT to_jsonb(a),a.updated_at INTO STRICT before_account,updated FROM public.tenant_tweetsms_accounts a WHERE a.tenant_id=t;
  SELECT to_jsonb(m) INTO STRICT before_message FROM public.notification_messages m WHERE m.id=n;
  SELECT count(*) INTO audit_before FROM public.audit_logs a WHERE a.tenant_id=t;
  FOR variant IN 1..2 LOOP
   denied:=false;
   BEGIN
    IF variant=1 THEN
     PERFORM * FROM public.powerhub_save_tenant_tweetsms_account(actor,t,'https://new-expiry.invalid',
       'fixture-expiry-new','fixture-expiry-new','NEW_EXPIRY',100,true);
    ELSE
     PERFORM * FROM public.powerhub_record_tenant_tweetsms_test(actor,t,updated,false,NULL,'Synthetic failure');
    END IF;
   EXCEPTION WHEN SQLSTATE 'P0001' THEN
    IF SQLERRM<>'TWEETSMS_DISPATCH_LEASE_ACTIVE' THEN RAISE; END IF; denied:=true;
   END;
   IF NOT denied OR (SELECT to_jsonb(a) FROM public.tenant_tweetsms_accounts a WHERE a.tenant_id=t) IS DISTINCT FROM before_account
    OR (SELECT to_jsonb(m) FROM public.notification_messages m WHERE m.id=n) IS DISTINCT FROM before_message
    OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=t)<>audit_before
   THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_MUTATION: % %',phase,variant; END IF;
  END LOOP;
 END LOOP;
 -- Another active entitled tenant remains unaffected despite this tenant's
 -- unresolved attempt. The fixture saves synthetic configuration then tests it.
 PERFORM * FROM public.powerhub_save_tenant_tweetsms_account(actor,other_t,'https://other-expiry.invalid',
  'fixture-other-expiry','fixture-other-expiry','OTHER_EXPIRY',100,true);
 SELECT updated_at INTO STRICT updated FROM public.tenant_tweetsms_accounts WHERE tenant_id=other_t AND sender_name='OTHER_EXPIRY';
 PERFORM * FROM public.powerhub_record_tenant_tweetsms_test(actor,other_t,updated,true,10,NULL);
 IF NOT EXISTS(SELECT FROM public.tenant_tweetsms_accounts WHERE tenant_id=other_t AND sender_name='OTHER_EXPIRY'
  AND last_provider_balance=10 AND last_error IS NULL AND last_tested_at IS NOT NULL)
 THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_OTHER_TENANT_DENIED'; END IF;
 -- Explicit manual review remains the existing operator custody boundary;
 -- this is synthetic resolution, not evidence of any provider outcome.
 SELECT to_jsonb(m) INTO STRICT before_message FROM public.notification_messages m WHERE m.id=n;
 SELECT count(*) INTO audit_before FROM public.audit_logs a WHERE a.tenant_id=t;
 denied:=false;
 BEGIN
  PERFORM * FROM public.powerhub_resolve_sms_needs_review(-1,n,'submitted','unauthorized synthetic attempt');
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM<>'MESSAGING_PERMISSION_REQUIRED' THEN RAISE; END IF; denied:=true;
 END;
 IF NOT denied OR (SELECT to_jsonb(m) FROM public.notification_messages m WHERE m.id=n) IS DISTINCT FROM before_message
  OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=t)<>audit_before
 THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_UNAUTHORIZED_RESOLVE'; END IF;
 PERFORM * FROM public.powerhub_resolve_sms_needs_review(actor,n,'submitted','synthetic fixture review, no provider request');
 IF NOT EXISTS(SELECT FROM public.notification_messages m WHERE m.id=n AND m.status='submitted'
   AND m.provider_request_started_at IS NOT NULL)
 THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_RESOLUTION_BLOCKED'; END IF;
 IF (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=t)<>audit_before+1
  OR NOT EXISTS(SELECT FROM public.audit_logs a WHERE a.tenant_id=t AND a.entity_id=n::text
     AND a.action='sms_needs_review_resolved' AND a.metadata->>'resolution'='submitted')
 THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_RESOLUTION_AUDIT'; END IF;
 denied:=false;
 BEGIN
  PERFORM * FROM public.powerhub_resolve_sms_needs_review(actor,n,'failed','synthetic duplicate resolution');
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM<>'NOTIFICATION_REVIEW_REQUIRED' THEN RAISE; END IF; denied:=true;
 END;
 IF NOT denied OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=t)<>audit_before+1
 THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_DUPLICATE_RESOLVE'; END IF;
 PERFORM * FROM public.powerhub_save_tenant_tweetsms_account(actor,t,'https://resolved-expiry.invalid',
   'fixture-resolved-expiry','fixture-resolved-expiry','RESOLVED_EXPIRY',100,true);
 SELECT updated_at INTO STRICT updated FROM public.tenant_tweetsms_accounts WHERE tenant_id=t AND sender_name='RESOLVED_EXPIRY';
 PERFORM * FROM public.powerhub_record_tenant_tweetsms_test(actor,t,updated,true,10,NULL);
 IF NOT EXISTS(SELECT FROM public.tenant_tweetsms_accounts WHERE tenant_id=t AND sender_name='RESOLVED_EXPIRY'
  AND last_provider_balance=10 AND last_error IS NULL AND last_tested_at IS NOT NULL)
 THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_TERMINAL_RECONFIG_BLOCKED'; END IF;
 RAISE NOTICE 'PR359_CBA_SMS_STARTED_CONFIG_CUSTODY_PASS expired_started_denied=true reclaimed_review_denied=true other_tenant_allowed=true terminal_resolved_allowed=true expired_start_denied=true provider_calls=0 operational_approval=false';
END $custody$;
RESET ROLE;
