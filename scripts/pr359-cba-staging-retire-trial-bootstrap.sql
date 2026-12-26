-- Candidate Staging cleanup: preserve the archival routine and existing users.
-- Never invoke the historical initializer. This fragment is not a release runner.
-- Execute only in the coordinated, exact-target Staging transaction once the
-- legitimate clean-start admin path has been verified. No changes to identities.
DO $retire_trial_bootstrap$
DECLARE
 f oid := pg_catalog.to_regprocedure('public.powerhub_staging_bootstrap_first_platform_admin()');
 original_path text := pg_catalog.current_setting('search_path');
 expected constant text := 'b997ca04a8e6ff245a23d59f4174f2685e903087e93b3fd9be0640c3700c333e';
 service oid;
BEGIN
 IF current_user<>'postgres' OR session_user<>'postgres' THEN
   RAISE EXCEPTION 'POWERHUB_STAGING_TRIAL_BOOTSTRAP_ADMIN_REQUIRED' USING ERRCODE='42501';
 END IF;
 PERFORM pg_catalog.set_config('search_path','pg_catalog',true);
 SELECT r.oid INTO STRICT service FROM pg_catalog.pg_roles r WHERE r.rolname='service_role';
 IF NOT EXISTS (
   SELECT FROM pg_catalog.pg_proc p WHERE p.oid=f AND p.prokind='f' AND p.prosecdef
    AND pg_catalog.pg_get_userbyid(p.proowner)='postgres'
    AND pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(pg_catalog.pg_get_functiondef(f),'UTF8')),'hex')=expected
 ) THEN RAISE EXCEPTION 'POWERHUB_STAGING_TRIAL_BOOTSTRAP_DEFINITION_CHANGED'; END IF;
 IF EXISTS (
   SELECT FROM pg_catalog.pg_proc p
   CROSS JOIN LATERAL pg_catalog.aclexplode(coalesce(p.proacl,pg_catalog.acldefault('f',p.proowner))) a
   WHERE p.oid=f AND a.grantee NOT IN (p.proowner,service)
 ) THEN RAISE EXCEPTION 'POWERHUB_STAGING_TRIAL_BOOTSTRAP_UNEXPECTED_GRANTEE'; END IF;
 REVOKE EXECUTE ON FUNCTION public.powerhub_staging_bootstrap_first_platform_admin() FROM service_role;
 IF EXISTS (
   SELECT FROM pg_catalog.pg_roles r WHERE r.rolname IN ('anon','authenticated','service_role')
   AND pg_catalog.has_function_privilege(r.oid,f,'EXECUTE')
 ) THEN RAISE EXCEPTION 'POWERHUB_STAGING_TRIAL_BOOTSTRAP_STILL_CALLABLE'; END IF;
 PERFORM pg_catalog.set_config('search_path',original_path,true);
END
$retire_trial_bootstrap$;
