-- Recover one exact, archived subscription-to-main-site attachment.
-- Candidate disposable clone only, never a release migration.
-- Evidence: R0 trigger definition digest and R4 function definition digest;
-- 20261123 definer-trigger-live-evidence records the complete attachment.
BEGIN;
SET LOCAL search_path TO pg_catalog, public;
DO $attachment$
DECLARE fn oid:=to_regprocedure('public.powerhub_ensure_owner_main_site()'); t record;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable attachment only'; END IF;
 IF fn IS NULL OR encode(extensions.digest(pg_get_functiondef(fn),'sha256'),'hex')
   IS DISTINCT FROM '8d402052eb2871a4f71c257ff882c4725c889152e827be46d9822859f844c2ca'
 THEN RAISE EXCEPTION 'CB_A_OWNER_MAIN_SITE_FUNCTION_DRIFT'; END IF;
 IF EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid='public.tenant_subscriptions'::regclass AND tgname='trg_powerhub_owner_subscription_main_site')
 THEN RAISE EXCEPTION 'CB_A_OWNER_MAIN_SITE_UNEXPECTED_EXISTING_ATTACHMENT'; END IF;
 CREATE TRIGGER trg_powerhub_owner_subscription_main_site AFTER INSERT ON public.tenant_subscriptions
 FOR EACH ROW EXECUTE FUNCTION public.powerhub_ensure_owner_main_site();
 -- Historical attachment capture uses the pretty deparser and an explicit
 -- public-visible search path. Its archived text hashes to the R0 digest.
 SELECT tgfoid,tgenabled,tgtype,pg_get_triggerdef(oid,true) AS ddl INTO STRICT t FROM pg_trigger
 WHERE tgrelid='public.tenant_subscriptions'::regclass AND tgname='trg_powerhub_owner_subscription_main_site' AND NOT tgisinternal;
 IF t.tgfoid IS DISTINCT FROM fn OR t.tgenabled::text IS DISTINCT FROM 'O'
 OR t.tgtype::integer IS DISTINCT FROM 5
 OR t.ddl IS DISTINCT FROM 'CREATE TRIGGER trg_powerhub_owner_subscription_main_site AFTER INSERT ON tenant_subscriptions FOR EACH ROW EXECUTE FUNCTION powerhub_ensure_owner_main_site()'
 OR encode(extensions.digest(t.ddl,'sha256'),'hex') IS DISTINCT FROM 'ccd5e6c00fcca41097ede309af76453bd3c00e670266ee89ad22048c7559defa'
 THEN RAISE EXCEPTION 'CB_A_OWNER_MAIN_SITE_ATTACHMENT_DRIFT'; END IF;
END $attachment$;

-- Exercise the historical behavior for new and already provisioned owners.
-- The business fixture rolls back; only the exact attachment survives.
SAVEPOINT owner_site_fixture;
DO $verify$
DECLARE package text; tenant bigint; site bigint; actor bigint; auth_id uuid;
 mode text; fixture_slug text; fixture_email text;
BEGIN
 SELECT p.package_code INTO package FROM public.package_feature_policies p
 JOIN public.feature_catalog f ON f.feature_key=p.feature_key AND f.is_active
 WHERE p.feature_key='subscriber_management' AND p.policy='included'
 AND public.powerhub_catalog_package(p.package_code) IS NOT NULL
 ORDER BY p.package_code LIMIT 1;
 IF package IS NULL THEN RAISE EXCEPTION 'CB_A_OWNER_MAIN_SITE_PACKAGE_MISSING'; END IF;
 FOREACH mode IN ARRAY ARRAY['missing','existing'] LOOP
  auth_id:=gen_random_uuid();fixture_slug:='cba-owner-attachment-'||mode;
  fixture_email:='cba-owner-attachment-'||mode||'@example.invalid';
  IF EXISTS(SELECT 1 FROM public.tenants WHERE tenants.slug=fixture_slug) THEN RAISE EXCEPTION 'CB_A_OWNER_MAIN_SITE_FIXTURE_COLLISION'; END IF;
  INSERT INTO auth.users(id,email,aud,role) VALUES(auth_id,fixture_email,'authenticated','authenticated');
  INSERT INTO public.users(auth_user_id,name,email,role,account_status)
   VALUES(auth_id,'Disposable owner attachment',fixture_email,'user','active') ON CONFLICT(auth_user_id) DO NOTHING;
  SELECT u.id INTO STRICT actor FROM public.users u WHERE u.auth_user_id=auth_id;
  INSERT INTO public.tenants(name,slug,status,package_code)
   VALUES('Disposable owner attachment',fixture_slug,'active',package) RETURNING id INTO tenant;
  INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status)
   VALUES(tenant,actor,'owner',true,'active');
  site:=NULL;
  IF mode='existing' THEN
   INSERT INTO public.sites(tenant_id,name,code,status)
    VALUES(tenant,'Existing owner branch','CBA-OWNER-'||tenant::text,'active') RETURNING id INTO site;
  END IF;
  IF (SELECT count(*) FROM public.sites s WHERE s.tenant_id=tenant)<>(CASE WHEN mode='existing' THEN 1 ELSE 0 END)
  THEN RAISE EXCEPTION 'CB_A_OWNER_MAIN_SITE_PRECONDITION'; END IF;
  INSERT INTO public.tenant_subscriptions(tenant_id,package_code,status,billing_cycle,started_at,ends_at,
    auto_renew,renewal_count,trial_duration_days,trial_enabled,trial_ends_at)
   VALUES(tenant,package,'active','monthly',now()-interval '1 day',now()+interval '20 days',false,0,NULL,false,NULL);
  IF (SELECT count(*) FROM public.sites s WHERE s.tenant_id=tenant)<>1
  OR NOT EXISTS(SELECT 1 FROM public.sites s JOIN public.staff_profiles sp ON sp.tenant_id=s.tenant_id AND sp.site_id=s.id
   WHERE s.tenant_id=tenant AND s.status='active' AND sp.user_id=actor AND sp.role='owner' AND sp.is_active
   AND ((mode='existing' AND s.id=site) OR (mode='missing' AND s.name='الفرع الرئيسي')))
  OR (SELECT count(*) FROM public.staff_profiles sp WHERE sp.tenant_id=tenant AND sp.user_id=actor AND sp.role='owner')<>1
  THEN RAISE EXCEPTION 'CB_A_OWNER_MAIN_SITE_BEHAVIOR_MISMATCH mode=%',mode; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_OWNER_MAIN_SITE_ATTACHMENT_BEHAVIOR_PASS cases=2; exact historical binding; disposable only';
END $verify$;
ROLLBACK TO SAVEPOINT owner_site_fixture;
COMMIT;
