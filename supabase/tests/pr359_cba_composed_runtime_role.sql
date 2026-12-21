-- Actual installed draft RPCs, service_role context, no business writes.
-- Invalid-input paths must fail before any write; this is not positive
-- business acceptance or proof of all payment writer roles.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
DO $guard$ BEGIN IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable role check only'; END IF; END $guard$;
SET LOCAL ROLE service_role;
DO $verify$
BEGIN
 IF current_user<>'service_role' THEN RAISE EXCEPTION 'CB_A_SERVICE_ROLE_NOT_ACTIVE'; END IF;
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(0,0,0,'cba-invalid-cursor',-1))
 THEN RAISE EXCEPTION 'CB_A_NEGATIVE_CURSOR_RETURNED_ROWS'; END IF;
 BEGIN
  PERFORM public.powerhub_claim_unified_automation_run_v2(0,0,0,'cba-invalid-attempt',NULL::uuid);
  RAISE EXCEPTION 'CB_A_INVALID_ATTEMPT_ACCEPTED';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'INVALID_AUTOMATION_ATTEMPT' THEN RAISE; END IF; END;
 BEGIN
  PERFORM public.powerhub_queue_automation_page_v2(0,0,0,'cba-invalid-page',NULL::uuid,0,'{}'::jsonb);
  RAISE EXCEPTION 'CB_A_INVALID_PAGE_ACCEPTED';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'INVALID_AUTOMATION_PAGE' THEN RAISE; END IF; END;
 BEGIN
  PERFORM public.powerhub_finish_unified_automation_run_v2(0,0,0,'cba-invalid-finish',NULL::uuid,'invalid',0,0,0,0,NULL);
  RAISE EXCEPTION 'CB_A_INVALID_FINISH_ACCEPTED';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'INVALID_AUTOMATION_RUN_RESULT' THEN RAISE; END IF; END;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A2_SERVICE_ROLE_NEGATIVE_PATHS_PASS';
END $verify$;
RESET ROLE;
ROLLBACK;

-- A1 positive read-contract acceptance on the real restored schema. These
-- synthetic tenant rows are not historical seed/identity reconciliation.
-- No role or policy changes, no disabled triggers, no external services.
BEGIN ISOLATION LEVEL REPEATABLE READ;
DO $fixture$
DECLARE package text; fixture record; tenant bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN
  RAISE EXCEPTION 'disposable quota fixture only';
 END IF;
 IF EXISTS(SELECT 1 FROM public.tenants WHERE slug LIKE 'cba-quota-fixture-%') THEN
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
  ('manual-zero','enabled','manual',0),
  ('manual-two','enabled','manual',2),
  ('opening-replay','enabled','manual',2),
  ('offline-replay','enabled','manual',2),
  ('deposit-replay','enabled','manual',2),
  ('compound-replay','enabled','manual',2),
  ('compound-rollback','enabled','manual',2),
  ('addon-inherit','enabled','inherit',NULL::integer),
  ('unlimited','enabled','unlimited',NULL::integer),
  ('disabled','disabled','manual',2)
 ) AS f(suffix,control_status,limit_mode,manual_limit) LOOP
  -- Run 48154323056: the reconciled catalog retains package_code and
  -- its validation trigger. Supply the selected real catalog package
  -- explicitly on both tenant and subscription, without disabling it.
  INSERT INTO public.tenants(name,slug,status,package_code)
  VALUES('CB-A disposable quota fixture','cba-quota-fixture-'||fixture.suffix,'active',package)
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
  ('manual-zero',true,0,'manual',false),
  ('manual-two',true,2,'manual',true),
  ('opening-replay',true,2,'manual',true),
  ('offline-replay',true,2,'manual',true),
  ('deposit-replay',true,2,'manual',true),
  ('compound-replay',true,2,'manual',true),
  ('compound-rollback',true,2,'manual',true),
  ('unlimited',true,NULL::integer,'unlimited',true),
  ('disabled',false,2,'manual',false)
 ) AS e(suffix,enabled,quota_limit,limit_source,can_create) LOOP
  SELECT id INTO STRICT tenant FROM public.tenants WHERE slug='cba-quota-fixture-'||expected.suffix;
  SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_contract_v2(tenant);
  SELECT * INTO STRICT s FROM public.powerhub_subscriber_quota_summary_v2(tenant);
  IF ROW(q.eligible,q.enabled,q.active_count,q.effective_limit,q.limit_source)
     IS DISTINCT FROM ROW(true,expected.enabled,0,expected.quota_limit,expected.limit_source)
     OR ROW(s.eligible,s.enabled,s.current_count,s.quota_limit,s.limit_source,s.can_create,s.remaining)
     IS DISTINCT FROM ROW(true,expected.enabled,0,expected.quota_limit,expected.limit_source,expected.can_create,expected.quota_limit)
  THEN RAISE EXCEPTION 'CB_A_COMPOSED_QUOTA_FIXTURE_MISMATCH: %',expected.suffix; END IF;
  checked:=checked+1;
 END LOOP;
 IF checked<>9 THEN RAISE EXCEPTION 'CB_A_QUOTA_FIXTURE_COUNT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A1_SERVICE_ROLE_QUOTA_FIXTURES_PASS count=%; zero-subscriber read contract only',checked;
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
 VALUES(auth_id,'cba-quota-writer@example.invalid','authenticated','authenticated');
 INSERT INTO public.users(auth_user_id,name,email,role,account_status)
 VALUES(auth_id,'CB-A disposable actor','cba-quota-writer@example.invalid','user','active')
 ON CONFLICT(auth_user_id) DO NOTHING;
 SELECT id INTO STRICT actor FROM public.users WHERE auth_user_id=auth_id AND role='user' AND account_status='active';
 FOR t IN SELECT id,slug FROM public.tenants WHERE slug LIKE 'cba-quota-fixture-%' ORDER BY id LOOP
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
-- Prove that the adopted staff status contract works under the actual
-- service_role after removal of SECURITY DEFINER. All rows roll back with
-- this existing disposable transaction; historical three-field contracts
-- are not treated as equivalent to the adopted lifecycle.
DO $staff_invoker_fixture$
DECLARE auth_id uuid:=gen_random_uuid(); staff_user bigint; tenant bigint; site bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable staff fixture only'; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=to_regprocedure('public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamp with time zone,timestamp with time zone,boolean)') AND NOT prosecdef AND proargnames @> ARRAY['archived_at','replayed']::text[]) THEN
  RETURN;
 END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-fixture-manual-two';
 INSERT INTO auth.users(id,email,aud,role) VALUES(auth_id,'cba-staff-invoker@example.invalid','authenticated','authenticated');
 INSERT INTO public.users(auth_user_id,name,email,role,account_status) VALUES(auth_id,'CB-A staff invoker','cba-staff-invoker@example.invalid','user','active') ON CONFLICT(auth_user_id) DO NOTHING;
 SELECT id INTO STRICT staff_user FROM public.users WHERE auth_user_id=auth_id;
 INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status) VALUES(tenant,staff_user,'member',true,'active');
 INSERT INTO public.staff_profiles(tenant_id,site_id,user_id,role,is_active) VALUES(tenant,site,staff_user,'manager',true);
END $staff_invoker_fixture$;
SET LOCAL ROLE service_role;
DO $staff_invoker_lifecycle$
DECLARE tenant bigint; site bigint; wrong_site bigint; actor bigint; profile bigint; owner_profile bigint; out_row record; starts timestamptz:=now(); ends timestamptz:=now()+interval '1 hour'; before_profile jsonb; before_audits bigint; test_op text; blocked integer:=0;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=to_regprocedure('public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamp with time zone,timestamp with time zone,boolean)') AND NOT prosecdef AND proargnames @> ARRAY['archived_at','replayed']::text[]) THEN RETURN; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-fixture-manual-two';
 SELECT s.id INTO STRICT wrong_site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-fixture-manual-zero';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-writer@example.invalid';
 SELECT sp.id INTO STRICT profile FROM public.staff_profiles sp JOIN public.users u ON u.id=sp.user_id WHERE sp.tenant_id=tenant AND u.email='cba-staff-invoker@example.invalid';
 SELECT id INTO STRICT owner_profile FROM public.staff_profiles WHERE tenant_id=tenant AND user_id=actor AND role='owner';
 BEGIN
  PERFORM public.powerhub_update_staff_profile_status(tenant,wrong_site,actor,profile,'suspend',starts,ends,NULL);
  RAISE EXCEPTION 'CB_A_WRONG_SITE_ACCEPTED';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'SITE_OUT_OF_SCOPE' THEN RAISE; END IF; END;
 BEGIN
  PERFORM public.powerhub_update_staff_profile_status(tenant,site,actor,owner_profile,'archive',NULL,NULL,false);
  RAISE EXCEPTION 'CB_A_OWNER_ARCHIVED';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'OWNER_PROFILE_PROTECTED' THEN RAISE; END IF; END;
 SELECT * INTO STRICT out_row FROM public.powerhub_update_staff_profile_status(tenant,site,actor,profile,'suspend',starts,ends,NULL);
 IF out_row.profile_id IS DISTINCT FROM profile OR out_row.suspension_ends_at IS DISTINCT FROM ends OR out_row.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_STAFF_INVOKER_SUSPEND'; END IF;
 SELECT * INTO STRICT out_row FROM public.powerhub_update_staff_profile_status(tenant,site,actor,profile,'suspend',starts,ends,NULL);
 IF out_row.replayed IS DISTINCT FROM true THEN RAISE EXCEPTION 'CB_A_STAFF_INVOKER_REPLAY'; END IF;
 -- Exercise invalid operations on a suspended row: a silent clear would
 -- change both the row and audit. The legacy runtime without this candidate
 -- guard is intentionally not certified by this additional assertion.
 IF position('if p_operation is null or p_operation not in' in pg_get_functiondef(to_regprocedure('public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamp with time zone,timestamp with time zone,boolean)')))>0 THEN
  SELECT to_jsonb(sp) INTO STRICT before_profile FROM public.staff_profiles sp WHERE sp.id=profile;
  SELECT count(*) INTO before_audits FROM public.audit_logs a WHERE a.tenant_id=tenant AND a.entity_type='staff_profile' AND a.entity_id=profile::text;
  FOREACH test_op IN ARRAY ARRAY[NULL::text,'set_active','unknown'] LOOP
   BEGIN
    PERFORM public.powerhub_update_staff_profile_status(tenant,site,actor,profile,test_op,NULL,NULL,NULL);
   EXCEPTION WHEN SQLSTATE 'P0001' THEN
    IF SQLERRM<>'INVALID_STAFF_STATUS_OPERATION' THEN RAISE; END IF;
    blocked:=blocked+1;
   END;
  END LOOP;
  IF blocked<>3 THEN RAISE EXCEPTION 'CB_A_STAFF_INVALID_OPERATION_ACCEPTED'; END IF;
  BEGIN
   UPDATE public.users SET account_status='locked' WHERE id=actor;
   PERFORM public.powerhub_update_staff_profile_status(tenant,site,actor,profile,'clear_suspension',NULL,NULL,NULL);
   RAISE EXCEPTION 'CB_A_LOCKED_ACTOR_ACCEPTED';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'ACTOR_NOT_FOUND' THEN RAISE; END IF; END;
  IF (SELECT to_jsonb(sp) FROM public.staff_profiles sp WHERE sp.id=profile) IS DISTINCT FROM before_profile
    OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=tenant AND a.entity_type='staff_profile' AND a.entity_id=profile::text)<>before_audits
    OR (SELECT account_status FROM public.users WHERE id=actor)<>'active'
  THEN RAISE EXCEPTION 'CB_A_STAFF_INVALID_OPERATION_SIDE_EFFECT'; END IF;
  RAISE NOTICE 'PR359_CBA_STAFF_INVALID_INPUT_AND_LOCKED_ACTOR_PASS invalid_operations=3 locked_actor=1 row_and_audit_unchanged=true';
 END IF;
 SELECT * INTO STRICT out_row FROM public.powerhub_update_staff_profile_status(tenant,site,actor,profile,'clear_suspension',NULL,NULL,NULL);
 IF out_row.suspension_ends_at IS NOT NULL OR out_row.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_STAFF_INVOKER_CLEAR'; END IF;
 RAISE NOTICE 'PR359_CBA_STAFF_STATUS_INVOKER_LIFECYCLE_PASS; service_role suspend/replay/clear, wrong site and owner archive denied';
