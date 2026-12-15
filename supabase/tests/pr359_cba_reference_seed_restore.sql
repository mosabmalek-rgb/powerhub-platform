-- Appended after BEGIN and CREATE TEMP VIEW ... AS <payload query>.
-- The shell admits only the fresh, unlinked independent restore stack.
-- This is a rollback-only reference bootstrap proof, not a hosted installer.
CREATE TEMP TABLE cba_reference_seed_expected(payload jsonb NOT NULL) ON COMMIT DROP;
INSERT INTO pg_temp.cba_reference_seed_expected VALUES (:'cba_reference_seed_json'::jsonb);
DO $reference_seed$
DECLARE expected jsonb; observed jsonb; attempt integer; n_catalog integer; n_features integer; n_policies integer;
 feature_count integer; policy_count integer; package_count integer; catalog jsonb;
 generated_count integer; policy_before_replay jsonb; policy_after_replay jsonb;
 extra_rows integer; affected integer; expected_extra integer;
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
 OR jsonb_typeof(expected->'supportCategories') IS DISTINCT FROM 'array' OR jsonb_array_length(expected->'supportCategories')=0
 OR jsonb_typeof(expected->'supportSla') IS DISTINCT FROM 'array' OR jsonb_array_length(expected->'supportSla')=0
 OR jsonb_typeof(expected->'supportSettings') IS DISTINCT FROM 'array' OR jsonb_array_length(expected->'supportSettings')=0
 OR jsonb_typeof(expected->'supportTags') IS DISTINCT FROM 'array' OR jsonb_array_length(expected->'supportTags')=0
 OR jsonb_typeof(expected->'supportQuickReplies') IS DISTINCT FROM 'array' OR jsonb_array_length(expected->'supportQuickReplies')=0
 OR jsonb_typeof(expected->'smsPlans') IS DISTINCT FROM 'array' OR jsonb_array_length(expected->'smsPlans')=0
 -- Only the explicitly migrated platform_support capability is allowed.
 -- The AI agent must start disabled. Reject changed source, never copy arbitrary grants.
 OR expected->'supportCapability' IS DISTINCT FROM
   '[{"platform_role":"platform_support","capability":"manageSupportChat","is_allowed":true}]'::jsonb
 OR expected->'aiDefaults' IS DISTINCT FROM
   '{"id":true,"enabled":false,"model":"gemini-2.5-flash","min_retrieval_score":0.05,"max_articles":5,"max_history_messages":12,"handoff_on_unknown":true}'::jsonb
 THEN RAISE EXCEPTION 'CB_A_REFERENCE_SEED_INVALID_PAYLOAD'; END IF;
 -- Source migrations 20260920213000 and 20261019130000. Never import the
 -- historic public base URL or arbitrary global settings into a new environment.
 IF expected->'globalSettings' IS DISTINCT FROM
  '[{"setting_key":"payment_documentation","is_enabled":true,"value":{"feature":"payment_documentation","defaultPolicy":"addon"},"message":"إتاحة توثيق الدفع الإلكتروني لأصحاب المولدات بحسب سياسة الباقة وتفعيل الحساب."},{"setting_key":"public_plan_visibility","is_enabled":true,"value":{"showPlans":true},"message":"التحكم الإداري في عرض باقات الاشتراك على الصفحة الرئيسية."}]'::jsonb
 THEN RAISE EXCEPTION 'CB_A_GLOBAL_REFERENCE_SETTINGS_SOURCE_DRIFT'; END IF;
 feature_count:=jsonb_array_length(expected->'features');
 policy_count:=jsonb_array_length(expected->'policies');
 package_count:=jsonb_array_length(catalog->'value'->'packages');
 IF feature_count=0 OR policy_count=0 OR package_count=0
 OR EXISTS(SELECT 1 FROM public.feature_catalog)
 OR EXISTS(SELECT 1 FROM public.package_feature_policies)
 OR EXISTS(SELECT 1 FROM public.platform_settings)
 OR EXISTS(SELECT 1 FROM public.chat_support_categories)
 OR EXISTS(SELECT 1 FROM public.chat_support_sla_policies)
 OR EXISTS(SELECT 1 FROM public.chat_support_settings)
 OR EXISTS(SELECT 1 FROM public.chat_support_tags)
 OR EXISTS(SELECT 1 FROM public.chat_support_quick_replies)
 OR EXISTS(SELECT 1 FROM public.platform_sms_plans)
 OR EXISTS(SELECT 1 FROM private.chat_ai_settings)
 OR EXISTS(SELECT 1 FROM private.platform_capability_policies)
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
  INSERT INTO public.platform_settings(setting_key,is_enabled,value,message)
  SELECT x.setting_key,x.is_enabled,x.value,x.message
  FROM jsonb_to_recordset(expected->'globalSettings') AS x(setting_key text,is_enabled boolean,value jsonb,message text)
  ON CONFLICT(setting_key) DO NOTHING;
  GET DIAGNOSTICS affected=ROW_COUNT;
  IF (attempt=1 AND affected<>2) OR (attempt=2 AND affected<>0)
  THEN RAISE EXCEPTION 'CB_A_GLOBAL_REFERENCE_SETTINGS_REPLAY_MISMATCH'; END IF;
  IF EXISTS(SELECT 1 FROM public.platform_settings WHERE setting_key='powerhub_public_url')
  THEN RAISE EXCEPTION 'CB_A_ENVIRONMENT_URL_TRANSFERRED'; END IF;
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
  -- Natural keys only. Identity values, actor IDs and original timestamps are not transferred.
  extra_rows:=0;
  INSERT INTO public.chat_support_categories(code,name,description,default_first_response_minutes,default_resolution_minutes,is_active,sort_order)
  SELECT x.code,x.name,x.description,x.default_first_response_minutes,x.default_resolution_minutes,x.is_active,x.sort_order FROM jsonb_to_recordset(expected->'supportCategories') AS x(code text,name text,description text,default_first_response_minutes integer,default_resolution_minutes integer,is_active boolean,sort_order integer)
  ON CONFLICT(code) DO NOTHING;
  GET DIAGNOSTICS affected=ROW_COUNT;
  extra_rows:=extra_rows+affected;
  INSERT INTO public.chat_support_sla_policies(priority,multiplier)
  SELECT x.priority,x.multiplier FROM jsonb_to_recordset(expected->'supportSla') AS x(priority text,multiplier numeric)
  ON CONFLICT(priority) DO NOTHING;
  GET DIAGNOSTICS affected=ROW_COUNT;
  extra_rows:=extra_rows+affected;
  INSERT INTO public.chat_support_settings(id,auto_close_after_minutes,reopen_window_minutes)
  SELECT x.id,x.auto_close_after_minutes,x.reopen_window_minutes FROM jsonb_to_recordset(expected->'supportSettings') AS x(id boolean,auto_close_after_minutes integer,reopen_window_minutes integer)
  ON CONFLICT(id) DO NOTHING;
  GET DIAGNOSTICS affected=ROW_COUNT;
  extra_rows:=extra_rows+affected;
  INSERT INTO public.chat_support_tags(code,name,color,is_active)
  SELECT x.code,x.name,x.color,x.is_active FROM jsonb_to_recordset(expected->'supportTags') AS x(code text,name text,color text,is_active boolean)
  ON CONFLICT(code) DO NOTHING;
  GET DIAGNOSTICS affected=ROW_COUNT;
  extra_rows:=extra_rows+affected;
  INSERT INTO public.chat_support_quick_replies(category_code,shortcut,title,body,is_active)
  SELECT x.category_code,x.shortcut,x.title,x.body,x.is_active FROM jsonb_to_recordset(expected->'supportQuickReplies') AS x(category_code text,shortcut text,title text,body text,is_active boolean)
  ON CONFLICT(shortcut) DO NOTHING;
  GET DIAGNOSTICS affected=ROW_COUNT;
  extra_rows:=extra_rows+affected;
  INSERT INTO public.platform_sms_plans(code,name,description,included_messages,is_active)
  SELECT x.code,x.name,x.description,x.included_messages,x.is_active FROM jsonb_to_recordset(expected->'smsPlans') AS x(code text,name text,description text,included_messages integer,is_active boolean)
  ON CONFLICT(code) DO NOTHING;
  GET DIAGNOSTICS affected=ROW_COUNT;
  extra_rows:=extra_rows+affected;
  -- Recreate the two exact migration defaults, never copy user/actor identity.
  INSERT INTO private.chat_ai_settings(id,enabled,model,min_retrieval_score,max_articles,max_history_messages,handoff_on_unknown)
  VALUES(true,false,'gemini-2.5-flash',0.05,5,12,true) ON CONFLICT(id) DO NOTHING;
  GET DIAGNOSTICS affected=ROW_COUNT;
  IF (attempt=1 AND affected<>1) OR (attempt=2 AND affected<>0)
  THEN RAISE EXCEPTION 'CB_A_AI_DEFAULT_REPLAY_MISMATCH'; END IF;
  INSERT INTO private.platform_capability_policies(platform_role,capability,is_allowed)
  VALUES('platform_support','manageSupportChat',true) ON CONFLICT(platform_role,capability) DO NOTHING;
  GET DIAGNOSTICS affected=ROW_COUNT;
  IF (attempt=1 AND affected<>1) OR (attempt=2 AND affected<>0)
  THEN RAISE EXCEPTION 'CB_A_SUPPORT_CAPABILITY_REPLAY_MISMATCH'; END IF;
  expected_extra:=jsonb_array_length(expected->'supportCategories')+jsonb_array_length(expected->'supportSla')+jsonb_array_length(expected->'supportSettings')+jsonb_array_length(expected->'supportTags')+jsonb_array_length(expected->'supportQuickReplies')+jsonb_array_length(expected->'smsPlans');
  IF (attempt=1 AND extra_rows IS DISTINCT FROM expected_extra)
     OR (attempt=2 AND extra_rows IS DISTINCT FROM 0)
  THEN RAISE EXCEPTION 'CB_A_PUBLIC_REFERENCE_EXTRA_REPLAY_MISMATCH'; END IF;
  SELECT payload INTO STRICT observed FROM pg_temp.cba_reference_seed_observed;
  IF observed IS DISTINCT FROM expected
    OR (attempt=1 AND (n_catalog<>1 OR n_features<>feature_count OR n_policies<policy_count-generated_count
      OR n_policies>policy_count))
    OR (attempt=2 AND ROW(n_catalog,n_features,n_policies) IS DISTINCT FROM ROW(0,0,0))
  THEN RAISE EXCEPTION 'CB_A_REFERENCE_SEED_EXACT_REPLAY_MISMATCH'; END IF;
  SELECT jsonb_build_array(
    (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.setting_key) FROM public.platform_settings p),
    (SELECT jsonb_agg(to_jsonb(f) ORDER BY f.feature_key) FROM public.feature_catalog f),
    (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.package_code,p.feature_key) FROM public.package_feature_policies p),
    (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.code) FROM public.chat_support_categories p),
    (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.priority) FROM public.chat_support_sla_policies p),
    (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.chat_support_settings p),
    (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.code) FROM public.chat_support_tags p),
    (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.shortcut) FROM public.chat_support_quick_replies p),
    (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.code) FROM public.platform_sms_plans p),
    (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM private.chat_ai_settings p),
    (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.platform_role,p.capability) FROM private.platform_capability_policies p))
  INTO policy_after_replay;
  IF attempt=1 THEN
   policy_before_replay:=policy_after_replay;
   RAISE NOTICE 'PR359_CBA_REFERENCE_SEED_TRIGGER_ORDER_PASS; generated=% explicit_insert_or_reconcile=%',generated_count,n_policies;
  ELSIF policy_before_replay IS DISTINCT FROM policy_after_replay THEN
   RAISE EXCEPTION 'CB_A_REFERENCE_SEED_REPLAY_MUTATED_ROWS';
  END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_REFERENCE_SEED_EXACT_REPLAY_PASS; packages=% features=% policies=% replay=0',package_count,feature_count,policy_count;
 RAISE NOTICE 'PR359_CBA_PUBLIC_SUPPORT_SMS_SEED_PASS; rows=% replay=0; no identities',expected_extra;
 -- ACLs must remain unchanged: the known default policy is not a browser write grant.
 IF has_table_privilege('anon','private.platform_capability_policies','INSERT')
 OR has_table_privilege('anon','private.platform_capability_policies','UPDATE')
 OR has_table_privilege('authenticated','private.platform_capability_policies','INSERT')
 OR has_table_privilege('authenticated','private.platform_capability_policies','UPDATE')
 OR EXISTS(SELECT 1 FROM private.chat_ai_settings WHERE enabled OR updated_by_user_id IS NOT NULL)
 OR EXISTS(SELECT 1 FROM private.platform_capability_policies WHERE updated_by_user_id IS NOT NULL)
 THEN RAISE EXCEPTION 'CB_A_PRIVATE_BOOTSTRAP_BOUNDARY'; END IF;
 RAISE NOTICE 'PR359_CBA_PRIVATE_DEFAULTS_SEED_PASS; disabled AI; exact platform_support migration policy; no actor identity';
 RAISE NOTICE 'PR359_CBA_GLOBAL_REFERENCE_SETTINGS_SEED_PASS; payment documentation and plan visibility; URL environment-specific';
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
 OR EXISTS(SELECT 1 FROM public.package_feature_policies)
 OR EXISTS(SELECT 1 FROM public.chat_support_categories)
 OR EXISTS(SELECT 1 FROM public.chat_support_sla_policies)
 OR EXISTS(SELECT 1 FROM public.chat_support_settings)
 OR EXISTS(SELECT 1 FROM public.chat_support_tags)
 OR EXISTS(SELECT 1 FROM public.chat_support_quick_replies)
 OR EXISTS(SELECT 1 FROM public.platform_sms_plans)
 OR EXISTS(SELECT 1 FROM private.chat_ai_settings)
 OR EXISTS(SELECT 1 FROM private.platform_capability_policies)
 OR EXISTS(SELECT 1 FROM public.tenants)
 OR EXISTS(SELECT 1 FROM public.users)
 THEN RAISE EXCEPTION 'CB_A_REFERENCE_SEED_ROLLBACK_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_REFERENCE_SEED_ROLLBACK_PASS; schema-only baseline remains empty; seed acceptance pending';
END $empty$;
ROLLBACK;
