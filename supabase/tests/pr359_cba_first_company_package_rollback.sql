-- Seeded, independently restored database only. Do not create a hosted tenant.
BEGIN;
DO $package_boundary$
DECLARE package_column smallint; target record;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
    OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
    OR pg_is_in_recovery() OR EXISTS(SELECT FROM public.tenants)
    OR EXISTS(SELECT FROM public.tenant_subscriptions)
 THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PACKAGE_DISPOSABLE_EMPTY_ONLY'; END IF;
 FOR target IN SELECT * FROM (VALUES
   ('public.tenants'::regclass,'trg_powerhub_validate_tenant_package'),
   ('public.tenant_subscriptions'::regclass,'trg_powerhub_validate_subscription_package')
 ) AS expected(relation_oid,trigger_name) LOOP
  SELECT attnum INTO STRICT package_column
  FROM pg_attribute WHERE attrelid=target.relation_oid AND attname='package_code' AND NOT attisdropped;
  IF NOT EXISTS (
    SELECT FROM pg_trigger t WHERE t.tgrelid=target.relation_oid
      AND t.tgname=target.trigger_name AND t.tgtype=23 AND t.tgenabled='O'
      AND cardinality(t.tgattr::smallint[])=1 AND t.tgattr[0]=package_column
      AND t.tgfoid='public.powerhub_validate_tenant_package()'::regprocedure
      AND t.tgqual IS NULL AND t.tgnargs=0 AND NOT t.tgisinternal
  ) THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PACKAGE_ATTACHMENT_DRIFT'; END IF;
 END LOOP;
END $package_boundary$;
SET LOCAL ROLE service_role;
DO $exercise$
DECLARE
 code text; observed text; invalid text;
 company_id constant bigint:=80000000000000;
 subscription_id constant bigint:=80000000000001;
BEGIN
 SELECT lower(trim(pkg->>'code')) INTO STRICT code
 FROM public.platform_settings ps
 CROSS JOIN LATERAL jsonb_array_elements(ps.value->'packages') pkg
 WHERE ps.setting_key='subscription_package_catalog' AND ps.is_enabled
   AND coalesce((pkg->>'active')::boolean,true)
   AND nullif(trim(pkg->>'code'),'') IS NOT NULL
 ORDER BY 1 LIMIT 1;
 IF public.powerhub_catalog_package('cba-synthetic-no-such-package-2412') IS NOT NULL
 THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_INVALID_PACKAGE_FIXTURE_COLLISION'; END IF;
 FOREACH invalid IN ARRAY ARRAY[NULL::text,'  ','cba-synthetic-no-such-package-2412'] LOOP
  BEGIN
   INSERT INTO public.tenants(id,name,slug,package_code)
   VALUES(company_id,'CB-A Package Fixture','cba-first-company-package',invalid);
   RAISE EXCEPTION 'CB_A_FIRST_COMPANY_INVALID_PACKAGE_WAS_STORED';
  EXCEPTION WHEN SQLSTATE '22023' THEN
   IF SQLERRM<>'INVALID_PACKAGE_CODE' THEN RAISE; END IF;
  END;
 END LOOP;
 INSERT INTO public.tenants(id,name,slug,package_code)
 VALUES(company_id,'CB-A Package Fixture','cba-first-company-package',' '||upper(code)||' ')
 RETURNING package_code INTO STRICT observed;
 IF observed IS DISTINCT FROM code THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PACKAGE_NOT_CANONICAL'; END IF;
 BEGIN
  UPDATE public.tenants SET package_code='cba-synthetic-no-such-package-2412' WHERE id=company_id;
  RAISE EXCEPTION 'CB_A_FIRST_COMPANY_INVALID_PACKAGE_UPDATE_WAS_STORED';
 EXCEPTION WHEN SQLSTATE '22023' THEN
  IF SQLERRM<>'INVALID_PACKAGE_CODE' THEN RAISE; END IF;
 END;
 UPDATE public.tenants SET status='suspended' WHERE id=company_id RETURNING package_code INTO STRICT observed;
 IF observed IS DISTINCT FROM code THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_STATUS_UPDATE_CHANGED_PACKAGE'; END IF;
 FOREACH invalid IN ARRAY ARRAY[NULL::text,'  ','cba-synthetic-no-such-package-2412'] LOOP
  BEGIN
   INSERT INTO public.tenant_subscriptions(id,tenant_id,package_code,status,ends_at)
   VALUES(subscription_id,company_id,invalid,'active',transaction_timestamp()+interval '30 days');
   RAISE EXCEPTION 'CB_A_FIRST_SUBSCRIPTION_INVALID_PACKAGE_WAS_STORED';
  EXCEPTION WHEN SQLSTATE '22023' THEN
   IF SQLERRM<>'INVALID_PACKAGE_CODE' THEN RAISE; END IF;
  END;
 END LOOP;
 INSERT INTO public.tenant_subscriptions(id,tenant_id,package_code,status,ends_at)
 VALUES(subscription_id,company_id,' '||upper(code)||' ','active',transaction_timestamp()+interval '30 days')
 RETURNING package_code INTO STRICT observed;
 IF observed IS DISTINCT FROM code THEN RAISE EXCEPTION 'CB_A_FIRST_SUBSCRIPTION_PACKAGE_NOT_CANONICAL'; END IF;
 BEGIN
  UPDATE public.tenant_subscriptions SET package_code='cba-synthetic-no-such-package-2412'
  WHERE id=subscription_id;
  RAISE EXCEPTION 'CB_A_FIRST_SUBSCRIPTION_INVALID_PACKAGE_UPDATE_WAS_STORED';
 EXCEPTION WHEN SQLSTATE '22023' THEN
  IF SQLERRM<>'INVALID_PACKAGE_CODE' THEN RAISE; END IF;
 END;
 UPDATE public.tenant_subscriptions SET status='suspended' WHERE id=subscription_id
 RETURNING package_code INTO STRICT observed;
 IF observed IS DISTINCT FROM code THEN RAISE EXCEPTION 'CB_A_FIRST_SUBSCRIPTION_STATUS_CHANGED_PACKAGE'; END IF;
