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
  INSERT INTO public.tenant_subscriptions(
   tenant_id,package_code,status,billing_cycle,started_at,ends_at,
   auto_renew,renewal_count,trial_duration_days,trial_enabled,trial_ends_at)
  VALUES(tenant,package,'active','monthly',now()-interval '1 day',
   now()+interval '20 days',false,0,NULL,false,NULL);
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
 IF checked<>4 THEN RAISE EXCEPTION 'CB_A_QUOTA_FIXTURE_COUNT_MISMATCH'; END IF;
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
  INSERT INTO public.sites(tenant_id,name,code,status)
  VALUES(t.id,'CB-A disposable site','CBA-Q-'||t.id::text,'active') RETURNING id INTO site;
  INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status)
  VALUES(t.id,actor,'owner',true,'active');
  INSERT INTO public.staff_profiles(tenant_id,site_id,user_id,role,is_active)
  VALUES(t.id,site,actor,'owner',true);
 END LOOP;
END $writer_fixture$;
SET LOCAL ROLE service_role;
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
RESET ROLE;
ROLLBACK;