END $staff_invoker_lifecycle$;
RESET ROLE;
DO $addon_actor$
DECLARE auth_id uuid:=gen_random_uuid();
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable addon actor only'; END IF;
 INSERT INTO auth.users(id,email,aud,role) VALUES(auth_id,'cba-addon-reviewer@example.invalid','authenticated','authenticated');
 INSERT INTO public.users(auth_user_id,name,email,role,platform_role,account_status)
 VALUES(auth_id,'CB-A addon reviewer','cba-addon-reviewer@example.invalid','admin','platform_admin','active')
 ON CONFLICT(auth_user_id) DO UPDATE SET role='admin',platform_role='platform_admin';
END $addon_actor$;
SET LOCAL ROLE service_role;
DO $addon$
DECLARE tenant bigint; site bigint; owner_actor bigint; reviewer bigint; base integer; q record; requested record; decision record; sub record;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role' THEN RAISE EXCEPTION 'disposable addon only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-fixture-addon-inherit';
 SELECT id INTO STRICT owner_actor FROM public.users WHERE email='cba-quota-writer@example.invalid';
 SELECT id INTO STRICT reviewer FROM public.users WHERE email='cba-addon-reviewer@example.invalid' AND role='admin' AND platform_role='platform_admin';
 base:=public.powerhub_effective_tenant_quota(tenant,'subscribers');
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF base IS NULL OR base<0 OR ROW(q.eligible,q.enabled,q.current_count,q.quota_limit,q.remaining,q.limit_source) IS DISTINCT FROM ROW(true,true,0,base,base,'catalog_and_approved_addons'::text)
 THEN RAISE EXCEPTION 'CB_A_ADDON_BASE_CONTRACT'; END IF;
 SELECT * INTO STRICT requested FROM public.powerhub_request_tenant_addon(tenant,site,owner_actor,'subscribers50',2,'Disposable quota test');
 IF requested.request_id IS NULL OR requested.already_requested IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_ADDON_REQUEST'; END IF;
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF q.quota_limit IS DISTINCT FROM base THEN RAISE EXCEPTION 'CB_A_ADDON_PENDING_COUNTED'; END IF;
 SELECT * INTO STRICT decision FROM public.powerhub_admin_review_tenant_addon_request(reviewer,requested.request_id,'approved','Disposable quota test',2);
 IF decision.success IS DISTINCT FROM true OR decision.status IS DISTINCT FROM 'approved' OR decision.ends_at IS NULL THEN RAISE EXCEPTION 'CB_A_ADDON_APPROVAL'; END IF;
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF ROW(q.quota_limit,q.remaining,q.can_create) IS DISTINCT FROM ROW(base+100,base+100,true)
 OR public.powerhub_effective_tenant_quota(tenant,'subscribers',decision.ends_at-interval '1 microsecond') IS DISTINCT FROM base+100
 OR public.powerhub_effective_tenant_quota(tenant,'subscribers',decision.ends_at) IS DISTINCT FROM base
 OR public.powerhub_effective_tenant_quota(tenant,'subscribers',decision.ends_at+interval '1 microsecond') IS DISTINCT FROM base
 THEN RAISE EXCEPTION 'CB_A_ADDON_APPROVED_OR_EXPIRY_BOUNDARY'; END IF;
 SELECT * INTO STRICT sub FROM public.powerhub_create_subscriber(tenant,site,owner_actor,'CB-A addon subscriber','0000000144',NULL,NULL,'residential',gen_random_uuid(),9999);
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF sub.replayed IS DISTINCT FROM false OR ROW(q.current_count,q.quota_limit,q.remaining) IS DISTINCT FROM ROW(1,base+100,base+99)
 THEN RAISE EXCEPTION 'CB_A_ADDON_ADMISSION'; END IF;
 SELECT * INTO STRICT requested FROM public.powerhub_request_tenant_addon(tenant,site,owner_actor,'subscribers50',1,'Disposable rejected addon');
 SELECT * INTO STRICT decision FROM public.powerhub_admin_review_tenant_addon_request(reviewer,requested.request_id,'rejected','Disposable rejected addon',NULL);
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF decision.status IS DISTINCT FROM 'rejected' OR ROW(q.quota_limit,q.remaining) IS DISTINCT FROM ROW(base+100,base+99)
 THEN RAISE EXCEPTION 'CB_A_ADDON_REJECTION_COUNTED'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A1_ADDON_REQUEST_APPROVAL_EXPIRY_PASS; real request and review RPCs; synthetic tenant';
END $addon$;
DO $verify_writers$
DECLARE actor bigint; tenant bigint; site bigint; other_tenant bigint; other_site bigint;
 first_row record; second_row record; replay_row record; third_row record; lifecycle record; q record;
 first_op uuid:=gen_random_uuid(); archive_op uuid:=gen_random_uuid(); restore_op uuid:=gen_random_uuid();
BEGIN
 IF current_user<>'service_role' THEN RAISE EXCEPTION 'CB_A_SERVICE_ROLE_NOT_ACTIVE'; END IF;
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-writer@example.invalid';
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 WHERE t.slug='cba-quota-fixture-manual-two';
 SELECT * INTO STRICT first_row FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A first','0000000101',NULL,NULL,'residential',first_op,9999);
 SELECT * INTO STRICT second_row FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A second','0000000102',NULL,NULL,'residential',gen_random_uuid(),9999);
 IF first_row.replayed OR second_row.replayed OR first_row.subscriber_id=second_row.subscriber_id OR first_row.subscriber_no=second_row.subscriber_no
 THEN RAISE EXCEPTION 'CB_A_WRITER_CREATE_IDENTITY_MISMATCH'; END IF;
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF ROW(q.current_count,q.quota_limit,q.remaining,q.can_create) IS DISTINCT FROM ROW(2,2,0,false)
 THEN RAISE EXCEPTION 'CB_A_WRITER_FULL_QUOTA_MISMATCH'; END IF;
 SELECT * INTO STRICT replay_row FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A first','0000000101',NULL,NULL,'residential',first_op,9999);
 IF ROW(replay_row.subscriber_id,replay_row.subscriber_no,replay_row.replayed)
 IS DISTINCT FROM ROW(first_row.subscriber_id,first_row.subscriber_no,true)
 THEN RAISE EXCEPTION 'CB_A_WRITER_REPLAY_MISMATCH'; END IF;
 BEGIN
  PERFORM public.powerhub_create_subscriber(tenant,site,actor,'CB-A blocked','0000000103',NULL,NULL,'residential',gen_random_uuid(),9999);
  RAISE EXCEPTION 'CB_A_WRITER_QUOTA_NOT_ENFORCED';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END;
 SELECT * INTO STRICT lifecycle FROM public.powerhub_change_subscriber_lifecycle(tenant,site,actor,first_row.subscriber_id,'archive',archive_op);
 IF lifecycle.replayed OR lifecycle.archived_at IS NULL THEN RAISE EXCEPTION 'CB_A_WRITER_ARCHIVE_MISMATCH'; END IF;
 SELECT * INTO STRICT replay_row FROM public.powerhub_change_subscriber_lifecycle(tenant,site,actor,first_row.subscriber_id,'archive',archive_op);
 IF replay_row.replayed IS DISTINCT FROM true OR replay_row.archived_at IS DISTINCT FROM lifecycle.archived_at
 THEN RAISE EXCEPTION 'CB_A_WRITER_ARCHIVE_REPLAY_MISMATCH'; END IF;
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF ROW(q.current_count,q.remaining,q.can_create) IS DISTINCT FROM ROW(1,1,true)
 THEN RAISE EXCEPTION 'CB_A_WRITER_ARCHIVED_COUNT_MISMATCH'; END IF;
 SELECT * INTO STRICT third_row FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A third','0000000103',NULL,NULL,'residential',gen_random_uuid(),9999);
 BEGIN
  PERFORM public.powerhub_change_subscriber_lifecycle(tenant,site,actor,first_row.subscriber_id,'restore',restore_op);
  RAISE EXCEPTION 'CB_A_WRITER_RESTORE_QUOTA_NOT_ENFORCED';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END;
 PERFORM public.powerhub_change_subscriber_lifecycle(tenant,site,actor,third_row.subscriber_id,'archive',gen_random_uuid());
 SELECT * INTO STRICT lifecycle FROM public.powerhub_change_subscriber_lifecycle(tenant,site,actor,first_row.subscriber_id,'restore',restore_op);
 IF lifecycle.replayed OR lifecycle.archived_at IS NOT NULL THEN RAISE EXCEPTION 'CB_A_WRITER_RESTORE_MISMATCH'; END IF;
 SELECT * INTO STRICT replay_row FROM public.powerhub_change_subscriber_lifecycle(tenant,site,actor,first_row.subscriber_id,'restore',restore_op);
 IF replay_row.replayed IS DISTINCT FROM true OR replay_row.archived_at IS NOT NULL
 THEN RAISE EXCEPTION 'CB_A_WRITER_RESTORE_REPLAY_MISMATCH'; END IF;
 IF (SELECT count(*) FROM public.offline_sync_operations
     WHERE tenant_id=tenant AND site_id=site AND user_id=actor
       AND operation_type='subscriber_lifecycle' AND entity_type='subscriber'
       AND entity_id=first_row.subscriber_id
       AND client_operation_id IN (archive_op::text,restore_op::text))<>2
 THEN RAISE EXCEPTION 'CB_A_WRITER_LIFECYCLE_IDEMPOTENCY_JOURNAL_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A1_LIFECYCLE_IDEMPOTENCY_PASS; sequential SQL only';
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF ROW(q.current_count,q.remaining,q.can_create) IS DISTINCT FROM ROW(2,0,false)
 THEN RAISE EXCEPTION 'CB_A_WRITER_RESTORED_COUNT_MISMATCH'; END IF;
 IF (SELECT count(*) FROM public.mobile_subscriber_change_log WHERE tenant_id=tenant AND branch_id=site AND subscriber_id=first_row.subscriber_id AND change_type='touch')<3
 THEN RAISE EXCEPTION 'CB_A_WRITER_MOBILE_JOURNAL_MISSING'; END IF;
 SELECT t.id,s.id INTO STRICT other_tenant,other_site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 WHERE t.slug='cba-quota-fixture-disabled';
 BEGIN
  PERFORM public.powerhub_create_subscriber(other_tenant,other_site,actor,'CB-A disabled','0000000104',NULL,NULL,'residential',gen_random_uuid(),9999);
  RAISE EXCEPTION 'CB_A_WRITER_DISABLED_NOT_ENFORCED';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'SUBSCRIBER_FEATURE_DISABLED' THEN RAISE; END IF; END;
 SELECT t.id,s.id INTO STRICT other_tenant,other_site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 WHERE t.slug='cba-quota-fixture-unlimited';
 -- The same phone in a different tenant is allowed; duplicates inside
 -- that tenant must fail even when the quota is unlimited.
 SELECT * INTO STRICT replay_row FROM public.powerhub_create_subscriber(other_tenant,other_site,actor,'CB-A unlimited','0000000101',NULL,NULL,'residential',gen_random_uuid(),0);
 BEGIN
  PERFORM public.powerhub_create_subscriber(other_tenant,other_site,actor,'CB-A duplicate','0000000101',NULL,NULL,'residential',gen_random_uuid(),0);
  RAISE EXCEPTION 'CB_A_WRITER_PHONE_DUPLICATE_NOT_ENFORCED';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'DUPLICATE_SUBSCRIBER_PHONE' THEN RAISE; END IF; END;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A1_PHONE_TENANT_SCOPE_PASS; sequential SQL only';
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(other_tenant);
 IF replay_row.replayed OR ROW(q.current_count,q.quota_limit,q.remaining,q.can_create) IS DISTINCT FROM ROW(1,NULL::integer,NULL::integer,true)
 THEN RAISE EXCEPTION 'CB_A_WRITER_UNLIMITED_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A1_PLAIN_LIFECYCLE_REPLAY_MOBILE_JOURNAL_PASS; sequential SQL only';
