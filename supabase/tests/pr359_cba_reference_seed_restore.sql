-- Appended after BEGIN and CREATE TEMP VIEW ... AS <payload query>.
-- The shell admits only the fresh, unlinked independent restore stack.
-- This is a rollback-only reference bootstrap proof, not a hosted installer.
CREATE TEMP TABLE cba_reference_seed_expected(payload jsonb NOT NULL) ON COMMIT DROP;
INSERT INTO pg_temp.cba_reference_seed_expected VALUES (:'cba_reference_seed_json'::jsonb);
DO $reference_seed$
DECLARE expected jsonb; observed jsonb; attempt integer; n_catalog integer; n_features integer; n_policies integer;
 feature_count integer; policy_count integer; package_count integer; catalog jsonb;
 generated_count integer; policy_before_replay jsonb; policy_after_replay jsonb;
BEGIN
 IF current_database()<>'postgres' OR current_user<>'postgres' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_REFERENCE_SEED_DISPOSABLE_ONLY'; END IF;
 SELECT payload INTO STRICT expected FROM pg_temp.cba_reference_seed_expected;
 catalog:=expected->'catalog';
 IF expected->>'format' IS DISTINCT FROM 'powerhub-cba-reference-seed-v1'
 OR catalog->>'setting_key' IS DISTINCT FROM 'subscription_package_catalog'
 OR (catalog->>'is_enabled')::boolean IS DISTINCT FROM true
 OR jsonb_typeof(catalog->'value'->'packages') IS DISTINCT FROM 'array'
 OR jsonb_typeof(expected->'features') IS DISTINCT FROM 'array'
 OR jsonb_typeof(expected->'policies') IS DISTINCT FROM 'array'
 THEN RAISE EXCEPTION 'CB_A_REFERENCE_SEED_INVALID_PAYLOAD'; END IF;
 feature_count:=jsonb_array_length(expected->'features');
 policy_count:=jsonb_array_length(expected->'policies');
 package_count:=jsonb_array_length(catalog->'value'->'packages');
 IF feature_count=0 OR policy_count=0 OR package_count=0
 OR EXISTS(SELECT 1 FROM public.feature_catalog)
 OR EXISTS(SELECT 1 FROM public.package_feature_policies)
 OR EXISTS(SELECT 1 FROM public.platform_settings)
 OR EXISTS(SELECT 1 FROM public.tenants) OR EXISTS(SELECT 1 FROM public.users)
 THEN RAISE EXCEPTION 'CB_A_REFERENCE_SEED_EMPTY_BOUNDARY'; END IF;
 FOR attempt IN 1..2 LOOP
  -- The installed platform-settings trigger derives policy rows immediately.
  -- Install its feature foreign-key parents first; never disable the trigger.
  INSERT INTO public.feature_catalog(feature_key,name,description,category,feature_type,limit_type,enforcement_mode,is_active,sort_order)
  SELECT f.feature_key,f.name,f.description,f.category,f.feature_type,f.limit_type,f.enforcement_mode,f.is_active,f.sort_order
  FROM jsonb_to_recordset(expected->'features') AS f(feature_key text,name text,description text,category text,
    feature_type text,limit_type text,enforcement_mode text,is_active boolean,sort_order integer)
  ON CONFLICT(feature_key) DO NOTHING;
  GET DIAGNOSTICS n_features=ROW_COUNT;
  INSERT INTO public.platform_settings(setting_key,is_enabled,value,message)
  SELECT p.setting_key,p.is_enabled,p.value,p.message
  FROM jsonb_to_record(catalog) AS p(setting_key text,is_enabled boolean,value jsonb,message text)
  ON CONFLICT(setting_key) DO NOTHING;
  GET DIAGNOSTICS n_catalog=ROW_COUNT;
  SELECT count(*) INTO generated_count FROM public.package_feature_policies;
  IF generated_count>policy_count OR EXISTS(
    SELECT 1 FROM public.package_feature_policies p WHERE NOT EXISTS(
      SELECT 1 FROM jsonb_to_recordset(expected->'policies') AS x(package_code text,feature_key text)
      WHERE x.package_code=p.package_code AND x.feature_key=p.feature_key))
  THEN RAISE EXCEPTION 'CB_A_REFERENCE_SEED_UNEXPECTED_TRIGGER_POLICY'; END IF;
  -- The replayed migration snapshot may include later policy refinements.
  -- Reconcile only the explicit source keys, not any arbitrary settings.
  INSERT INTO public.package_feature_policies(package_code,feature_key,policy,default_limit,limit_mode,source)
  SELECT p.package_code,p.feature_key,p.policy,p.default_limit,p.limit_mode,p.source
  FROM jsonb_to_recordset(expected->'policies') AS p(package_code text,feature_key text,policy text,default_limit integer,limit_mode text,source text)
  ON CONFLICT(package_code,feature_key) DO UPDATE SET
   policy=excluded.policy,default_limit=excluded.default_limit,limit_mode=excluded.limit_mode,source=excluded.source
  WHERE ROW(package_feature_policies.policy,package_feature_policies.default_limit,
    package_feature_policies.limit_mode,package_feature_policies.source)
   IS DISTINCT FROM ROW(excluded.policy,excluded.default_limit,excluded.limit_mode,excluded.source);
  GET DIAGNOSTICS n_policies=ROW_COUNT;
  SELECT payload INTO STRICT observed FROM pg_temp.cba_reference_seed_observed;
  IF observed IS DISTINCT FROM expected
    OR (attempt=1 AND (n_catalog<>1 OR n_features<>feature_count OR n_policies<policy_count-generated_count
      OR n_policies>policy_count))
    OR (attempt=2 AND ROW(n_catalog,n_features,n_policies) IS DISTINCT FROM ROW(0,0,0))
  THEN RAISE EXCEPTION 'CB_A_REFERENCE_SEED_EXACT_REPLAY_MISMATCH'; END IF;
  SELECT jsonb_build_array(
    (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.setting_key) FROM public.platform_settings p),
    (SELECT jsonb_agg(to_jsonb(f) ORDER BY f.feature_key) FROM public.feature_catalog f),
    (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.package_code,p.feature_key) FROM public.package_feature_policies p))
  INTO policy_after_replay;
  IF attempt=1 THEN
   policy_before_replay:=policy_after_replay;
   RAISE NOTICE 'PR359_CBA_REFERENCE_SEED_TRIGGER_ORDER_PASS; generated=% explicit_insert_or_reconcile=%',generated_count,n_policies;
  ELSIF policy_before_replay IS DISTINCT FROM policy_after_replay THEN
   RAISE EXCEPTION 'CB_A_REFERENCE_SEED_REPLAY_MUTATED_ROWS';
  END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_REFERENCE_SEED_EXACT_REPLAY_PASS; packages=% features=% policies=% replay=0',package_count,feature_count,policy_count;
