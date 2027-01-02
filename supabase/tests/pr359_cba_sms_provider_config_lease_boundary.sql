-- Rollback-only proof of actual save/test/start RPCs. A synthetic lease row
-- stands in for admitted work; no provider credentials or network are used.
BEGIN ISOLATION LEVEL READ COMMITTED;
DO $guard$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_SMS_CONFIGURATION_LEASE_DISPOSABLE_ONLY'; END IF;
END $guard$;
SET LOCAL ROLE service_role;
DO $before$
DECLARE t bigint; s bigint; actor bigint; sub bigint; n bigint; original jsonb; snapshot jsonb; audit_before bigint; updated timestamptz; started boolean;
BEGIN
 SELECT x.id,y.id INTO STRICT t,s FROM public.tenants x JOIN public.sites y ON y.tenant_id=x.id WHERE x.slug='cba-a2-vis-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-baseline-author@example.invalid' AND account_status='active' AND platform_role='platform_admin';
 SELECT id INTO STRICT sub FROM public.subscribers WHERE tenant_id=t AND site_id=s AND phone='0000000122';
 IF EXISTS(SELECT 1 FROM public.tenant_tweetsms_accounts WHERE tenant_id=t)
 THEN RAISE EXCEPTION 'CB_A_SMS_CONFIGURATION_LEASE_FIXTURE_COLLISION'; END IF;
 INSERT INTO public.notification_messages(tenant_id,site_id,subscriber_id,channel,event_type,recipient,status,attempts,lease_until,send_type,operation_key,payload)
 VALUES(t,s,sub,'sms','manual','0000000000','processing',1,now()+interval '10 minutes','manual','cba-disposable-provider-config-lease',jsonb_build_object('renderedText','Synthetic SMS'))
 RETURNING id INTO n;
 INSERT INTO public.tenant_tweetsms_accounts(tenant_id,api_endpoint,credential_ciphertext,credential_iv,sender_name,monthly_limit,is_active,last_tested_at,sms_dispatch_lease_notification_id,sms_dispatch_lease_until)
 VALUES(t,'https://sms.invalid','fixture-old-ciphertext','fixture-old-iv','OLD',100,true,now(),n,now()+interval '10 minutes');
 SELECT to_jsonb(a),updated_at INTO STRICT original,updated FROM public.tenant_tweetsms_accounts a WHERE a.tenant_id=t;
 SELECT count(*) INTO audit_before FROM public.audit_logs a WHERE a.tenant_id=t;
 -- Demonstrate the current defect with the actual old RPCs. Roll the
 -- attempted rotation and synthetic start marker back atomically.
 BEGIN
  PERFORM * FROM public.powerhub_save_tenant_tweetsms_account(actor,t,'https://new.sms.invalid','fixture-new-ciphertext','fixture-new-iv','NEW',100,true);
  IF NOT EXISTS(SELECT 1 FROM public.tenant_tweetsms_accounts a WHERE a.tenant_id=t AND a.sms_dispatch_lease_notification_id=n
   AND a.sms_dispatch_lease_until>now() AND a.credential_ciphertext='fixture-new-ciphertext' AND NOT a.is_active)
  THEN RAISE EXCEPTION 'CB_A_SMS_CONFIGURATION_LEASE_LEGACY_RACE_NOT_REPRODUCED'; END IF;
  -- Invoke the volatile write before the separate row observation. A scalar
  -- expression may evaluate an EXISTS initplan before the function call.
  SELECT public.powerhub_mark_sms_provider_request_started(actor,n,1) INTO STRICT started;
  IF started IS DISTINCT FROM true
  OR NOT EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.id=n AND m.provider_request_started_at IS NOT NULL)
  THEN RAISE EXCEPTION 'CB_A_SMS_CONFIGURATION_LEASE_LEGACY_START_NOT_REPRODUCED'; END IF;
  RAISE SQLSTATE 'ZC221';
 EXCEPTION WHEN SQLSTATE 'ZC221' THEN NULL;
 END;
 BEGIN
  PERFORM * FROM public.powerhub_record_tenant_tweetsms_test(actor,t,updated,false,NULL,'Synthetic failure');
  IF NOT EXISTS(SELECT 1 FROM public.tenant_tweetsms_accounts a WHERE a.tenant_id=t AND a.sms_dispatch_lease_notification_id=n
    AND a.sms_dispatch_lease_until>now() AND NOT a.is_active)
  THEN RAISE EXCEPTION 'CB_A_SMS_CONFIGURATION_LEASE_LEGACY_TEST_RACE_NOT_REPRODUCED'; END IF;
  RAISE SQLSTATE 'ZC221';
 EXCEPTION WHEN SQLSTATE 'ZC221' THEN NULL;
 END;
 SELECT to_jsonb(a) INTO STRICT snapshot FROM public.tenant_tweetsms_accounts a WHERE a.tenant_id=t;
 IF snapshot IS DISTINCT FROM original OR EXISTS(SELECT 1 FROM public.notification_messages WHERE id=n AND provider_request_started_at IS NOT NULL)
 OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=t)<>audit_before
 THEN RAISE EXCEPTION 'CB_A_SMS_CONFIGURATION_LEASE_LEGACY_REPRODUCTION_ROLLBACK'; END IF;
 RAISE NOTICE 'PR359_CBA_SMS_PROVIDER_CONFIG_LEASE_LEGACY_RACE_REPRODUCED save_rotated_under_lease=true failed_probe_deactivated_under_lease=true start_accepted=true rollback=true provider_calls=0';
