-- Fail closed immediately before restoring in the same psql transaction.
-- This is a disposable-stack prerequisite, never a hosted restore approval.
DO $import_role$
DECLARE
  role_is_superuser boolean;
  role_bypasses_rls boolean;
BEGIN
  IF current_user <> 'postgres' OR session_user <> current_user THEN
    RAISE EXCEPTION 'CB_A_DISPOSABLE_IMPORT_ROLE_MISMATCH';
  END IF;
  SELECT r.rolsuper, r.rolbypassrls
    INTO STRICT role_is_superuser, role_bypasses_rls
    FROM pg_catalog.pg_roles AS r
   WHERE r.rolname = current_user;
  IF role_is_superuser OR NOT role_bypasses_rls OR
     pg_catalog.pg_has_role(current_user, 'supabase_admin', 'MEMBER') THEN
    RAISE EXCEPTION 'CB_A_DISPOSABLE_IMPORT_ROLE_PRIVILEGE_MISMATCH';
  END IF;
  -- pg_settings supplies configured source; current_setting alone could
  -- observe a session override rather than the disposable supervisor's reload.
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_settings
     WHERE name = 'cron.launch_active_jobs'
       AND setting = 'off' AND context = 'sighup'
       AND source = 'configuration file' AND NOT pending_restart
  ) THEN
    RAISE EXCEPTION 'CB_A_DISPOSABLE_IMPORT_CRON_NOT_DISABLED';
  END IF;
END
$import_role$;
SELECT 'PR359_CBA_DISPOSABLE_IMPORT_ROLE_OBSERVED direct_postgres=t superuser=f bypassrls=t managed_admin_member=f cron_launcher_off=t hosted_restore_authorized=false';
