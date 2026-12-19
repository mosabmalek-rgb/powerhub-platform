-- Read-only diagnostic immediately preceding the candidate import in the same
-- psql session. Neither role parity nor this disposable marker authorizes
-- a hosted restore. The outer worker-off proof remains mandatory.
SELECT format(
  'PR359_CBA_DISPOSABLE_IMPORT_ROLE_OBSERVED direct_postgres=%s superuser=%s bypassrls=%s managed_admin_member=%s cron_launcher_off=%s hosted_restore_authorized=false',
  current_user = 'postgres' AND session_user = current_user,
  role.rolsuper,
  role.rolbypassrls,
  pg_has_role(current_user, 'supabase_admin', 'MEMBER'),
  COALESCE(current_setting('cron.launch_active_jobs', true) = 'off', false)
)
FROM pg_catalog.pg_roles AS role
WHERE role.rolname = current_user;