END $verify_writers$;

-- Approved opening reading through the installed RPC; not a direct meter insert.
-- Same-transaction, same-operation replay and no-billing checks only.
DO $verify_opening$
DECLARE actor bigint; tenant bigint; site bigint; zero_tenant bigint; zero_site bigint;
 created_row record; repeated_row record; q record; reading_row record;
 op uuid:=gen_random_uuid(); reading_time timestamptz:=now();
BEGIN
 IF current_user<>'service_role' THEN RAISE EXCEPTION 'CB_A_SERVICE_ROLE_NOT_ACTIVE'; END IF;
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-writer@example.invalid';
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 WHERE t.slug='cba-quota-fixture-unlimited';
 SELECT * INTO STRICT created_row FROM public.powerhub_create_subscriber_with_opening_reading(
   tenant,site,actor,'CB-A opening reading','0000000105',NULL,NULL,'residential',op,0,125.5,reading_time,NULL,NULL,true);
 IF created_row.replayed IS DISTINCT FROM false OR created_row.opening_reading_id IS NULL
    OR created_row.opening_reading_status IS DISTINCT FROM 'approved'
 THEN RAISE EXCEPTION 'CB_A_OPENING_CREATE_MISMATCH'; END IF;
 SELECT mr.* INTO STRICT reading_row FROM public.meter_readings mr
 WHERE mr.tenant_id=tenant AND mr.subscriber_id=created_row.subscriber_id AND mr.id=created_row.opening_reading_id;
 IF reading_row.is_opening_baseline IS DISTINCT FROM true OR reading_row.status IS DISTINCT FROM 'approved'
    OR reading_row.reading_value IS DISTINCT FROM 125.5::numeric
    OR reading_row.consumption_kwh IS DISTINCT FROM 0::numeric
 THEN RAISE EXCEPTION 'CB_A_OPENING_BASELINE_MISMATCH'; END IF;
 SELECT * INTO STRICT repeated_row FROM public.powerhub_create_subscriber_with_opening_reading(
   tenant,site,actor,'CB-A opening reading','0000000105',NULL,NULL,'residential',op,0,125.5,reading_time,NULL,NULL,true);
 IF ROW(repeated_row.subscriber_id,repeated_row.opening_reading_id,repeated_row.replayed)
 IS DISTINCT FROM ROW(created_row.subscriber_id,created_row.opening_reading_id,true)
 THEN RAISE EXCEPTION 'CB_A_OPENING_REPLAY_MISMATCH'; END IF;
 IF (SELECT count(*) FROM public.meter_readings mr WHERE mr.tenant_id=tenant AND mr.subscriber_id=created_row.subscriber_id)<>1
 OR EXISTS(SELECT 1 FROM public.invoices i WHERE i.tenant_id=tenant AND i.subscriber_id=created_row.subscriber_id)
 THEN RAISE EXCEPTION 'CB_A_OPENING_DUPLICATE_OR_BILLED'; END IF;
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF ROW(q.current_count,q.quota_limit,q.remaining,q.can_create) IS DISTINCT FROM ROW(2,NULL::integer,NULL::integer,true)
 THEN RAISE EXCEPTION 'CB_A_OPENING_QUOTA_MISMATCH'; END IF;
 SELECT t.id,s.id INTO STRICT zero_tenant,zero_site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 WHERE t.slug='cba-quota-fixture-manual-zero';
 BEGIN
  PERFORM public.powerhub_create_subscriber_with_opening_reading(
   zero_tenant,zero_site,actor,'CB-A blocked opening','0000000106',NULL,NULL,'residential',gen_random_uuid(),9999,10,reading_time,NULL,NULL,true);
  RAISE EXCEPTION 'CB_A_OPENING_ZERO_QUOTA_NOT_ENFORCED';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END;
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(zero_tenant);
 IF q.current_count IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'CB_A_OPENING_DENIED_SIDE_EFFECT'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A1_OPENING_BASELINE_PASS; sequential SQL only';
END $verify_opening$;

-- Independently prove the archived-row regression without waiting for the
-- multi-session matrix. Roll back this case to preserve the bulk fixture.
DO $opening_archived_quota$
DECLARE tenant bigint; site bigint; actor bigint; archived_id bigint; created record; q record;
 archived_before bigint; total_before bigint; journal_before jsonb;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role' THEN RAISE EXCEPTION 'disposable opening quota only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-fixture-manual-two';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-writer@example.invalid';
 SELECT s.id INTO STRICT archived_id FROM public.subscribers s WHERE s.tenant_id=tenant AND s.site_id=site AND s.phone='0000000102' AND s.archived_at IS NULL;
 -- Prior lifecycle fixture already archived a third subscriber.
 SELECT count(*) FILTER (WHERE s.archived_at IS NOT NULL),count(*) INTO archived_before,total_before FROM public.subscribers s WHERE s.tenant_id=tenant;
 SELECT jsonb_agg(to_jsonb(o) ORDER BY o.client_operation_id,o.operation_type) INTO journal_before FROM public.offline_sync_operations o WHERE o.tenant_id=tenant;
 BEGIN
  PERFORM public.powerhub_change_subscriber_lifecycle(tenant,site,actor,archived_id,'archive',gen_random_uuid());
  SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
  IF ROW(q.current_count,q.quota_limit,q.remaining,q.can_create) IS DISTINCT FROM ROW(1,2,1,true)
  THEN RAISE EXCEPTION 'CB_A_OPENING_ARCHIVED_QUOTA_PRECONDITION'; END IF;
  SELECT * INTO STRICT created FROM public.powerhub_create_subscriber_with_opening_reading(
   tenant,site,actor,'CB-A opening after archive','0000000188',NULL,NULL,'residential',gen_random_uuid(),9999,10,now(),NULL,NULL,true);
  SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
  IF created.replayed IS DISTINCT FROM false OR created.opening_reading_id IS NULL
  OR ROW(q.current_count,q.quota_limit,q.remaining,q.can_create) IS DISTINCT FROM ROW(2,2,0,false)
  OR (SELECT count(*) FROM public.subscribers s WHERE s.tenant_id=tenant AND s.archived_at IS NOT NULL)<>archived_before+1
  OR (SELECT count(*) FROM public.subscribers s WHERE s.tenant_id=tenant)<>total_before+1
  OR NOT EXISTS(SELECT 1 FROM public.subscribers s WHERE s.id=archived_id AND s.tenant_id=tenant AND s.site_id=site AND s.archived_at IS NOT NULL)
  OR NOT EXISTS(SELECT 1 FROM public.meter_readings m WHERE m.tenant_id=tenant AND m.subscriber_id=created.subscriber_id AND m.id=created.opening_reading_id AND m.is_opening_baseline AND m.status='approved' AND m.consumption_kwh=0)
  OR EXISTS(SELECT 1 FROM public.invoices i WHERE i.tenant_id=tenant AND i.subscriber_id=created.subscriber_id)
  THEN RAISE EXCEPTION 'CB_A_OPENING_ARCHIVED_QUOTA_RESULT'; END IF;
  BEGIN
   PERFORM public.powerhub_change_subscriber_lifecycle(tenant,site,actor,archived_id,'restore',gen_random_uuid());
   RAISE EXCEPTION 'CB_A_OPENING_ARCHIVED_QUOTA_OVERFLOW';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END;
  RAISE EXCEPTION 'CB_A_OPENING_ARCHIVED_QUOTA_FIXTURE_ROLLBACK';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'CB_A_OPENING_ARCHIVED_QUOTA_FIXTURE_ROLLBACK' THEN RAISE; END IF; END;
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF ROW(q.current_count,q.remaining) IS DISTINCT FROM ROW(2,0)
 OR (SELECT count(*) FROM public.subscribers s WHERE s.tenant_id=tenant AND s.archived_at IS NOT NULL)<>archived_before
 OR (SELECT count(*) FROM public.subscribers s WHERE s.tenant_id=tenant)<>total_before
 OR NOT EXISTS(SELECT 1 FROM public.subscribers s WHERE s.id=archived_id AND s.tenant_id=tenant AND s.site_id=site AND s.archived_at IS NULL)
 OR (SELECT jsonb_agg(to_jsonb(o) ORDER BY o.client_operation_id,o.operation_type) FROM public.offline_sync_operations o WHERE o.tenant_id=tenant) IS DISTINCT FROM journal_before
 OR EXISTS(SELECT 1 FROM public.subscribers s WHERE s.tenant_id=tenant AND s.phone='0000000188')
 THEN RAISE EXCEPTION 'CB_A_OPENING_ARCHIVED_QUOTA_ROLLBACK'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A1_OPENING_ARCHIVED_QUOTA_PASS; canonical active count, restore denied, no residue';
