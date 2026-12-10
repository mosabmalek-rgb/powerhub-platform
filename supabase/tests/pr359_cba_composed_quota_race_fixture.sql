-- Committed fixture only in the disposable composition database; no hosted writes.
BEGIN;
DO $fixture$
DECLARE package text; fixture record; tenant bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN
  RAISE EXCEPTION 'disposable quota fixture only';
 END IF;
 IF EXISTS(SELECT 1 FROM public.tenants WHERE slug LIKE 'cba-quota-race-fixture-%') THEN
  RAISE EXCEPTION 'CB_A_QUOTA_FIXTURE_COLLISION';
 END IF;
 SELECT p.package_code INTO package
 FROM public.package_feature_policies p
 JOIN public.feature_catalog f ON f.feature_key=p.feature_key AND f.is_active
 WHERE p.feature_key='subscriber_management' AND p.policy='included'
   AND public.powerhub_catalog_package(p.package_code) IS NOT NULL
 ORDER BY p.package_code LIMIT 1;
 IF package IS NULL THEN RAISE EXCEPTION 'CB_A_QUOTA_FIXTURE_PACKAGE_MISSING'; END IF;
 FOR fixture IN SELECT * FROM (VALUES
  ('manual-two','enabled','manual',2),
  ('reverse-two','enabled','manual',2),
  ('offline-deposit','enabled','manual',2),
  ('deposit-offline','enabled','manual',2),
  ('restore-bulk','enabled','manual',2),
  ('bulk-restore','enabled','manual',2),
  ('plain-offline','enabled','manual',2),
  ('plain-deposit','enabled','manual',2),
  ('plain-restore','enabled','manual',2),
  ('plain-bulk','enabled','manual',2),
  ('opening-offline','enabled','manual',2),
  ('opening-deposit','enabled','manual',2),
  ('opening-restore','enabled','manual',2),
  ('opening-bulk','enabled','manual',2),
  ('offline-plain','enabled','manual',2),
  ('offline-opening','enabled','manual',2),
  ('offline-restore','enabled','manual',2),
  ('offline-bulk','enabled','manual',2),
  ('deposit-plain','enabled','manual',2),
  ('deposit-opening','enabled','manual',2),
  ('deposit-restore','enabled','manual',2),
  ('deposit-bulk','enabled','manual',2),
  ('restore-plain','enabled','manual',2),
  ('restore-opening','enabled','manual',2),
  ('restore-offline','enabled','manual',2),
  ('restore-deposit','enabled','manual',2),
  ('bulk-plain','enabled','manual',2),
  ('bulk-opening','enabled','manual',2),
  ('bulk-offline','enabled','manual',2),
  ('bulk-deposit','enabled','manual',2)
 ) AS f(suffix,control_status,limit_mode,manual_limit) LOOP
  -- Run 48154323056: the reconciled catalog retains package_code and
  -- its validation trigger. Supply the selected real catalog package
  -- explicitly on both tenant and subscription, without disabling it.
  INSERT INTO public.tenants(name,slug,status,package_code)
  VALUES('CB-A disposable quota fixture','cba-quota-race-fixture-'||fixture.suffix,'active',package)
  RETURNING id INTO tenant;
  IF NOT EXISTS(SELECT 1 FROM public.tenants t WHERE t.id=tenant AND t.package_code=package)
  THEN RAISE EXCEPTION 'CB_A_QUOTA_FIXTURE_TENANT_PACKAGE_MISMATCH'; END IF;
  -- Provision the single intended fixture branch before the subscription.
  -- The restored historical main-site trigger must preserve this branch.
  INSERT INTO public.sites(tenant_id,name,code,status)
  VALUES(tenant,'CB-A disposable site','CBA-Q-'||tenant::text,'active');
  INSERT INTO public.tenant_subscriptions(
   tenant_id,package_code,status,billing_cycle,started_at,ends_at,
   auto_renew,renewal_count,trial_duration_days,trial_enabled,trial_ends_at)
  VALUES(tenant,package,'active','monthly',now()-interval '1 day',
   now()+interval '20 days',false,0,NULL,false,NULL);
  IF (SELECT count(*) FROM public.sites s WHERE s.tenant_id=tenant)<>1
    OR NOT EXISTS(SELECT 1 FROM public.sites s WHERE s.tenant_id=tenant AND s.code='CBA-Q-'||tenant::text AND s.status='active')
  THEN RAISE EXCEPTION 'CB_A_QUOTA_FIXTURE_MAIN_SITE_CARDINALITY'; END IF;
  INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status,limit_mode,manual_limit)
  VALUES(tenant,'subscriber_management',fixture.control_status,fixture.limit_mode,fixture.manual_limit);
 END LOOP;