END $exercise$;
-- Inspect effective runtime policy for every active seeded package without
-- selecting a commercial offer or granting features to an actual company.
DO $offer_inventory$
DECLARE
 pkg_code text;
 pay record;
 logo record;
 package_count integer:=0;
 payment_enabled integer:=0;
 logo_enabled integer:=0;
 credited_segments bigint;
 company_id constant bigint:=80000000000000;
 subscription_id constant bigint:=80000000000001;
BEGIN
 FOR pkg_code IN
  SELECT DISTINCT pkg->>'code'
  FROM public.platform_settings ps
  CROSS JOIN LATERAL jsonb_array_elements(ps.value->'packages') pkg
  WHERE ps.setting_key='subscription_package_catalog' AND ps.is_enabled
    AND coalesce((pkg->>'active')::boolean,true)
  ORDER BY 1
 LOOP
  UPDATE public.tenant_subscriptions SET package_code=pkg_code,status='active'
  WHERE id=subscription_id AND tenant_id=company_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_SUBSCRIPTION_MISSING'; END IF;
  SELECT * INTO STRICT pay FROM public.powerhub_payment_documentation_access(company_id);
  SELECT * INTO STRICT logo FROM public.powerhub_subscriber_portal_logo_access(company_id);
  IF pay.package_code IS DISTINCT FROM pkg_code OR logo.package_code IS DISTINCT FROM pkg_code
     OR pay.allowed IS NULL OR logo.allowed IS NULL
  THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_EFFECTIVE_POLICY_UNVERIFIED'; END IF;
  package_count:=package_count+1;
  payment_enabled:=payment_enabled+pay.allowed::integer;
  logo_enabled:=logo_enabled+logo.allowed::integer;
 END LOOP;
 IF package_count=0 THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_NO_ACTIVE_SEEDED_PACKAGES'; END IF;
 IF NOT EXISTS(SELECT FROM public.tenant_sms_wallets WHERE tenant_id=company_id)
 THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_SMS_WALLET_NOT_INITIALIZED'; END IF;
 SELECT coalesce(sum(credited_messages),0) INTO credited_segments
 FROM public.tenant_sms_recharge_ledger WHERE tenant_id=company_id
   AND status IN ('provider_confirmed','manual_confirmed') AND confirmed_at IS NOT NULL;
 IF credited_segments<>0 THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_UNEXPECTED_SMS_CREDITS'; END IF;
 RAISE NOTICE 'PR359_CBA_FIRST_COMPANY_SEEDED_OFFER_INVENTORY; packages=%; payment_documentation_enabled=%; portal_logo_enabled=%; wallet_initialized=true; credited_segments=0; provider_verified=false; offer_selected=false; release_authorized=false',
   package_count,payment_enabled,logo_enabled;