END $opening_archived_quota$;

-- Bulk import uses a freed quota slot. Assert partial result and exact replay.
DO $verify_bulk$
DECLARE actor bigint; tenant bigint; site bigint; archived_id bigint; imported_id bigint;
 first_result record; replay_result record; q record;
 op text:=gen_random_uuid()::text; fingerprint text:='cba-bulk-fixture-v1'; before_money jsonb; after_money jsonb; update_op text:=gen_random_uuid()::text; update_batch jsonb; update_result record;
 batch jsonb:='[{"sourceRow":2,"fullName":"CB-A bulk first","phone":"0000000107","subscriptionType":"residential","openingReading":40,"openingReadingApproved":true,"importedDepositStatistic":"125.50"},{"sourceRow":3,"fullName":"CB-A bulk overflow","phone":"0000000108","subscriptionType":"residential"}]'::jsonb;
BEGIN
 IF current_user<>'service_role' THEN RAISE EXCEPTION 'CB_A_SERVICE_ROLE_NOT_ACTIVE'; END IF;
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-writer@example.invalid';
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 WHERE t.slug='cba-quota-fixture-manual-two';
 SELECT s.id INTO STRICT archived_id FROM public.subscribers s WHERE s.tenant_id=tenant AND s.site_id=site AND s.phone='0000000102';
 PERFORM public.powerhub_change_subscriber_lifecycle(tenant,site,actor,archived_id,'archive',gen_random_uuid());
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF ROW(q.current_count,q.remaining) IS DISTINCT FROM ROW(1,1) THEN RAISE EXCEPTION 'CB_A_BULK_FIXTURE_QUOTA_MISMATCH'; END IF;
 SELECT jsonb_build_array(
  (SELECT count(*) FROM public.payments WHERE tenant_id=tenant),
  (SELECT count(*) FROM public.account_transactions WHERE tenant_id=tenant),
  (SELECT count(*) FROM public.subscriber_balance_ledger WHERE tenant_id=tenant),
  (SELECT count(*) FROM public.financial_gl_entries WHERE tenant_id=tenant),
  (SELECT count(*) FROM public.notification_messages WHERE tenant_id=tenant)
 ) INTO before_money;
 SELECT * INTO STRICT first_result FROM public.powerhub_bulk_upsert_subscribers(tenant,site,actor,batch,false,9999,op,fingerprint);
 IF first_result.replayed IS DISTINCT FROM false
 OR jsonb_array_length(first_result.created) IS DISTINCT FROM 1
 OR jsonb_array_length(first_result.updated) IS DISTINCT FROM 0
 OR jsonb_array_length(first_result.failed) IS DISTINCT FROM 1
 OR (first_result.created->0->>'sourceRow')::integer IS DISTINCT FROM 2
 OR (first_result.failed->0->>'sourceRow')::integer IS DISTINCT FROM 3
 THEN RAISE EXCEPTION 'CB_A_BULK_PARTIAL_QUOTA_MISMATCH'; END IF;
 imported_id:=(first_result.created->0->>'id')::bigint;
 IF NOT EXISTS(SELECT 1 FROM public.meter_readings mr WHERE mr.tenant_id=tenant AND mr.subscriber_id=imported_id
 AND mr.is_opening_baseline AND mr.status='approved' AND mr.reading_value=40 AND mr.consumption_kwh=0)
 OR EXISTS(SELECT 1 FROM public.invoices i WHERE i.tenant_id=tenant AND i.subscriber_id=imported_id)
 THEN RAISE EXCEPTION 'CB_A_BULK_OPENING_BASELINE_MISMATCH'; END IF;
 SELECT * INTO STRICT replay_result FROM public.powerhub_bulk_upsert_subscribers(tenant,site,actor,batch,false,9999,op,fingerprint);
 IF ROW(replay_result.created,replay_result.updated,replay_result.failed,replay_result.replayed)
 IS DISTINCT FROM ROW(first_result.created,first_result.updated,first_result.failed,true)
 THEN RAISE EXCEPTION 'CB_A_BULK_REPLAY_MISMATCH'; END IF;
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF ROW(q.current_count,q.remaining,q.can_create) IS DISTINCT FROM ROW(2,0,false)
 OR EXISTS(SELECT 1 FROM public.subscribers s WHERE s.tenant_id=tenant AND s.phone='0000000108')
 OR (SELECT count(*) FROM public.offline_sync_operations o WHERE o.tenant_id=tenant AND o.site_id=site AND o.user_id=actor
 AND o.client_operation_id=op AND o.operation_type='subscriber_bulk_import')<>1
 THEN RAISE EXCEPTION 'CB_A_BULK_REPLAY_SIDE_EFFECT'; END IF;
 IF position('importedDepositStatistic' in pg_get_functiondef(to_regprocedure('public.powerhub_bulk_upsert_subscribers(bigint,bigint,bigint,jsonb,boolean,integer,text,text)')))>0 THEN
  IF first_result.created->0->>'importedDepositStatistic' IS DISTINCT FROM '125.50'
  OR first_result.created->0->>'depositTreatment' IS DISTINCT FROM 'statistics_only'
  OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=tenant AND a.site_id=site AND a.entity_type='subscriber'
    AND a.entity_id=imported_id::text AND a.action='bulk_import_create' AND a.after_data->>'importedDepositStatistic'='125.50'
    AND a.after_data->>'depositTreatment'='statistics_only' AND a.after_data->>'operationId'=op)<>1
  THEN RAISE EXCEPTION 'CB_A_BULK_STATISTICS_NOT_RETAINED'; END IF;
  BEGIN
   PERFORM public.powerhub_bulk_upsert_subscribers(tenant,site,actor,jsonb_build_array(batch->0,batch->0),true,9999,gen_random_uuid()::text,'duplicate-rows');
   RAISE EXCEPTION 'CB_A_BULK_DUPLICATE_ROW_ACCEPTED';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'INVALID_BULK_ROWS' THEN RAISE; END IF; END;
  SELECT * INTO STRICT replay_result FROM public.powerhub_bulk_upsert_subscribers(tenant,site,actor,
   '[{"sourceRow":4,"fullName":"CB-A invalid statistic","phone":"0000000109","subscriptionType":"residential","importedDepositStatistic":"125.500"}]'::jsonb,
   false,9999,gen_random_uuid()::text,'invalid-statistics-precision');
  IF jsonb_array_length(replay_result.created)<>0 OR jsonb_array_length(replay_result.updated)<>0
   OR jsonb_array_length(replay_result.failed)<>1
   OR replay_result.failed->0->>'reason' IS DISTINCT FROM 'INVALID_IMPORTED_DEPOSIT_STATISTIC'
   OR EXISTS(SELECT 1 FROM public.subscribers s WHERE s.tenant_id=tenant AND s.phone='0000000109')
  THEN RAISE EXCEPTION 'CB_A_BULK_INVALID_STATISTIC_ACCEPTED'; END IF;
  -- Updating a previously imported subscriber records a second statistical
  -- observation without overwriting the original opening reading or posting.
  update_batch:=jsonb_build_array(jsonb_build_object('sourceRow',5,'fullName','CB-A bulk first','phone','0000000107',
   'subscriptionType','residential','subscriberNo',first_result.created->0->>'subscriberNo','importedDepositStatistic','150.75'));
  SELECT * INTO STRICT update_result FROM public.powerhub_bulk_upsert_subscribers(tenant,site,actor,update_batch,true,9999,update_op,'stat-update-v1');
  IF update_result.replayed OR jsonb_array_length(update_result.created)<>0 OR jsonb_array_length(update_result.failed)<>0
   OR jsonb_array_length(update_result.updated)<>1 OR (update_result.updated->0->>'id')::bigint IS DISTINCT FROM imported_id
   OR update_result.updated->0->>'importedDepositStatistic' IS DISTINCT FROM '150.75'
   OR update_result.updated->0->>'depositTreatment' IS DISTINCT FROM 'statistics_only'
  THEN RAISE EXCEPTION 'CB_A_BULK_STATISTIC_UPDATE_MISMATCH'; END IF;
  SELECT * INTO STRICT replay_result FROM public.powerhub_bulk_upsert_subscribers(tenant,site,actor,update_batch,true,9999,update_op,'stat-update-v1');
  IF ROW(replay_result.created,replay_result.updated,replay_result.failed,replay_result.replayed)
     IS DISTINCT FROM ROW(update_result.created,update_result.updated,update_result.failed,true)
  THEN RAISE EXCEPTION 'CB_A_BULK_STATISTIC_UPDATE_REPLAY_MISMATCH'; END IF;
  BEGIN
   PERFORM public.powerhub_bulk_upsert_subscribers(tenant,site,actor,jsonb_set(update_batch,'{0,importedDepositStatistic}','"151.75"'),true,9999,update_op,'stat-update-v2');
   RAISE EXCEPTION 'CB_A_BULK_STATISTIC_CHANGED_REPLAY_ACCEPTED';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OPERATION_CONFLICT' THEN RAISE; END IF; END;
  IF (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=tenant AND a.site_id=site AND a.entity_id=imported_id::text
   AND a.action='bulk_import_deposit_statistic' AND a.after_data->>'operationId'=update_op AND a.after_data->>'importedDepositStatistic'='150.75')<>1
   OR (SELECT count(*) FROM public.meter_readings mr WHERE mr.tenant_id=tenant AND mr.subscriber_id=imported_id AND mr.is_opening_baseline AND mr.reading_value=40)<>1
  THEN RAISE EXCEPTION 'CB_A_BULK_STATISTIC_UPDATE_SIDE_EFFECT'; END IF;
  RAISE NOTICE 'PR359_CBA_BULK_STATISTICS_UPDATE_REPLAY_CONFLICT_PASS';
  RAISE NOTICE 'PR359_CBA_BULK_STATISTICS_BAD_PRECISION_DENIED';
  RAISE NOTICE 'PR359_CBA_BULK_STATISTICS_AND_DUPLICATE_ROW_BOUNDARY_PASS';
 END IF;
 SELECT jsonb_build_array(
  (SELECT count(*) FROM public.payments WHERE tenant_id=tenant),
  (SELECT count(*) FROM public.account_transactions WHERE tenant_id=tenant),
  (SELECT count(*) FROM public.subscriber_balance_ledger WHERE tenant_id=tenant),
  (SELECT count(*) FROM public.financial_gl_entries WHERE tenant_id=tenant),
  (SELECT count(*) FROM public.notification_messages WHERE tenant_id=tenant)
 ) INTO after_money;
 IF after_money IS DISTINCT FROM before_money THEN RAISE EXCEPTION 'CB_A_BULK_STATISTICS_FINANCIAL_SIDE_EFFECT'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A1_BULK_PARTIAL_QUOTA_BASELINE_REPLAY_PASS; sequential SQL only';