END $fixture$;
SET LOCAL ROLE service_role;
DO $verify_quota$
DECLARE expected record; tenant bigint; q record; s record; checked integer:=0;
BEGIN
 IF current_user<>'service_role' THEN RAISE EXCEPTION 'CB_A_SERVICE_ROLE_NOT_ACTIVE'; END IF;
 FOR expected IN SELECT * FROM (VALUES
  ('manual-two',true,2,'manual',true),
  ('reverse-two',true,2,'manual',true),
  ('offline-deposit',true,2,'manual',true),
  ('deposit-offline',true,2,'manual',true),
  ('restore-bulk',true,2,'manual',true),
  ('bulk-restore',true,2,'manual',true),
  ('plain-offline',true,2,'manual',true),
  ('plain-deposit',true,2,'manual',true),
  ('plain-restore',true,2,'manual',true),
  ('plain-bulk',true,2,'manual',true),
  ('opening-offline',true,2,'manual',true),
  ('opening-deposit',true,2,'manual',true),
  ('opening-restore',true,2,'manual',true),
  ('opening-bulk',true,2,'manual',true),
  ('offline-plain',true,2,'manual',true),
  ('offline-opening',true,2,'manual',true),
  ('offline-restore',true,2,'manual',true),
  ('offline-bulk',true,2,'manual',true),
  ('deposit-plain',true,2,'manual',true),
  ('deposit-opening',true,2,'manual',true),
  ('deposit-restore',true,2,'manual',true),
  ('deposit-bulk',true,2,'manual',true),
  ('restore-plain',true,2,'manual',true),
  ('restore-opening',true,2,'manual',true),
  ('restore-offline',true,2,'manual',true),
  ('restore-deposit',true,2,'manual',true),
  ('bulk-plain',true,2,'manual',true),
  ('bulk-opening',true,2,'manual',true),
  ('bulk-offline',true,2,'manual',true),
  ('bulk-deposit',true,2,'manual',true)
 ) AS e(suffix,enabled,quota_limit,limit_source,can_create) LOOP
  SELECT id INTO STRICT tenant FROM public.tenants WHERE slug='cba-quota-race-fixture-'||expected.suffix;
  SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_contract_v2(tenant);
  SELECT * INTO STRICT s FROM public.powerhub_subscriber_quota_summary_v2(tenant);
  IF ROW(q.eligible,q.enabled,q.active_count,q.effective_limit,q.limit_source)
     IS DISTINCT FROM ROW(true,expected.enabled,0,expected.quota_limit,expected.limit_source)
     OR ROW(s.eligible,s.enabled,s.current_count,s.quota_limit,s.limit_source,s.can_create,s.remaining)
     IS DISTINCT FROM ROW(true,expected.enabled,0,expected.quota_limit,expected.limit_source,expected.can_create,expected.quota_limit)
  THEN RAISE EXCEPTION 'CB_A_COMPOSED_QUOTA_FIXTURE_MISMATCH: %',expected.suffix; END IF;
  checked:=checked+1;
 END LOOP;
 IF checked<>30 THEN RAISE EXCEPTION 'CB_A_QUOTA_FIXTURE_COUNT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_QUOTA_RACE_FIXTURE_READY count=%; zero-subscriber read contract only',checked;
END $verify_quota$;
RESET ROLE;

-- Exercise the installed writer, not a stand-in or a direct subscriber insert.
-- Synthetic local identity is deliberately unrelated to deferred historic seeds.
-- No login, external requests, production identities, or changes to ACLs.
DO $writer_fixture$
DECLARE auth_id uuid:=gen_random_uuid(); actor bigint; t record; site bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable writer fixture only'; END IF;
 INSERT INTO auth.users(id,email,aud,role)
 VALUES(auth_id,'cba-quota-race-writer@example.invalid','authenticated','authenticated');
 INSERT INTO public.users(auth_user_id,name,email,role,account_status)
 VALUES(auth_id,'CB-A disposable actor','cba-quota-race-writer@example.invalid','user','active')
 ON CONFLICT(auth_user_id) DO NOTHING;
 SELECT id INTO STRICT actor FROM public.users WHERE auth_user_id=auth_id AND role='user' AND account_status='active';
 FOR t IN SELECT id,slug FROM public.tenants WHERE slug LIKE 'cba-quota-race-fixture-%' ORDER BY id LOOP
  SELECT s.id INTO STRICT site FROM public.sites s
   WHERE s.tenant_id=t.id AND s.code='CBA-Q-'||t.id::text AND s.status='active';
  IF (SELECT count(*) FROM public.sites s WHERE s.tenant_id=t.id)<>1
  THEN RAISE EXCEPTION 'CB_A_QUOTA_WRITER_FIXTURE_MAIN_SITE_CARDINALITY'; END IF;
  INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status)
  VALUES(t.id,actor,'owner',true,'active');
  INSERT INTO public.staff_profiles(tenant_id,site_id,user_id,role,is_active)
  VALUES(t.id,site,actor,'owner',true);
 END LOOP;
END $writer_fixture$;
COMMIT;