END $reference_seed$;
SET LOCAL ROLE service_role;
DO $runtime$
DECLARE pkg record;
BEGIN
 -- Check the actual runtime package lookup for every active package and
 -- require a real eligible subscriber-management policy as in CB-A fixtures.
 FOR pkg IN SELECT j.value AS item FROM public.platform_settings p
  CROSS JOIN LATERAL jsonb_array_elements(p.value->'packages') j
  WHERE p.setting_key='subscription_package_catalog' AND p.is_enabled
  AND coalesce((j.value->>'active')::boolean,true)
 LOOP
  IF public.powerhub_catalog_package(pkg.item->>'code') IS DISTINCT FROM pkg.item
  THEN RAISE EXCEPTION 'CB_A_REFERENCE_SEED_RUNTIME_PACKAGE_MISMATCH'; END IF;
 END LOOP;
 IF NOT EXISTS(SELECT 1 FROM public.package_feature_policies p JOIN public.feature_catalog f ON f.feature_key=p.feature_key
  WHERE p.feature_key='subscriber_management' AND p.policy='included' AND f.is_active
   AND public.powerhub_catalog_package(p.package_code) IS NOT NULL)
 THEN RAISE EXCEPTION 'CB_A_REFERENCE_SEED_RUNTIME_POLICY_MISSING'; END IF;
 RAISE NOTICE 'PR359_CBA_REFERENCE_SEED_RUNTIME_LOOKUP_PASS; service_role; no identity or tenant creation';
END $runtime$;
RESET ROLE;
ROLLBACK;
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
DO $empty$
BEGIN
 IF EXISTS(SELECT 1 FROM public.platform_settings) OR EXISTS(SELECT 1 FROM public.feature_catalog)
 OR EXISTS(SELECT 1 FROM public.package_feature_policies) OR EXISTS(SELECT 1 FROM public.tenants)
 OR EXISTS(SELECT 1 FROM public.users)
 THEN RAISE EXCEPTION 'CB_A_REFERENCE_SEED_ROLLBACK_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_REFERENCE_SEED_ROLLBACK_PASS; schema-only baseline remains empty; seed acceptance pending';
END $empty$;
ROLLBACK;