END $offer_inventory$;
-- Demonstrate the policy configuration required for a full offer, without
-- choosing a commercial package or persisting edits to the seeded catalog.
RESET ROLE;
CREATE TEMP TABLE cba_first_offer_catalog_before ON COMMIT DROP AS
 SELECT setting_key,is_enabled,value FROM public.platform_settings
 WHERE setting_key='subscription_package_catalog';
SAVEPOINT synthetic_offer;
DO $synthetic_offer_catalog$
BEGIN
 IF (SELECT count(*) FROM public.platform_settings ps
     CROSS JOIN LATERAL jsonb_array_elements(ps.value->'packages') pkg
     WHERE ps.setting_key='subscription_package_catalog' AND ps.is_enabled
       AND pkg->>'code'='basic' AND coalesce((pkg->>'active')::boolean,true))<>1
 THEN RAISE EXCEPTION 'CB_A_SYNTHETIC_OFFER_PACKAGE_NOT_UNIQUE'; END IF;
 UPDATE public.platform_settings ps
 SET value=jsonb_set(ps.value,'{packages}',(
   SELECT jsonb_agg(CASE WHEN p.pkg->>'code'='basic'
     THEN p.pkg || '{"paymentDocumentationPolicy":"included","logoPolicy":"included"}'::jsonb
     ELSE p.pkg END ORDER BY p.ord)
   FROM jsonb_array_elements(ps.value->'packages') WITH ORDINALITY p(pkg,ord)
 ),false)
 WHERE ps.setting_key='subscription_package_catalog' AND ps.is_enabled;
END $synthetic_offer_catalog$;
SET LOCAL ROLE service_role;
DO $synthetic_offer_policy$
DECLARE
 company_id constant bigint:=80000000000000;
 subscription_id constant bigint:=80000000000001;
 pay record;
 logo record;
BEGIN
 UPDATE public.tenant_subscriptions SET package_code='basic',status='active'
 WHERE id=subscription_id AND tenant_id=company_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'CB_A_SYNTHETIC_OFFER_SUBSCRIPTION_MISSING'; END IF;
 SELECT * INTO STRICT pay FROM public.powerhub_payment_documentation_access(company_id);
 SELECT * INTO STRICT logo FROM public.powerhub_subscriber_portal_logo_access(company_id);
 IF pay.package_code IS DISTINCT FROM 'basic' OR logo.package_code IS DISTINCT FROM 'basic'
   OR pay.allowed IS DISTINCT FROM true OR logo.allowed IS DISTINCT FROM true
   OR pay.policy IS DISTINCT FROM 'included' OR logo.policy IS DISTINCT FROM 'included'
 THEN RAISE EXCEPTION 'CB_A_SYNTHETIC_OFFER_INCLUDED_FEATURES_NOT_EFFECTIVE'; END IF;
 UPDATE public.tenant_subscriptions SET status='suspended' WHERE id=subscription_id AND tenant_id=company_id;
 SELECT * INTO STRICT pay FROM public.powerhub_payment_documentation_access(company_id);
 SELECT * INTO STRICT logo FROM public.powerhub_subscriber_portal_logo_access(company_id);
 IF pay.allowed IS DISTINCT FROM false OR logo.allowed IS DISTINCT FROM false
 THEN RAISE EXCEPTION 'CB_A_SYNTHETIC_OFFER_SUSPENSION_NOT_ENFORCED'; END IF;