END $verify_bulk$;

-- Reserve an offline subscriber number and consume it through the real RPC.
-- No synthetic claim insert and no hosted/device session or HTTP acceptance.
DO $verify_offline$
DECLARE actor bigint; tenant bigint; site bigint; device uuid:=gen_random_uuid(); request_id uuid:=gen_random_uuid();
 op uuid:=gen_random_uuid(); grant_row record; repeated_grant record; created_row record; replay_row record;
 q record; before_count integer; number_value text;
BEGIN
 IF current_user<>'service_role' THEN RAISE EXCEPTION 'CB_A_SERVICE_ROLE_NOT_ACTIVE'; END IF;
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-writer@example.invalid';
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 WHERE t.slug='cba-quota-fixture-unlimited';
 SELECT current_count INTO STRICT before_count FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 SELECT * INTO STRICT grant_row FROM public.powerhub_reserve_offline_number_grant(tenant,site,actor,device,request_id,'subscriber','global',2,2880);
 SELECT * INTO STRICT repeated_grant FROM public.powerhub_reserve_offline_number_grant(tenant,site,actor,device,request_id,'subscriber','global',2,2880);
 IF grant_row.grant_id IS NULL OR cardinality(grant_row.reserved_values) IS DISTINCT FROM 2
 OR ROW(repeated_grant.grant_id,repeated_grant.reserved_values,repeated_grant.expires_at)
 IS DISTINCT FROM ROW(grant_row.grant_id,grant_row.reserved_values,grant_row.expires_at)
 THEN RAISE EXCEPTION 'CB_A_OFFLINE_GRANT_REPLAY_MISMATCH'; END IF;
 number_value:=grant_row.reserved_values[1];
 SELECT * INTO STRICT created_row FROM public.powerhub_create_subscriber_with_offline_number(
 tenant,site,actor,device,grant_row.grant_id,number_value,'CB-A offline subscriber','0000000109',NULL,NULL,'residential',op);
 IF created_row.replayed IS DISTINCT FROM false OR created_row.subscriber_id IS NULL
 OR created_row.subscriber_no IS DISTINCT FROM format('SUB-%s',lpad(number_value,6,'0'))
 THEN RAISE EXCEPTION 'CB_A_OFFLINE_CREATE_MISMATCH'; END IF;
 SELECT * INTO STRICT replay_row FROM public.powerhub_create_subscriber_with_offline_number(
 tenant,site,actor,device,grant_row.grant_id,number_value,'CB-A offline subscriber','0000000109',NULL,NULL,'residential',op);
 IF ROW(replay_row.subscriber_id,replay_row.subscriber_no,replay_row.replayed)
 IS DISTINCT FROM ROW(created_row.subscriber_id,created_row.subscriber_no,true)
 THEN RAISE EXCEPTION 'CB_A_OFFLINE_CREATE_REPLAY_MISMATCH'; END IF;
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF q.current_count IS DISTINCT FROM before_count+1
 OR (SELECT count(*) FROM public.powerhub_offline_number_claims c WHERE c.grant_id=grant_row.grant_id AND c.client_operation_id=op::text)<>1
 OR (SELECT count(*) FROM public.offline_sync_operations o WHERE o.tenant_id=tenant AND o.site_id=site AND o.user_id=actor AND o.client_operation_id=op::text)<>1
 THEN RAISE EXCEPTION 'CB_A_OFFLINE_CLAIM_OR_QUOTA_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A1_OFFLINE_NUMBER_GRANT_CREATE_REPLAY_PASS; sequential SQL only';
END $verify_offline$;

-- A1 sixth writer: actual subscriber creation and liability receipt in one
-- transaction. The account is a synthetic local fixture, not a historical seed.
RESET ROLE;
DO $deposit_fixture$
DECLARE tenant bigint; site bigint; account bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable deposit fixture only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 WHERE t.slug='cba-quota-fixture-unlimited';
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active)
 VALUES(tenant,'CB-A disposable deposit cash','cash',0,'#64748b',true) RETURNING id INTO account;
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(tenant,account,site);
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active)
 VALUES(tenant,'CB-A alternative deposit cash','cash',0,'#64748b',true) RETURNING id INTO account;
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(tenant,account,site);
END $deposit_fixture$;
SET LOCAL ROLE service_role;
DO $verify_deposit$
DECLARE actor bigint; tenant bigint; site bigint; account bigint; alternative_account bigint;
 receipt_amount constant numeric:=1.13;
 op uuid:=gen_random_uuid(); deposit_op uuid:=gen_random_uuid();
 payment_no text:='CBA-'||gen_random_uuid()::text;
 created_row record; repeated_row record; before_count integer; q record;
BEGIN
 IF current_user<>'service_role' THEN RAISE EXCEPTION 'CB_A_SERVICE_ROLE_NOT_ACTIVE'; END IF;
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-writer@example.invalid';
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 WHERE t.slug='cba-quota-fixture-unlimited';
 SELECT a.id INTO STRICT account FROM public.company_accounts a WHERE a.tenant_id=tenant AND a.name='CB-A disposable deposit cash';
 SELECT a.id INTO STRICT alternative_account FROM public.company_accounts a
 WHERE a.tenant_id=tenant AND a.name='CB-A alternative deposit cash';
 SELECT current_count INTO STRICT before_count FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 SELECT * INTO STRICT created_row FROM public.powerhub_create_subscriber_with_security_deposit(
 tenant,site,actor,'CB-A deposit subscriber','0000000110',NULL,NULL,'residential',op,9999,
 NULL,NULL,NULL,NULL,false,NULL,NULL,NULL,receipt_amount,account,'cash',payment_no,NULL,deposit_op);
 IF created_row.replayed IS DISTINCT FROM false OR created_row.subscriber_id IS NULL
 OR created_row.security_deposit_payment_id IS NULL OR created_row.opening_reading_id IS NOT NULL
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_CREATE_MISMATCH'; END IF;
 SELECT * INTO STRICT repeated_row FROM public.powerhub_create_subscriber_with_security_deposit(
 tenant,site,actor,'CB-A deposit subscriber','0000000110',NULL,NULL,'residential',op,9999,
 NULL,NULL,NULL,NULL,false,NULL,NULL,NULL,receipt_amount,account,'cash',payment_no,NULL,deposit_op);
 IF ROW(repeated_row.subscriber_id,repeated_row.security_deposit_payment_id,repeated_row.replayed)
 IS DISTINCT FROM ROW(created_row.subscriber_id,created_row.security_deposit_payment_id,true)
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_REPLAY_MISMATCH'; END IF;
 BEGIN
  PERFORM public.powerhub_create_subscriber_with_security_deposit(
   tenant,site,actor,'CB-A deposit subscriber','0000000110',NULL,NULL,'residential',op,9999,
   NULL,NULL,NULL,NULL,false,NULL,NULL,NULL,receipt_amount,alternative_account,'cash',payment_no,NULL,deposit_op);
  RAISE EXCEPTION 'CB_A_DEPOSIT_CHANGED_ACCOUNT_REPLAY_ACCEPTED';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF;
 END;
 IF (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant AND p.site_id=site
 AND p.subscriber_id=created_row.subscriber_id AND p.id=created_row.security_deposit_payment_id
 AND p.payment_purpose='security_deposit' AND p.invoice_id IS NULL AND p.amount=receipt_amount
 AND p.invoice_applied_amount=0 AND p.subscriber_credit_amount=0 AND p.payment_method='cash'
 AND p.status='completed')<>1
 OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant AND p.subscriber_id=created_row.subscriber_id)<>1
 OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.account_id=account
 AND t.related_payment_id=created_row.security_deposit_payment_id AND t.transaction_type='deposit' AND t.amount=receipt_amount)<>1
 OR (SELECT count(*) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant AND l.site_id=site
 AND l.subscriber_id=created_row.subscriber_id AND l.payment_id=created_row.security_deposit_payment_id
 AND l.balance_type='security_deposit' AND l.entry_type='receipt' AND l.direction='credit' AND l.amount=receipt_amount)<>1
 OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.related_payment_id=created_row.security_deposit_payment_id)<>1
 OR (SELECT count(*) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant AND l.payment_id=created_row.security_deposit_payment_id)<>1
 OR EXISTS(SELECT 1 FROM public.invoices i WHERE i.tenant_id=tenant AND i.subscriber_id=created_row.subscriber_id)
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_FINANCIAL_ROWS_MISMATCH'; END IF;
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF q.current_count IS DISTINCT FROM before_count+1
 OR (SELECT count(*) FROM public.offline_sync_operations o WHERE o.tenant_id=tenant AND o.site_id=site AND o.user_id=actor
 AND o.client_operation_id IN(op::text,deposit_op::text))<>2
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_QUOTA_OR_OPERATION_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A1_DEPOSIT_ATOMIC_RECEIPT_REPLAY_PASS; amount=1.13; selected account only; changed account denied; GL acceptance unresolved';
END $verify_deposit$;

-- Confirm the actual report does not silently accept the unsupported liability
-- domain, while retaining the existing receipt and five-account contracts.
DO $deposit_report$
DECLARE tenant bigint; site bigint; other_tenant bigint; other_site bigint;
 period_key text:=to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM');
 report jsonb; other_report jsonb; ledger_before jsonb; entries_before bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role'
 THEN RAISE EXCEPTION 'disposable deposit report only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 WHERE t.slug='cba-quota-fixture-unlimited';
 SELECT t.id,s.id INTO STRICT other_tenant,other_site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 WHERE t.slug='cba-quota-fixture-manual-zero';
 SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) INTO ledger_before FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant;
 SELECT count(*) INTO entries_before FROM public.financial_gl_entries e WHERE e.tenant_id=tenant;
 report:=public.powerhub_financial_gl_subledger_reconciliation(tenant,site,period_key);
 other_report:=public.powerhub_financial_gl_subledger_reconciliation(other_tenant,other_site,period_key);
 IF report->>'status' IS DISTINCT FROM 'BLOCKED_RECONCILIATION'
 OR (report->>'isMathematicallyMatched')::boolean IS DISTINCT FROM false
 OR (report->>'unresolvedCount')::bigint IS DISTINCT FROM
    (1+(SELECT count(*) FROM jsonb_array_elements(report->'checks') r WHERE r->>'status'<>'MATCHED'))
 OR report->'securityDepositAccounting'->>'status' IS DISTINCT FROM 'BLOCKED_UNMAPPED_LIABILITY'
 OR (report->'securityDepositAccounting'->>'eventCount')::bigint IS DISTINCT FROM 1
 OR (report->'securityDepositAccounting'->>'receiptAmount')::numeric IS DISTINCT FROM 1.13::numeric
 OR (report->'securityDepositAccounting'->>'ledgerNet')::numeric IS DISTINCT FROM 1.13::numeric
 OR (report->'securityDepositAccounting'->>'accountingMappingApproved')::boolean IS DISTINCT FROM false
 OR jsonb_array_length(report->'checks') IS DISTINCT FROM 5
 OR other_report->'securityDepositAccounting'->>'status' IS DISTINCT FROM 'NOT_APPLICABLE'
 OR (other_report->'securityDepositAccounting'->>'eventCount')::bigint IS DISTINCT FROM 0
 OR (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant) IS DISTINCT FROM ledger_before
 OR (SELECT count(*) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant)<>entries_before
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_REPORT_UNMAPPED_LIABILITY_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_DEPOSIT_REPORT_UNMAPPED_LIABILITY_PASS; receipt=1.13; no fictitious GL; local only';
END $deposit_report$;
RESET ROLE;

