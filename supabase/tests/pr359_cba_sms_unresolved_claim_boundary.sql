-- Account-scoped provider balance attribution: rollback-only fixture.
-- Count claim rows; never expose returned credentials or invoke a provider.
BEGIN ISOLATION LEVEL READ COMMITTED;
DO $guard$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR session_user<>'postgres' OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 THEN RAISE EXCEPTION 'CB_A_SMS_UNRESOLVED_CLAIM_DISPOSABLE_ONLY'; END IF;
END $guard$;
-- @CBA_SMS_PROVIDER_CONFIG_LEASE_CANDIDATE@
-- @CBA_SMS_STARTED_CONFIG_CUSTODY_CANDIDATE@
DO $seed$
DECLARE t bigint; s bigint; actor bigint; sub bigint; tag text; variant text; n bigint;
BEGIN
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-baseline-author@example.invalid' AND account_status='active' AND platform_role='platform_admin';
 FOREACH tag IN ARRAY ARRAY['cba-a2-vis-fixture','cba-correction-race-fixture'] LOOP
  SELECT x.id,y.id INTO STRICT t,s FROM public.tenants x JOIN public.sites y ON y.tenant_id=x.id WHERE x.slug=tag;
  SELECT id INTO STRICT sub FROM public.subscribers WHERE tenant_id=t AND site_id=s ORDER BY id LIMIT 1;
  IF EXISTS(SELECT FROM public.tenant_tweetsms_accounts WHERE tenant_id=t)
  OR EXISTS(SELECT FROM public.notification_messages WHERE tenant_id=t AND channel='sms' AND status IN ('processing','needs_review') AND provider_request_started_at IS NOT NULL)
  THEN RAISE EXCEPTION 'CB_A_SMS_UNRESOLVED_CLAIM_SEED_COLLISION'; END IF;
  INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status,limit_mode,manual_limit)
   VALUES(t,'sms','enabled','manual',100)
   ON CONFLICT(tenant_id,feature_key) DO UPDATE SET status='enabled',limit_mode='manual',manual_limit=100;
  INSERT INTO public.tenant_sms_wallets(tenant_id) VALUES(t) ON CONFLICT DO NOTHING;
  INSERT INTO public.tenant_sms_recharge_ledger(tenant_id,provider_mode,status,requested_messages,credited_messages,idempotency_key,requested_by_user_id,processed_by_user_id,confirmed_at,note)
   VALUES(t,'manual','manual_confirmed',1000,1000,
    CASE WHEN tag='cba-a2-vis-fixture' THEN 'cba00000-0000-4000-8000-000000000821'::uuid ELSE 'cba00000-0000-4000-8000-000000000822'::uuid END,
    actor,actor,now(),'Synthetic custody fixture');
  INSERT INTO public.tenant_tweetsms_accounts(tenant_id,api_endpoint,credential_ciphertext,credential_iv,sender_name,monthly_limit,is_active,last_tested_at)
   VALUES(t,'https://sms.invalid','synthetic-ciphertext','synthetic-iv','SYNTHETIC',100,true,now());
  FOREACH variant IN ARRAY (CASE WHEN tag='cba-a2-vis-fixture' THEN ARRAY['a','b'] ELSE ARRAY['c'] END) LOOP
   INSERT INTO public.notification_messages(tenant_id,site_id,subscriber_id,channel,event_type,recipient,status,attempts,send_type,operation_key,payload)
   VALUES(t,s,sub,'sms','manual','0000000000','pending',0,'manual','cba-unresolved-claim:'||variant,jsonb_build_object('renderedText','Synthetic SMS'))
   RETURNING id INTO n;
  END LOOP;
 END LOOP;