END $synthetic_offer_policy$;
ROLLBACK TO SAVEPOINT synthetic_offer;
DO $synthetic_offer_rolled_back$
BEGIN
 IF EXISTS(
   (SELECT setting_key,is_enabled,value FROM public.platform_settings WHERE setting_key='subscription_package_catalog'
    EXCEPT ALL SELECT setting_key,is_enabled,value FROM pg_temp.cba_first_offer_catalog_before)
   UNION ALL
   (SELECT setting_key,is_enabled,value FROM pg_temp.cba_first_offer_catalog_before
    EXCEPT ALL SELECT setting_key,is_enabled,value FROM public.platform_settings WHERE setting_key='subscription_package_catalog')
 )
 THEN RAISE EXCEPTION 'CB_A_SYNTHETIC_OFFER_CHANGED_REFERENCE_SEED'; END IF;
 RAISE NOTICE 'PR359_CBA_FIRST_COMPANY_SYNTHETIC_INCLUDED_OFFER_PASS; payment_documentation=true; portal_logo=true; suspended_denied=true; catalog_rollback=true; real_offer_selected=false; provider_verified=false; release_authorized=false';
END $synthetic_offer_rolled_back$;
ROLLBACK;
DO $rolled_back$
BEGIN
 IF EXISTS(SELECT FROM public.tenants) OR EXISTS(SELECT FROM public.notification_messages)
 OR EXISTS(SELECT FROM public.tenant_members) OR EXISTS(SELECT FROM public.tenant_subscriptions)
 OR EXISTS(SELECT FROM public.tenant_sms_wallets) OR EXISTS(SELECT FROM public.tenant_sms_recharge_ledger)
 THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PACKAGE_ROLLBACK_FAILED'; END IF;
 RAISE NOTICE 'PR359_CBA_FIRST_COMPANY_PACKAGE_ROLLBACK_PASS; invalid_create=3; invalid_update=1; canonical=true; subscription_invalid_create=3; subscription_invalid_update=1; no_tenant_or_message_retained=true';
END $rolled_back$;

-- Baseline witness: the actual onboarding finalizer, unlike the successful
-- hand-written inserts above, may omit the tenant package on a clean restore.
-- This proves the SQL boundary only; there is no GoTrue call or real owner.
BEGIN;
DO $provisioning_boundary$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
    OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
    OR pg_is_in_recovery() OR EXISTS(SELECT FROM public.tenants)
 THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PROVISIONING_DISPOSABLE_EMPTY_ONLY'; END IF;
 INSERT INTO auth.users(id,email,aud,role) VALUES
 ('cba00000-0000-4000-8000-000000009201','cba-provision-admin@example.invalid','authenticated','authenticated'),
 ('cba00000-0000-4000-8000-000000009202','cba-provision-owner@example.invalid','authenticated','authenticated');
 INSERT INTO public.users(id,auth_user_id,role,platform_role,account_status)
 VALUES(80000000000002,'cba00000-0000-4000-8000-000000009201','admin','platform_owner','active');
END $provisioning_boundary$;
SET LOCAL ROLE service_role;
DO $provisioning_contract$
DECLARE
 actor constant bigint:=80000000000002;
 candidate_auth constant uuid:='cba00000-0000-4000-8000-000000009202';
 op constant uuid:='cba00000-0000-4000-8000-000000009203';
 owner_email constant text:='cba-provision-owner@example.invalid';
 fingerprint constant text:=repeat('a',64);
 pending record; attached record;