-- Exact replay at capacity after a different writer has consumed the
-- final slot. Each branch uses a separate tenant with a limit of two;
-- no artificial reduction of the limit or synthetic business-row insertion.
DO $capacity_account$
DECLARE tenant bigint; site bigint; account bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable capacity account only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 WHERE t.slug='cba-quota-fixture-deposit-replay';
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active)
 VALUES(tenant,'CB-A capacity deposit cash','cash',0,'#64748b',true) RETURNING id INTO account;
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(tenant,account,site);
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 WHERE t.slug='cba-quota-fixture-compound-replay';
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active)
 VALUES(tenant,'CB-A capacity deposit cash','cash',0,'#64748b',true) RETURNING id INTO account;
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(tenant,account,site);
END $capacity_account$;
SET LOCAL ROLE service_role;
DO $capacity_replay$
DECLARE actor bigint; tenant bigint; site bigint; account bigint; mode text; q record;
 created record; plain record; repeated record; grant_row record;
 op uuid; deposit_op uuid; device uuid; request_id uuid; number_value text;
 payment_no text; reading_time timestamptz; original_journal jsonb; original_fingerprint text; required_prefix text;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role'
 THEN RAISE EXCEPTION 'disposable capacity replay only'; END IF;
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-writer@example.invalid';
 FOREACH mode IN ARRAY ARRAY['opening','offline','deposit','compound'] LOOP
  SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
  WHERE t.slug='cba-quota-fixture-'||mode||'-replay';
  op:=gen_random_uuid();
  reading_time:=date_trunc('milliseconds',now()-interval '1 hour');
  IF mode='opening' THEN
   SELECT * INTO STRICT created FROM public.powerhub_create_subscriber_with_opening_reading(
    tenant,site,actor,'CB-A replay opening','0000000141',NULL,NULL,'residential',op,9999,
    125.5,reading_time,NULL,NULL,true);
   IF created.opening_reading_id IS NULL OR created.opening_reading_status IS DISTINCT FROM 'approved'
   THEN RAISE EXCEPTION 'CB_A_CAPACITY_OPENING_CREATE'; END IF;
  ELSIF mode='offline' THEN
   device:=gen_random_uuid(); request_id:=gen_random_uuid();
   SELECT * INTO STRICT grant_row FROM public.powerhub_reserve_offline_number_grant(
    tenant,site,actor,device,request_id,'subscriber','global',2,2880);
   number_value:=grant_row.reserved_values[1];
   SELECT * INTO STRICT created FROM public.powerhub_create_subscriber_with_offline_number(
    tenant,site,actor,device,grant_row.grant_id,number_value,'CB-A replay offline','0000000141',NULL,NULL,'residential',op);
   IF created.subscriber_no IS DISTINCT FROM format('SUB-%s',lpad(number_value,6,'0'))
   THEN RAISE EXCEPTION 'CB_A_CAPACITY_OFFLINE_NUMBER'; END IF;
  ELSE
   SELECT a.id INTO STRICT account FROM public.company_accounts a WHERE a.tenant_id=tenant AND a.name='CB-A capacity deposit cash';
   deposit_op:=gen_random_uuid(); payment_no:='CBA-'||gen_random_uuid()::text;
   SELECT * INTO STRICT created FROM public.powerhub_create_subscriber_with_security_deposit(
    tenant,site,actor,'CB-A replay deposit','0000000141',NULL,NULL,'residential',op,9999,
    CASE WHEN mode='compound' THEN 125.5::numeric ELSE NULL END,
    CASE WHEN mode='compound' THEN reading_time ELSE NULL END,NULL,NULL,mode='compound',NULL,NULL,NULL,75,account,'cash',payment_no,NULL,deposit_op);
   IF created.security_deposit_payment_id IS NULL THEN RAISE EXCEPTION 'CB_A_CAPACITY_DEPOSIT_CREATE'; END IF;
   IF mode='compound' AND (created.opening_reading_id IS NULL OR created.opening_reading_status IS DISTINCT FROM 'approved')
   THEN RAISE EXCEPTION 'CB_A_CAPACITY_COMPOUND_CREATE'; END IF;
  END IF;
  IF created.replayed IS DISTINCT FROM false OR created.subscriber_id IS NULL
  THEN RAISE EXCEPTION 'CB_A_CAPACITY_FIRST_CREATE: %',mode; END IF;
  SELECT o.response,o.request_fingerprint INTO STRICT original_journal,original_fingerprint
  FROM public.offline_sync_operations o WHERE o.tenant_id=tenant AND o.site_id=site AND o.user_id=actor
   AND o.client_operation_id=op::text AND o.entity_id=created.subscriber_id AND o.entity_type='subscriber' AND o.operation_type='subscriber_create';
  required_prefix:=CASE WHEN mode='opening' THEN 'subscriber-opening-v1:' WHEN mode IN('deposit','compound') THEN 'subscriber-deposit-v1:' ELSE NULL END;
  IF original_journal->>'id' IS DISTINCT FROM created.subscriber_id::text
   OR (required_prefix IS NOT NULL AND (original_fingerprint IS NULL OR original_fingerprint !~ ('^'||required_prefix||'[0-9a-f]{64}$')))
  THEN RAISE EXCEPTION 'CB_A_CAPACITY_ORIGINAL_JOURNAL_UNVERIFIED: %',mode; END IF;
  SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
  IF ROW(q.current_count,q.quota_limit,q.remaining,q.can_create) IS DISTINCT FROM ROW(1,2,1,true)
  THEN RAISE EXCEPTION 'CB_A_CAPACITY_FIRST_QUOTA: %',mode; END IF;
  SELECT * INTO STRICT plain FROM public.powerhub_create_subscriber(
   tenant,site,actor,'CB-A capacity second writer','0000000142',NULL,NULL,'residential',gen_random_uuid(),9999);
  IF plain.replayed IS DISTINCT FROM false OR plain.subscriber_id=created.subscriber_id
  THEN RAISE EXCEPTION 'CB_A_CAPACITY_SECOND_CREATE: %',mode; END IF;
  SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
  IF ROW(q.current_count,q.quota_limit,q.remaining,q.can_create) IS DISTINCT FROM ROW(2,2,0,false)
  THEN RAISE EXCEPTION 'CB_A_CAPACITY_LIMIT_NOT_REACHED: %',mode; END IF;
  IF mode='opening' THEN
   SELECT * INTO STRICT repeated FROM public.powerhub_create_subscriber_with_opening_reading(
    tenant,site,actor,'CB-A replay opening','0000000141',NULL,NULL,'residential',op,9999,
    125.5,reading_time,NULL,NULL,true);
   IF ROW(repeated.opening_reading_id,repeated.opening_reading_status) IS DISTINCT FROM ROW(created.opening_reading_id,created.opening_reading_status)
   OR (SELECT count(*) FROM public.meter_readings m WHERE m.tenant_id=tenant AND m.subscriber_id=created.subscriber_id)<>1
   OR NOT EXISTS(SELECT 1 FROM public.meter_readings m WHERE m.id=created.opening_reading_id
    AND m.tenant_id=tenant AND m.subscriber_id=created.subscriber_id AND m.reading_at=reading_time
    AND m.reading_value=125.5 AND m.consumption_kwh=0 AND m.is_opening_baseline AND m.status='approved')
   THEN RAISE EXCEPTION 'CB_A_CAPACITY_OPENING_REPLAY'; END IF;
  ELSIF mode='offline' THEN
   SELECT * INTO STRICT repeated FROM public.powerhub_create_subscriber_with_offline_number(
    tenant,site,actor,device,grant_row.grant_id,number_value,'CB-A replay offline','0000000141',NULL,NULL,'residential',op);
   IF (SELECT count(*) FROM public.powerhub_offline_number_claims c WHERE c.tenant_id=tenant AND c.grant_id=grant_row.grant_id AND c.client_operation_id=op::text)<>1
   THEN RAISE EXCEPTION 'CB_A_CAPACITY_OFFLINE_REPLAY'; END IF;
  ELSE
   SELECT * INTO STRICT repeated FROM public.powerhub_create_subscriber_with_security_deposit(
    tenant,site,actor,'CB-A replay deposit','0000000141',NULL,NULL,'residential',op,9999,
    CASE WHEN mode='compound' THEN 125.5::numeric ELSE NULL END,
    CASE WHEN mode='compound' THEN reading_time ELSE NULL END,NULL,NULL,mode='compound',NULL,NULL,NULL,75,account,'cash',payment_no,NULL,deposit_op);
   IF repeated.security_deposit_payment_id IS DISTINCT FROM created.security_deposit_payment_id
   OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant AND p.subscriber_id=created.subscriber_id)<>1
   OR NOT EXISTS(SELECT 1 FROM public.payments p WHERE p.id=created.security_deposit_payment_id
    AND p.tenant_id=tenant AND p.payment_purpose='security_deposit' AND p.amount=75 AND p.status='completed')
   OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.related_payment_id=created.security_deposit_payment_id)<>1
   OR (SELECT count(*) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant AND l.payment_id=created.security_deposit_payment_id)<>1
   OR NOT EXISTS(SELECT 1 FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant
    AND l.payment_id=created.security_deposit_payment_id AND l.balance_type='security_deposit' AND l.entry_type='receipt' AND l.direction='credit' AND l.amount=75)
   THEN RAISE EXCEPTION 'CB_A_CAPACITY_DEPOSIT_REPLAY'; END IF;
   IF mode='compound' THEN
    IF ROW(repeated.opening_reading_id,repeated.opening_reading_status) IS DISTINCT FROM ROW(created.opening_reading_id,created.opening_reading_status)
    OR (SELECT count(*) FROM public.meter_readings m WHERE m.tenant_id=tenant AND m.subscriber_id=created.subscriber_id)<>1
    OR NOT EXISTS(SELECT 1 FROM public.meter_readings m JOIN public.subscribers sub
     ON sub.id=m.subscriber_id AND sub.tenant_id=m.tenant_id
     WHERE m.id=created.opening_reading_id AND m.tenant_id=tenant AND sub.site_id=site
     AND m.subscriber_id=created.subscriber_id AND m.reading_at=reading_time AND m.reading_value=125.5
     AND m.consumption_kwh=0 AND m.is_opening_baseline AND m.status='approved')
    OR (SELECT count(*) FROM public.offline_sync_operations o WHERE o.tenant_id=tenant AND o.site_id=site AND o.user_id=actor
     AND o.client_operation_id IN(op::text,deposit_op::text))<>2
    THEN RAISE EXCEPTION 'CB_A_CAPACITY_COMPOUND_REPLAY'; END IF;
    RAISE NOTICE 'PR359_CBA_COMPOSED_A1_OPENING_DEPOSIT_CAPACITY_REPLAY_PASS; exact retry only; GL acceptance unresolved';
   END IF;
  END IF;
  SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
  IF ROW(repeated.subscriber_id,repeated.subscriber_no,repeated.replayed) IS DISTINCT FROM ROW(created.subscriber_id,created.subscriber_no,true)
   OR ROW(q.current_count,q.quota_limit,q.remaining,q.can_create) IS DISTINCT FROM ROW(2,2,0,false)
   OR (SELECT count(*) FROM public.offline_sync_operations o WHERE o.tenant_id=tenant AND o.site_id=site AND o.user_id=actor AND o.client_operation_id=op::text)<>1
   OR NOT EXISTS(SELECT 1 FROM public.offline_sync_operations o WHERE o.tenant_id=tenant AND o.site_id=site AND o.user_id=actor
      AND o.client_operation_id=op::text AND o.entity_id=created.subscriber_id AND o.entity_type='subscriber'
      AND o.operation_type='subscriber_create' AND o.response=original_journal AND o.request_fingerprint IS NOT DISTINCT FROM original_fingerprint)
   OR EXISTS(SELECT 1 FROM public.invoices i WHERE i.tenant_id=tenant)
  THEN RAISE EXCEPTION 'CB_A_CAPACITY_REPLAY_FINAL_STATE: %',mode; END IF;
  RAISE NOTICE 'PR359_CBA_COMPOSED_A1_MIXED_WRITER_CAPACITY_REPLAY_PASS mode=%; exact retry, no duplicate',mode;
 END LOOP;