END $seed$;
SET LOCAL ROLE service_role;
-- Existing actual claim admits a second message after first account lease
-- expiry even though its provider-start marker is unresolved. Reproduce only
-- within a rolled-back subtransaction.
DO $old$
DECLARE t bigint; actor bigint; a bigint; b bigint; c int; started boolean; expected int;
BEGIN
 SELECT id INTO STRICT t FROM public.tenants WHERE slug='cba-a2-vis-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-baseline-author@example.invalid';
 SELECT id INTO STRICT a FROM public.notification_messages WHERE tenant_id=t AND operation_key='cba-unresolved-claim:a';
 SELECT id INTO STRICT b FROM public.notification_messages WHERE tenant_id=t AND operation_key='cba-unresolved-claim:b';
 SELECT count(*) INTO c FROM public.powerhub_claim_sms_notification(actor,a);
 IF c<>1 THEN RAISE EXCEPTION 'CB_A_SMS_UNRESOLVED_FIRST_CLAIM_DENIED'; END IF;
 SELECT public.powerhub_mark_sms_provider_request_started(actor,a,1) INTO STRICT started;
 IF started IS DISTINCT FROM true THEN RAISE EXCEPTION 'CB_A_SMS_UNRESOLVED_START_DENIED'; END IF;
 UPDATE public.notification_messages SET lease_until=least(now(),clock_timestamp())-interval '1 second' WHERE id=a;
 UPDATE public.tenant_tweetsms_accounts SET sms_dispatch_lease_until=least(now(),clock_timestamp())-interval '1 second' WHERE tenant_id=t;
 SELECT coalesce(sum(greatest(coalesce(m.segment_count,1),1)),0)::int INTO expected
 FROM public.notification_messages m JOIN public.tenant_sms_wallets w ON w.tenant_id=m.tenant_id
 WHERE m.tenant_id=t AND m.channel='sms' AND m.id<>b AND coalesce(m.provider_request_started_at,m.created_at)>=w.accounting_started_at
 AND m.status IN ('processing','submitted','delivered','read','needs_review');
 IF expected<1 THEN RAISE EXCEPTION 'CB_A_SMS_UNRESOLVED_WALLET_FIXTURE'; END IF;
 BEGIN
  SELECT count(*) INTO c FROM public.powerhub_claim_sms_notification(actor,b);
  IF c<>1 OR NOT EXISTS(SELECT FROM public.audit_logs l WHERE l.tenant_id=t AND l.entity_id=b::text AND l.action='sms_dispatch_claimed'
       AND (l.metadata->>'walletUsedBeforeDispatch')::int=expected)
  THEN RAISE EXCEPTION 'CB_A_SMS_UNRESOLVED_LEGACY_NOT_REPRODUCED'; END IF;
  RAISE SQLSTATE 'ZC221';
 EXCEPTION WHEN SQLSTATE 'ZC221' THEN NULL;
 END;
 IF NOT EXISTS(SELECT FROM public.notification_messages m WHERE m.id=b AND m.status='pending' AND m.attempts=0)
 OR NOT EXISTS(SELECT FROM public.tenant_tweetsms_accounts ac WHERE ac.tenant_id=t AND ac.sms_dispatch_lease_notification_id=a)
 OR EXISTS(SELECT FROM public.audit_logs l WHERE l.tenant_id=t AND l.entity_id=b::text AND l.action='sms_dispatch_claimed')
 THEN RAISE EXCEPTION 'CB_A_SMS_UNRESOLVED_LEGACY_ROLLBACK'; END IF;
 RAISE NOTICE 'PR359_CBA_SMS_UNRESOLVED_LEGACY_SECOND_CLAIM_REPRODUCED prior_started=true expired_lease=true wallet_reserved=true rollback=true';
END $old$;
RESET ROLE;
-- @CBA_SMS_UNRESOLVED_CLAIM_CANDIDATE@
SET LOCAL ROLE service_role;
DO $new$
DECLARE t bigint; ot bigint; actor bigint; a bigint; b bigint; c bigint; n int; phase int; denied boolean;
 account_before jsonb; msgs_before jsonb; wallet_before jsonb; ledger_before jsonb; audit_before bigint; expected int;