BEGIN
 IF public.powerhub_catalog_package('advanced') IS NULL
 THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PROVISIONING_FIXTURE_PACKAGE_MISSING'; END IF;
 SELECT * INTO STRICT pending FROM public.powerhub_admin_begin_generator_owner_provisioning(actor,op,owner_email,fingerprint);
 IF pending.operation_status IS DISTINCT FROM 'pending' OR pending.can_create_auth IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PROVISIONING_NOT_RESERVED'; END IF;
 SELECT * INTO STRICT attached FROM public.powerhub_admin_attach_generator_owner_provisioning_auth(actor,op,candidate_auth,fingerprint);
 IF attached.attached IS DISTINCT FROM true OR attached.auth_user_id IS DISTINCT FROM candidate_auth
 THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PROVISIONING_AUTH_LINK_FAILED'; END IF;
 BEGIN
  PERFORM * FROM public.powerhub_admin_complete_generator_owner_provisioning(
    p_actor_user_id=>actor,p_client_operation_id=>op,p_auth_user_id=>candidate_auth,
    p_tenant_name=>'CB-A Provisioning Fixture',p_slug=>'cba-provisioning-fixture',
    p_company_name=>'CB-A Provisioning Fixture',p_owner_name=>'Synthetic Owner',
    p_identity_ciphertext=>'fixture-only',p_identity_iv=>'fixture-only',p_identity_last4=>'0021',
    p_owner_phone=>'0000000921',p_owner_whatsapp=>NULL,p_owner_email=>owner_email,
    p_site_name=>'Fixture Site',p_site_code=>'CBA-PROV-01',p_subscription_duration=>1,
    p_package_code=>' ADVANCED ',p_billing_cycle=>'monthly',p_subscription_status=>'active',
    p_ends_at=>transaction_timestamp()+interval '30 days',p_trial_duration_days=>8);
  RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PROVISIONING_BASELINE_CHANGED';
 EXCEPTION WHEN SQLSTATE '22023' THEN
  IF SQLERRM<>'INVALID_PACKAGE_CODE' THEN RAISE; END IF;
 END;
 IF EXISTS(SELECT FROM public.tenants) OR EXISTS(SELECT FROM public.tenant_subscriptions)
 OR EXISTS(SELECT FROM public.notification_messages) OR EXISTS(SELECT FROM public.users WHERE auth_user_id=candidate_auth)
 THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PROVISIONING_PARTIAL_EFFECTS'; END IF;
 RAISE NOTICE 'PR359_CBA_FIRST_COMPANY_PROVISIONING_BASELINE_BLOCKER; catalog_package_valid=true; completing_rpc_rejected=true; no_partial_company=true; live_auth_created=false; release_authorized=false';
END $provisioning_contract$;
-- Rehearse a scoped repair in this disposable transaction only. Do not
-- change either archived function in the canonical dump or a hosted project.
RESET ROLE;
DO $provisioning_package_repair$
DECLARE
 fn record;
 n integer:=0;
 old_fragment constant text:=$old$insert into public.tenants(name,slug,status)
 values(p_tenant_name,p_slug,case when p_subscription_status='cancelled' then 'suspended' else 'active' end)$old$;
 new_fragment constant text:=$new$insert into public.tenants(name,slug,status,package_code)
 values(p_tenant_name,p_slug,case when p_subscription_status='cancelled' then 'suspended' else 'active' end,v_package_code)$new$;
BEGIN
 FOR fn IN SELECT p.* FROM pg_proc p JOIN pg_namespace ns ON ns.oid=p.pronamespace
   WHERE ns.nspname='public' AND p.proname='powerhub_admin_complete_generator_owner_provisioning' ORDER BY p.oid
 LOOP
  n:=n+1;
  IF encode(sha256(convert_to(fn.prosrc,'UTF8')),'hex') NOT IN (
    'f322b06a33c39361810522145735fa4347aa2c41c675b479507daece30365c4e',
    '521975a67f051c088bdc4633619274fbcce1d44f3040e8ee0682d3e8d545f812')
    OR pg_get_userbyid(fn.proowner)<>'postgres' OR NOT fn.prosecdef
    OR NOT has_function_privilege('service_role',fn.oid,'EXECUTE')
    OR has_function_privilege('anon',fn.oid,'EXECUTE')
    OR has_function_privilege('authenticated',fn.oid,'EXECUTE')
    OR length(fn.prosrc)-length(replace(fn.prosrc,old_fragment,''))<>length(old_fragment)
  THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PROVISIONING_UNREVIEWED_ROUTINE'; END IF;
  EXECUTE replace(pg_get_functiondef(fn.oid),old_fragment,new_fragment);
  IF NOT EXISTS(SELECT FROM pg_proc p WHERE p.oid=fn.oid AND p.proowner=fn.proowner
     AND p.proacl IS NOT DISTINCT FROM fn.proacl AND p.proconfig IS NOT DISTINCT FROM fn.proconfig
     AND p.proargtypes=fn.proargtypes AND p.prorettype=fn.prorettype AND p.prosecdef
     AND p.prosrc=replace(fn.prosrc,old_fragment,new_fragment))
  THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PROVISIONING_ROUTINE_DRIFT'; END IF;
 END LOOP;
 IF n<>2 THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PROVISIONING_SIGNATURE_SET_DRIFT'; END IF;