END $before$;
RESET ROLE;
-- @CBA_SMS_PROVIDER_CONFIG_LEASE_CANDIDATE@
SET LOCAL ROLE service_role;
DO $after$
DECLARE t bigint; actor bigint; n bigint; original jsonb; original_message jsonb; updated timestamptz; audit_before bigint; variant int; denied boolean; started boolean;
BEGIN
 SELECT id INTO STRICT t FROM public.tenants WHERE slug='cba-a2-vis-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-baseline-author@example.invalid' AND account_status='active' AND platform_role='platform_admin';
 SELECT id,to_jsonb(m) INTO STRICT n,original_message FROM public.notification_messages m WHERE m.tenant_id=t AND m.operation_key='cba-disposable-provider-config-lease';
 SELECT to_jsonb(a),updated_at INTO STRICT original,updated FROM public.tenant_tweetsms_accounts a WHERE a.tenant_id=t;
 SELECT count(*) INTO audit_before FROM public.audit_logs a WHERE a.tenant_id=t;
 FOR variant IN 1..4 LOOP
  denied:=false;
  BEGIN
   IF variant=1 THEN
    PERFORM * FROM public.powerhub_save_tenant_tweetsms_account(actor,t,'https://new.sms.invalid','fixture-new-ciphertext','fixture-new-iv','NEW',100,true);
   ELSIF variant=2 THEN
    PERFORM * FROM public.powerhub_save_tenant_tweetsms_account(actor,t,'https://sms.invalid','','','OLD',100,false);
   ELSE
    PERFORM * FROM public.powerhub_record_tenant_tweetsms_test(actor,t,updated,variant=3,NULL,'Synthetic failure');
   END IF;
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
   IF SQLERRM IS DISTINCT FROM 'TWEETSMS_DISPATCH_LEASE_ACTIVE' THEN RAISE; END IF;
   denied:=true;
  END;
  IF NOT denied OR (SELECT to_jsonb(a) FROM public.tenant_tweetsms_accounts a WHERE a.tenant_id=t) IS DISTINCT FROM original
      OR (SELECT to_jsonb(m) FROM public.notification_messages m WHERE m.id=n) IS DISTINCT FROM original_message
      OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=t)<>audit_before
  THEN RAISE EXCEPTION 'CB_A_SMS_CONFIGURATION_LEASE_MUTATION_OR_AUDIT: %',variant; END IF;
 END LOOP;
 -- The exact admitted worker must still be admitted to its synthetic start
 -- marker while its unchanged account lease remains valid; no network.
 BEGIN
  -- Invoke the volatile write before the separate row observation. A scalar
  -- expression may evaluate an EXISTS initplan before the function call.
  SELECT public.powerhub_mark_sms_provider_request_started(actor,n,1) INTO STRICT started;
  IF started IS DISTINCT FROM true
  OR NOT EXISTS(SELECT 1 FROM public.notification_messages WHERE id=n AND provider_request_started_at IS NOT NULL)
  THEN RAISE EXCEPTION 'CB_A_SMS_CONFIGURATION_LEASE_BLOCKED_ADMITTED_WORKER'; END IF;
  RAISE SQLSTATE 'ZC221';
 EXCEPTION WHEN SQLSTATE 'ZC221' THEN NULL;
 END;
 -- Simulate lease release in this rollback fixture alone. The ordinary
 -- account save and record-test RPCs must now succeed, preserving UI behavior.
 UPDATE public.tenant_tweetsms_accounts SET sms_dispatch_lease_notification_id=NULL,sms_dispatch_lease_until=NULL WHERE tenant_id=t;
 PERFORM * FROM public.powerhub_save_tenant_tweetsms_account(actor,t,'https://new.sms.invalid','fixture-new-ciphertext','fixture-new-iv','NEW',100,true);
 SELECT updated_at INTO STRICT updated FROM public.tenant_tweetsms_accounts WHERE tenant_id=t AND sender_name='NEW' AND NOT is_active;
 PERFORM * FROM public.powerhub_record_tenant_tweetsms_test(actor,t,updated,true,10,NULL);
 IF NOT EXISTS(SELECT 1 FROM public.tenant_tweetsms_accounts WHERE tenant_id=t AND last_provider_balance=10 AND last_error IS NULL AND last_tested_at IS NOT NULL)
 THEN RAISE EXCEPTION 'CB_A_SMS_CONFIGURATION_LEASE_BLOCKED_AFTER_RELEASE'; END IF;
 RAISE NOTICE 'PR359_CBA_SMS_PROVIDER_CONFIG_LEASE_FENCE_PASS four_mutations_denied=true lease_and_audit_unchanged=true admitted_start_allowed=true after_release_allowed=true provider_calls=0 operational_approval=false';
END $after$;
-- @CBA_SMS_STARTED_CONFIG_CUSTODY_BOUNDARY@
ROLLBACK;
