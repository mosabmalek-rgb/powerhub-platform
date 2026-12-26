-- Seeded, independently restored database only. Do not create a hosted tenant.
BEGIN;
DO $package_boundary$
DECLARE package_column smallint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
    OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
    OR pg_is_in_recovery() OR EXISTS(SELECT FROM public.tenants)
 THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PACKAGE_DISPOSABLE_EMPTY_ONLY'; END IF;
 SELECT attnum INTO STRICT package_column
 FROM pg_attribute WHERE attrelid='public.tenants'::regclass AND attname='package_code' AND NOT attisdropped;
 IF NOT EXISTS (
   SELECT FROM pg_trigger t WHERE t.tgrelid='public.tenants'::regclass
     AND t.tgname='trg_powerhub_validate_tenant_package' AND t.tgtype=23 AND t.tgenabled='O'
     AND cardinality(t.tgattr::smallint[])=1 AND t.tgattr[0]=package_column
     AND t.tgfoid='public.powerhub_validate_tenant_package()'::regprocedure
     AND NOT t.tgisinternal
 ) THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PACKAGE_ATTACHMENT_DRIFT'; END IF;
END $package_boundary$;
SET LOCAL ROLE service_role;
DO $exercise$
DECLARE
 code text; observed text; invalid text;
 tenant_id constant bigint:=80000000000000;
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
   VALUES(tenant_id,'CB-A Package Fixture','cba-first-company-package',invalid);
   RAISE EXCEPTION 'CB_A_FIRST_COMPANY_INVALID_PACKAGE_WAS_STORED';
  EXCEPTION WHEN SQLSTATE '22023' THEN
   IF SQLERRM<>'INVALID_PACKAGE_CODE' THEN RAISE; END IF;
  END;
 END LOOP;
 INSERT INTO public.tenants(id,name,slug,package_code)
 VALUES(tenant_id,'CB-A Package Fixture','cba-first-company-package',' '||upper(code)||' ')
 RETURNING package_code INTO STRICT observed;
 IF observed IS DISTINCT FROM code THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PACKAGE_NOT_CANONICAL'; END IF;
 BEGIN
  UPDATE public.tenants SET package_code='cba-synthetic-no-such-package-2412' WHERE id=tenant_id;
  RAISE EXCEPTION 'CB_A_FIRST_COMPANY_INVALID_PACKAGE_UPDATE_WAS_STORED';
 EXCEPTION WHEN SQLSTATE '22023' THEN
  IF SQLERRM<>'INVALID_PACKAGE_CODE' THEN RAISE; END IF;
 END;
 UPDATE public.tenants SET status='suspended' WHERE id=tenant_id RETURNING package_code INTO STRICT observed;
 IF observed IS DISTINCT FROM code THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_STATUS_UPDATE_CHANGED_PACKAGE'; END IF;
END $exercise$;
ROLLBACK;
DO $rolled_back$
BEGIN
 IF EXISTS(SELECT FROM public.tenants) OR EXISTS(SELECT FROM public.notification_messages)
 OR EXISTS(SELECT FROM public.tenant_members)
 THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PACKAGE_ROLLBACK_FAILED'; END IF;
 RAISE NOTICE 'PR359_CBA_FIRST_COMPANY_PACKAGE_ROLLBACK_PASS; invalid_create=3; invalid_update=1; canonical=true; no_tenant_or_message_retained=true';
END $rolled_back$;