END $provisioning_package_repair$;
SET LOCAL ROLE service_role;
DO $provisioning_repair_result$
DECLARE
 actor constant bigint:=80000000000002;
 candidate_auth constant uuid:='cba00000-0000-4000-8000-000000009202';
 op constant uuid:='cba00000-0000-4000-8000-000000009203';
 owner_email constant text:='cba-provision-owner@example.invalid';
 completed record; replay record;
BEGIN
 SELECT * INTO STRICT completed FROM public.powerhub_admin_complete_generator_owner_provisioning(
   p_actor_user_id=>actor,p_client_operation_id=>op,p_auth_user_id=>candidate_auth,
   p_tenant_name=>'CB-A Provisioning Fixture',p_slug=>'cba-provisioning-fixture',
   p_company_name=>'CB-A Provisioning Fixture',p_owner_name=>'Synthetic Owner',
   p_identity_ciphertext=>'fixture-only',p_identity_iv=>'fixture-only',p_identity_last4=>'0021',
   p_owner_phone=>'0000000921',p_owner_whatsapp=>NULL,p_owner_email=>owner_email,
   p_site_name=>'Fixture Site',p_site_code=>'CBA-PROV-01',p_subscription_duration=>1,
   p_package_code=>' ADVANCED ',p_billing_cycle=>'monthly',p_subscription_status=>'active',
   p_ends_at=>transaction_timestamp()+interval '30 days',p_trial_duration_days=>8);
 IF completed.success IS DISTINCT FROM true OR completed.replayed IS DISTINCT FROM false
 OR NOT EXISTS (
  SELECT FROM public.tenants t
  JOIN public.tenant_subscriptions sub ON sub.tenant_id=t.id AND sub.id=completed.subscription_id
  JOIN public.sites s ON s.tenant_id=t.id AND s.id=completed.site_id
  JOIN public.tenant_members tm ON tm.tenant_id=t.id AND tm.user_id=completed.owner_user_id
  JOIN public.users u ON u.id=tm.user_id
  JOIN public.tenant_sms_wallets w ON w.tenant_id=t.id
  WHERE t.id=completed.tenant_id AND t.package_code='advanced' AND sub.package_code='advanced'
    AND sub.status='active' AND tm.role='owner' AND tm.is_active AND tm.membership_status='active'
    AND u.auth_user_id=candidate_auth AND u.must_change_password
 )
 THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PROVISIONING_REPAIR_NOT_EFFECTIVE'; END IF;
 SELECT * INTO STRICT replay FROM public.powerhub_admin_begin_generator_owner_provisioning(actor,op,owner_email,repeat('a',64));
 IF replay.replayed IS DISTINCT FROM true OR replay.can_create_auth IS DISTINCT FROM false
    OR (replay.tenant_id,replay.owner_user_id,replay.site_id,replay.subscription_id)
       IS DISTINCT FROM (completed.tenant_id,completed.owner_user_id,completed.site_id,completed.subscription_id)
    OR (SELECT count(*) FROM public.tenants)<>1 OR (SELECT count(*) FROM public.tenant_subscriptions)<>1
    OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=completed.tenant_id
         AND action='platform_admin_create_generator_owner_subscription')<>1
    OR EXISTS(SELECT FROM public.notification_messages)
 THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PROVISIONING_REPAIR_REPLAY_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_FIRST_COMPANY_PROVISIONING_REPAIR_PASS; nondefault_package_matches=true; owner_site_wallet=true; exact_replay=true; no_notifications=true; release_authorized=false';
END $provisioning_repair_result$;
ROLLBACK;
DO $provisioning_rolled_back$
BEGIN
 IF EXISTS(SELECT FROM auth.users WHERE id IN ('cba00000-0000-4000-8000-000000009201','cba00000-0000-4000-8000-000000009202'))
 OR EXISTS(SELECT FROM public.generator_owner_provisioning_operations WHERE client_operation_id='cba00000-0000-4000-8000-000000009203')
 THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PROVISIONING_FIXTURE_LEAK'; END IF;
END $provisioning_rolled_back$;
