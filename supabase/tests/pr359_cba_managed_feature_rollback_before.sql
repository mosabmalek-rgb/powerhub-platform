-- Disposable repaired peer only. No managed-policy attachment is authorized
-- for hosted installation; exact statement bytes follow in this transaction.
BEGIN;
SET LOCAL lock_timeout='5s';SET LOCAL statement_timeout='20s';
DO $scope$
BEGIN
 IF current_database()<>'pr359_cba_repaired_package_peer' OR current_user<>'postgres' OR session_user<>current_user OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle' OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR EXISTS(SELECT FROM public.tenants) OR EXISTS(SELECT FROM storage.buckets) OR EXISTS(SELECT FROM storage.objects)
 OR EXISTS(SELECT FROM pg_policy WHERE polrelid IN ('storage.objects'::regclass,'realtime.messages'::regclass))
 OR NOT EXISTS(SELECT FROM pg_class WHERE oid='storage.objects'::regclass AND relrowsecurity AND pg_get_userbyid(relowner)='supabase_storage_admin')
 OR NOT EXISTS(SELECT FROM pg_class WHERE oid='realtime.messages'::regclass AND relrowsecurity AND pg_get_userbyid(relowner)='supabase_realtime_admin')
 OR EXISTS(SELECT FROM pg_trigger WHERE tgrelid='auth.users'::regclass AND tgname='on_auth_user_created_powerhub')
 THEN RAISE EXCEPTION 'CB_A_MANAGED_FEATURE_DISPOSABLE_BASELINE_REQUIRED'; END IF;
END $scope$;
CREATE TEMP TABLE cba_managed_before ON COMMIT DROP AS
 SELECT c.oid,c.relowner,c.relrowsecurity,c.relforcerowsecurity,c.relacl,has_table_privilege('service_role',c.oid,'SELECT') service_select,has_table_privilege('service_role',c.oid,'INSERT') service_insert,has_table_privilege('service_role',c.oid,'UPDATE') service_update,has_table_privilege('service_role',c.oid,'DELETE') service_delete
 FROM pg_class c WHERE c.oid IN ('storage.objects'::regclass,'realtime.messages'::regclass,'storage.buckets'::regclass);