END $capacity_replay$;
RESET ROLE;
-- Independent tenant for the combined operation's transaction rollback.
DO $rollback_account$
DECLARE tenant bigint; site bigint; account bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable rollback account only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 WHERE t.slug='cba-quota-fixture-compound-rollback';
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active)
 VALUES(tenant,'CB-A compound rollback cash','cash',0,'#64748b',true) RETURNING id INTO account;
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(tenant,account,site);
END $rollback_account$;
SET LOCAL ROLE service_role;
DO $compound_rollback$
DECLARE tenant bigint; site bigint; actor bigint; account bigint; q record; created record; replay record;
 original_fingerprint text; original_deposit_fingerprint text; old_timezone text;
 op uuid:=gen_random_uuid(); deposit_op uuid:=gen_random_uuid();
 reading_time timestamptz:=date_trunc('milliseconds',now()-interval '1 hour');
 payment_no text:='CBA-'||gen_random_uuid()::text;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role'
 THEN RAISE EXCEPTION 'disposable rollback only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 WHERE t.slug='cba-quota-fixture-compound-rollback';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-writer@example.invalid';
 SELECT a.id INTO STRICT account FROM public.company_accounts a WHERE a.tenant_id=tenant AND a.name='CB-A compound rollback cash';
 -- PL/pgSQL exception block is a subtransaction. Force its rollback only
 -- after the real compound writer has returned and its effects are visible.
 BEGIN
  SELECT * INTO STRICT created FROM public.powerhub_create_subscriber_with_security_deposit(
   tenant,site,actor,'CB-A rollback compound','0000000143',NULL,NULL,'residential',op,9999,
   125.5,reading_time,NULL,NULL,true,NULL,NULL,NULL,75,account,'cash',payment_no,NULL,deposit_op);
  IF created.replayed IS DISTINCT FROM false OR created.opening_reading_id IS NULL OR created.security_deposit_payment_id IS NULL
   OR NOT EXISTS(SELECT 1 FROM public.meter_readings m WHERE m.id=created.opening_reading_id AND m.tenant_id=tenant)
   OR NOT EXISTS(SELECT 1 FROM public.payments p WHERE p.id=created.security_deposit_payment_id AND p.tenant_id=tenant)
   OR (SELECT count(*) FROM public.offline_sync_operations o WHERE o.tenant_id=tenant AND o.site_id=site AND o.user_id=actor
        AND o.client_operation_id IN(op::text,deposit_op::text))<>2
  THEN RAISE EXCEPTION 'CB_A_COMPOUND_ROLLBACK_PRECONDITION'; END IF;
  RAISE EXCEPTION 'CB_A_DISPOSABLE_ROLLBACK_SENTINEL' USING ERRCODE='P0001';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM<>'CB_A_DISPOSABLE_ROLLBACK_SENTINEL' THEN RAISE; END IF;
 END;
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF ROW(q.current_count,q.quota_limit,q.remaining,q.can_create) IS DISTINCT FROM ROW(0,2,2,true)
 OR EXISTS(SELECT 1 FROM public.subscribers s WHERE s.tenant_id=tenant)
 OR EXISTS(SELECT 1 FROM public.meter_readings m WHERE m.tenant_id=tenant)
 OR EXISTS(SELECT 1 FROM public.payments p WHERE p.tenant_id=tenant)
 OR EXISTS(SELECT 1 FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.account_id=account)
 OR EXISTS(SELECT 1 FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant)
 OR EXISTS(SELECT 1 FROM public.invoices i WHERE i.tenant_id=tenant)
 OR EXISTS(SELECT 1 FROM public.offline_sync_operations o WHERE o.tenant_id=tenant AND o.client_operation_id IN(op::text,deposit_op::text))
 OR EXISTS(SELECT 1 FROM public.mobile_subscriber_change_log m WHERE m.tenant_id=tenant)
 THEN RAISE EXCEPTION 'CB_A_COMPOUND_ROLLBACK_RESIDUE'; END IF;
 SELECT * INTO STRICT created FROM public.powerhub_create_subscriber_with_security_deposit(
  tenant,site,actor,'CB-A rollback compound','0000000143',NULL,NULL,'residential',op,9999,
  125.5,reading_time,NULL,NULL,true,NULL,NULL,NULL,75,account,'cash',payment_no,NULL,deposit_op);
 SELECT o.request_fingerprint INTO STRICT original_fingerprint FROM public.offline_sync_operations o
 WHERE o.tenant_id=tenant AND o.site_id=site AND o.user_id=actor AND o.client_operation_id=op::text;
 SELECT o.request_fingerprint INTO STRICT original_deposit_fingerprint FROM public.offline_sync_operations o
 WHERE o.tenant_id=tenant AND o.site_id=site AND o.user_id=actor AND o.client_operation_id=deposit_op::text;
 IF original_fingerprint IS NULL OR btrim(original_fingerprint)='' THEN
  RAISE EXCEPTION 'CB_A_COMPOUND_ORIGINAL_INTENT_MISSING';
 END IF;
 -- Equivalent numeric scale and session timezone must not change intent.
 old_timezone:=current_setting('TimeZone');
 PERFORM set_config('TimeZone','Pacific/Auckland',true);
 SELECT * INTO STRICT replay FROM public.powerhub_create_subscriber_with_security_deposit(
  tenant,site,actor,'CB-A rollback compound','0000000143',NULL,NULL,'residential',op,9999,
  125.500,reading_time::text::timestamptz,NULL,NULL,true,NULL,NULL,NULL,75.00,account,'cash',payment_no,NULL,deposit_op);
 PERFORM set_config('TimeZone',old_timezone,true);
 IF NOT EXISTS(SELECT 1 FROM public.offline_sync_operations o WHERE o.tenant_id=tenant AND o.site_id=site
  AND o.user_id=actor AND o.client_operation_id=op::text AND o.request_fingerprint IS NOT DISTINCT FROM original_fingerprint)
 OR NOT EXISTS(SELECT 1 FROM public.offline_sync_operations o WHERE o.tenant_id=tenant AND o.site_id=site
  AND o.user_id=actor AND o.client_operation_id=deposit_op::text AND o.request_fingerprint IS NOT DISTINCT FROM original_deposit_fingerprint)
 THEN RAISE EXCEPTION 'CB_A_COMPOUND_INTENT_JOURNAL_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A1_EQUIVALENT_INTENT_REPLAY_PASS; canonical scale and instant';
 -- A retry is not an edit. Reject materially different business intent while
 -- retaining the original two journal records and financial/reading identities.
 DECLARE
  changed record; saved_journals jsonb; after_journals jsonb; tested integer:=0;
 BEGIN
  SELECT jsonb_agg(to_jsonb(o) ORDER BY o.client_operation_id) INTO saved_journals
  FROM public.offline_sync_operations o WHERE o.tenant_id=tenant AND o.site_id=site AND o.user_id=actor
   AND o.client_operation_id IN(op::text,deposit_op::text);
  IF jsonb_array_length(saved_journals) IS DISTINCT FROM 2 THEN
   RAISE EXCEPTION 'CB_A_COMPOUND_CHANGED_INTENT_BASELINE';
  END IF;
  FOR changed IN SELECT * FROM (VALUES
   ('name','CB-A changed compound',125.5::numeric,reading_time,75::numeric,payment_no,deposit_op),
   ('reading','CB-A rollback compound',126.5::numeric,reading_time,75::numeric,payment_no,deposit_op),
   ('instant','CB-A rollback compound',125.5::numeric,reading_time-interval '1 second',75::numeric,payment_no,deposit_op),
   ('amount','CB-A rollback compound',125.5::numeric,reading_time,76::numeric,payment_no,deposit_op),
   ('payment-number','CB-A rollback compound',125.5::numeric,reading_time,75::numeric,'CBA-'||gen_random_uuid()::text,deposit_op),
   ('deposit-operation','CB-A rollback compound',125.5::numeric,reading_time,75::numeric,payment_no,gen_random_uuid())
  ) AS v(label,full_name,reading_value,reading_at,deposit_amount,receipt_no,receipt_operation)
  LOOP
   BEGIN
    PERFORM public.powerhub_create_subscriber_with_security_deposit(
     tenant,site,actor,changed.full_name,'0000000143',NULL,NULL,'residential',op,9999,
     changed.reading_value,changed.reading_at,NULL,NULL,true,NULL,NULL,NULL,
     changed.deposit_amount,account,'cash',changed.receipt_no,NULL,changed.receipt_operation);
    RAISE EXCEPTION 'CB_A_COMPOUND_CHANGED_INTENT_UNEXPECTED_SUCCESS: %',changed.label;
   EXCEPTION WHEN raise_exception THEN
    IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF;
   END;
   SELECT jsonb_agg(to_jsonb(o) ORDER BY o.client_operation_id) INTO after_journals
   FROM public.offline_sync_operations o WHERE o.tenant_id=tenant AND o.site_id=site AND o.user_id=actor
    AND o.client_operation_id IN(op::text,deposit_op::text);
   IF after_journals IS DISTINCT FROM saved_journals THEN
    RAISE EXCEPTION 'CB_A_COMPOUND_CHANGED_INTENT_JOURNAL_DRIFT: %',changed.label;
   END IF;
   tested:=tested+1;
  END LOOP;
  IF tested<>6 THEN RAISE EXCEPTION 'CB_A_COMPOUND_CHANGED_INTENT_COUNT'; END IF;
  RAISE NOTICE 'PR359_CBA_COMPOSED_A1_CHANGED_COMPOUND_INTENT_REJECTED_PASS count=%; original journals unchanged',tested;
 END;

 -- Local-only characterization of missing historic intent evidence. Never
 -- infer an original fingerprint from present-day request values. Simulate
 -- missing evidence inside a subtransaction and undo the fixture afterward.
 DECLARE
  affected integer; before_journal jsonb; after_journal jsonb;
 BEGIN
  UPDATE public.offline_sync_operations o SET request_fingerprint=NULL
  WHERE o.tenant_id=tenant AND o.site_id=site AND o.user_id=actor AND o.client_operation_id=op::text;
  GET DIAGNOSTICS affected=ROW_COUNT;
  IF affected<>1 THEN RAISE EXCEPTION 'CB_A_LEGACY_INTENT_FIXTURE'; END IF;
  SELECT to_jsonb(o) INTO STRICT before_journal FROM public.offline_sync_operations o
  WHERE o.tenant_id=tenant AND o.site_id=site AND o.user_id=actor AND o.client_operation_id=op::text;
  BEGIN
   PERFORM public.powerhub_create_subscriber_with_security_deposit(
    tenant,site,actor,'CB-A rollback compound','0000000143',NULL,NULL,'residential',op,9999,
    125.5,reading_time,NULL,NULL,true,NULL,NULL,NULL,75,account,'cash',payment_no,NULL,deposit_op);
   RAISE EXCEPTION 'CB_A_LEGACY_UNVERIFIED_REPLAY_ACCEPTED';
  EXCEPTION WHEN raise_exception THEN
   IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF;
  END;
  SELECT to_jsonb(o) INTO STRICT after_journal FROM public.offline_sync_operations o
  WHERE o.tenant_id=tenant AND o.site_id=site AND o.user_id=actor AND o.client_operation_id=op::text;
  IF after_journal IS DISTINCT FROM before_journal
  OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant)<>1
  OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.account_id=account)<>1
  OR (SELECT count(*) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant)<>1
  OR (SELECT count(*) FROM public.meter_readings m WHERE m.tenant_id=tenant)<>1
  THEN RAISE EXCEPTION 'CB_A_LEGACY_UNVERIFIED_REPLAY_RESIDUE'; END IF;
  RAISE EXCEPTION 'CB_A_LEGACY_FIXTURE_ROLLBACK' USING ERRCODE='P0001';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM<>'CB_A_LEGACY_FIXTURE_ROLLBACK' THEN RAISE; END IF;
 END;
 IF NOT EXISTS(SELECT 1 FROM public.offline_sync_operations o WHERE o.tenant_id=tenant AND o.site_id=site AND o.user_id=actor AND o.client_operation_id=op::text AND o.request_fingerprint=original_fingerprint)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_FIXTURE_RESTORE'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A1_UNVERIFIED_LEGACY_INTENT_REJECTED_PASS; no fingerprint fabricated; no financial replay';
 -- Original operation must still be replayable after all rejected edits.
 SELECT * INTO STRICT replay FROM public.powerhub_create_subscriber_with_security_deposit(
  tenant,site,actor,'CB-A rollback compound','0000000143',NULL,NULL,'residential',op,9999,
  125.5,reading_time,NULL,NULL,true,NULL,NULL,NULL,75,account,'cash',payment_no,NULL,deposit_op);
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF created.replayed IS DISTINCT FROM false OR replay.replayed IS DISTINCT FROM true
 OR ROW(created.subscriber_id,created.opening_reading_id,created.security_deposit_payment_id)
 IS DISTINCT FROM ROW(replay.subscriber_id,replay.opening_reading_id,replay.security_deposit_payment_id)
 OR ROW(q.current_count,q.quota_limit,q.remaining,q.can_create) IS DISTINCT FROM ROW(1,2,1,true)
 OR (SELECT count(*) FROM public.subscribers s WHERE s.tenant_id=tenant)<>1
 OR (SELECT count(*) FROM public.meter_readings m WHERE m.tenant_id=tenant AND m.subscriber_id=created.subscriber_id
 AND m.id=created.opening_reading_id AND m.reading_at=reading_time AND m.reading_value=125.5 AND m.status='approved' AND m.is_opening_baseline AND m.consumption_kwh=0)<>1
 OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant AND p.id=created.security_deposit_payment_id AND p.amount=75 AND p.status='completed' AND p.payment_purpose='security_deposit')<>1
 OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.account_id=account AND t.related_payment_id=created.security_deposit_payment_id AND t.amount=75)<>1
 OR (SELECT count(*) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant AND l.payment_id=created.security_deposit_payment_id AND l.balance_type='security_deposit' AND l.amount=75)<>1
 OR (SELECT count(*) FROM public.meter_readings m WHERE m.tenant_id=tenant)<>1
 OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant)<>1
 OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.account_id=account)<>1
 OR (SELECT count(*) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant)<>1
 OR (SELECT count(*) FROM public.offline_sync_operations o WHERE o.tenant_id=tenant AND o.site_id=site AND o.user_id=actor AND o.client_operation_id IN(op::text,deposit_op::text))<>2
 OR EXISTS(SELECT 1 FROM public.invoices i WHERE i.tenant_id=tenant)
 THEN RAISE EXCEPTION 'CB_A_COMPOUND_ROLLBACK_RETRY_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A1_COMPOUND_ROLLBACK_RETRY_PASS; subtransaction rollback and exact retry; GL acceptance unresolved';
