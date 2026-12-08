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
ROLLBACK;
