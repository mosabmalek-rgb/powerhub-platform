-- Native PostgreSQL fixture. This routine throws if ever invoked.
DO $roles$
BEGIN
 IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role; END IF;
 IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon; END IF;
 IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated; END IF;
END
$roles$;
CREATE ROLE ph_legacy_unreviewed;
CREATE TABLE public.ph_trial_bootstrap_marker(n integer);
CREATE FUNCTION public.powerhub_staging_bootstrap_first_platform_admin()
 RETURNS integer LANGUAGE plpgsql SECURITY DEFINER AS $fn$
 BEGIN RAISE EXCEPTION 'POWERHUB_SYNTHETIC_BOOTSTRAP_MUST_NOT_RUN'; END $fn$;
REVOKE EXECUTE ON FUNCTION public.powerhub_staging_bootstrap_first_platform_admin() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.powerhub_staging_bootstrap_first_platform_admin() TO service_role;