END $compound_rollback$;
RESET ROLE;
ROLLBACK;

-- The restored reference rows must agree with entitlement resolution for
-- every published package, not merely with package catalog lookup.
BEGIN;
DO $reference_entitlement_fixture$
DECLARE package jsonb; code text; synthetic_tenant bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_REFERENCE_ENTITLEMENT_DISPOSABLE_ONLY'; END IF;
 FOR package IN SELECT item FROM public.platform_settings s
   CROSS JOIN LATERAL jsonb_array_elements(s.value->'packages') items(item)
   WHERE s.setting_key='subscription_package_catalog' AND s.is_enabled AND item->>'active'='true'
 LOOP
  code:=package->>'code';
  INSERT INTO public.tenants(name,slug,status,package_code)
  VALUES('CB-A reference entitlement fixture','cba-reference-entitlement-'||code,'active',code)
  RETURNING id INTO synthetic_tenant;
  INSERT INTO public.sites(tenant_id,name,code,status)
  VALUES(synthetic_tenant,'CB-A entitlement site','CBA-ENT-'||synthetic_tenant::text,'active');
  INSERT INTO public.tenant_subscriptions(
   tenant_id,package_code,status,billing_cycle,started_at,ends_at,
   auto_renew,renewal_count,trial_duration_days,trial_enabled,trial_ends_at)
  VALUES(synthetic_tenant,code,'active','monthly',now()-interval '1 day',
   now()+interval '20 days',false,0,NULL,false,NULL);
 END LOOP;
END $reference_entitlement_fixture$;
SET LOCAL ROLE service_role;
DO $reference_entitlement_verify$
DECLARE t record; package jsonb; sms record; q record; policy record; checked integer:=0;
BEGIN
 FOR t IN SELECT id,package_code FROM public.tenants WHERE slug LIKE 'cba-reference-entitlement-%' ORDER BY slug
 LOOP
  package:=public.powerhub_catalog_package(t.package_code);
  SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(t.id);
  IF package IS NULL OR ROW(q.current_count::bigint,q.quota_limit::bigint,q.remaining::bigint,q.can_create)
    IS DISTINCT FROM ROW(0::bigint,(package->>'includedSubscribers')::bigint,(package->>'includedSubscribers')::bigint,true)
   OR public.powerhub_effective_tenant_quota(t.id,'branch',now()) IS DISTINCT FROM (package->>'branches')::int
   OR public.powerhub_effective_tenant_quota(t.id,'platformUser',now()) IS DISTINCT FROM (package->>'platformUsers')::int
   OR public.powerhub_effective_tenant_quota(t.id,'fieldUser',now()) IS DISTINCT FROM (package->>'fieldUsers')::int
  THEN RAISE EXCEPTION 'CB_A_REFERENCE_ENTITLEMENT_LIMIT_MISMATCH package=%',t.package_code; END IF;
  SELECT * INTO STRICT sms FROM public.powerhub_get_sms_quota(t.id,date_trunc('month',now()));
  IF ROW(sms.base_messages,sms.total_messages,sms.used_segments,sms.remaining_messages)
    IS DISTINCT FROM ROW(0::bigint,0::bigint,0::bigint,0::bigint)
   OR public.powerhub_effective_tenant_quota(t.id,'sms',now()) IS DISTINCT FROM 0
  THEN RAISE EXCEPTION 'CB_A_REFERENCE_ENTITLEMENT_SMS_NOT_EMPTY package=%',t.package_code; END IF;
  FOR policy IN SELECT f.feature_key,f.enabled,f.control_status FROM
    (VALUES('support_chat'),('powerhub_ai_assistant'),('payment_documentation')) features(key)
    CROSS JOIN LATERAL public.powerhub_resolve_tenant_feature_policy(t.id,features.key) f
  LOOP
   IF policy.enabled IS DISTINCT FROM false OR policy.control_status IS DISTINCT FROM 'inherit'
   THEN RAISE EXCEPTION 'CB_A_REFERENCE_ENTITLEMENT_OPT_IN_MISMATCH package=% feature=%',t.package_code,policy.feature_key; END IF;
  END LOOP;
  checked:=checked+1;
 END LOOP;
 IF checked<>5 THEN RAISE EXCEPTION 'CB_A_REFERENCE_ENTITLEMENT_COUNT %',checked; END IF;
 RAISE NOTICE 'PR359_CBA_REFERENCE_ENTITLEMENT_RUNTIME_PASS packages=%; four quotas matched; zero prepaid SMS; support/AI/payment documentation opt-in',checked;
END $reference_entitlement_verify$;
RESET ROLE;
ROLLBACK;
DO $reference_entitlement_rollback$
BEGIN
 IF EXISTS(SELECT 1 FROM public.tenants WHERE slug LIKE 'cba-reference-entitlement-%')
 THEN RAISE EXCEPTION 'CB_A_REFERENCE_ENTITLEMENT_ROLLBACK_MISMATCH'; END IF;
END $reference_entitlement_rollback$;