BEGIN
 SELECT id INTO STRICT t FROM public.tenants WHERE slug='cba-a2-vis-fixture';
 SELECT id INTO STRICT ot FROM public.tenants WHERE slug='cba-correction-race-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-baseline-author@example.invalid';
 SELECT id INTO STRICT a FROM public.notification_messages WHERE tenant_id=t AND operation_key='cba-unresolved-claim:a';
 SELECT id INTO STRICT b FROM public.notification_messages WHERE tenant_id=t AND operation_key='cba-unresolved-claim:b';
 SELECT id INTO STRICT c FROM public.notification_messages WHERE tenant_id=ot AND operation_key='cba-unresolved-claim:c';
 FOR phase IN 1..2 LOOP
  IF phase=2 THEN
   PERFORM public.powerhub_reclaim_stale_sms_notifications(1000);
   IF NOT EXISTS(SELECT FROM public.notification_messages m WHERE m.id=a AND m.status='needs_review' AND m.provider_request_started_at IS NOT NULL)
   OR EXISTS(SELECT FROM public.tenant_tweetsms_accounts ac WHERE ac.tenant_id=t AND ac.sms_dispatch_lease_notification_id IS NOT NULL)
   THEN RAISE EXCEPTION 'CB_A_SMS_UNRESOLVED_RECLAIM_FAILED'; END IF;
  END IF;
  SELECT to_jsonb(ac) INTO STRICT account_before FROM public.tenant_tweetsms_accounts ac WHERE ac.tenant_id=t;
  SELECT jsonb_agg(to_jsonb(m) ORDER BY m.id) INTO msgs_before FROM public.notification_messages m WHERE m.id IN (a,b);
  SELECT to_jsonb(w) INTO STRICT wallet_before FROM public.tenant_sms_wallets w WHERE w.tenant_id=t;
  SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) INTO ledger_before FROM public.tenant_sms_recharge_ledger l WHERE l.tenant_id=t;
  SELECT count(*) INTO audit_before FROM public.audit_logs l WHERE l.tenant_id=t;
  denied:=false;
  BEGIN
   SELECT count(*) INTO n FROM public.powerhub_claim_sms_notification(actor,b);
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
   IF SQLERRM<>'SMS_ACCOUNT_UNRESOLVED_PROVIDER_CUSTODY' THEN RAISE; END IF; denied:=true;
  END;
  IF NOT denied
  OR (SELECT to_jsonb(ac) FROM public.tenant_tweetsms_accounts ac WHERE ac.tenant_id=t) IS DISTINCT FROM account_before
  OR (SELECT jsonb_agg(to_jsonb(m) ORDER BY m.id) FROM public.notification_messages m WHERE m.id IN (a,b)) IS DISTINCT FROM msgs_before
  OR (SELECT to_jsonb(w) FROM public.tenant_sms_wallets w WHERE w.tenant_id=t) IS DISTINCT FROM wallet_before
  OR (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.tenant_sms_recharge_ledger l WHERE l.tenant_id=t) IS DISTINCT FROM ledger_before
  OR (SELECT count(*) FROM public.audit_logs l WHERE l.tenant_id=t)<>audit_before
  THEN RAISE EXCEPTION 'CB_A_SMS_UNRESOLVED_REJECTION_CHANGED_STATE: %',phase; END IF;
 END LOOP;
 SELECT count(*) INTO n FROM public.powerhub_claim_sms_notification(actor,c);
 IF n<>1 THEN RAISE EXCEPTION 'CB_A_SMS_UNRESOLVED_OTHER_TENANT_DENIED'; END IF;
 PERFORM * FROM public.powerhub_resolve_sms_needs_review(actor,a,'submitted','synthetic reconciled outcome');
 SELECT coalesce(sum(greatest(coalesce(m.segment_count,1),1)),0)::int INTO expected
 FROM public.notification_messages m JOIN public.tenant_sms_wallets w ON w.tenant_id=m.tenant_id
 WHERE m.tenant_id=t AND m.channel='sms' AND m.id<>b AND coalesce(m.provider_request_started_at,m.created_at)>=w.accounting_started_at
 AND m.status IN ('processing','submitted','delivered','read','needs_review');
 SELECT count(*) INTO n FROM public.powerhub_claim_sms_notification(actor,b);
 IF n<>1 OR expected<1 OR NOT EXISTS(SELECT FROM public.audit_logs l WHERE l.tenant_id=t AND l.entity_id=b::text
   AND l.action='sms_dispatch_claimed' AND (l.metadata->>'walletUsedBeforeDispatch')::int=expected)
 THEN RAISE EXCEPTION 'CB_A_SMS_UNRESOLVED_TERMINAL_CLAIM_DENIED'; END IF;
 -- An unstarted expired attempt retains normal reclaim/retry, not review.
 UPDATE public.notification_messages SET lease_until=least(now(),clock_timestamp())-interval '1 second' WHERE id=b;
 UPDATE public.tenant_tweetsms_accounts SET sms_dispatch_lease_until=least(now(),clock_timestamp())-interval '1 second' WHERE tenant_id=t;
 PERFORM public.powerhub_reclaim_stale_sms_notifications(1000);
 IF NOT EXISTS(SELECT FROM public.notification_messages m WHERE m.id=b AND m.status='pending' AND m.attempts=1 AND m.provider_request_started_at IS NULL)
 THEN RAISE EXCEPTION 'CB_A_SMS_UNRESOLVED_UNSTARTED_RECLAIM'; END IF;
 SELECT count(*) INTO n FROM public.powerhub_claim_sms_notification(actor,b);
 IF n<>1 OR NOT EXISTS(SELECT FROM public.notification_messages m WHERE m.id=b AND m.status='processing' AND m.attempts=2 AND m.provider_request_started_at IS NULL)
 THEN RAISE EXCEPTION 'CB_A_SMS_UNRESOLVED_UNSTARTED_RETRY'; END IF;
 RAISE NOTICE 'PR359_CBA_SMS_UNRESOLVED_ACCOUNT_CUSTODY_PASS expired_started_denied=true review_denied=true other_tenant_allowed=true terminal_wallet_reserved=true unstarted_retry=true no_mutation_on_denial=true provider_calls=0 hosted=false';
END $new$;
ROLLBACK;
