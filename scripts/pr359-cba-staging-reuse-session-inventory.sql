-- Read-only prerequisite inventory. Zero retained records alone does not
-- revoke legacy JWT/API/DB keys, bind a deployment, or authorize reuse.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path=pg_catalog;
SET LOCAL statement_timeout='12s';
SET LOCAL lock_timeout='2s';
DO $visibility$
DECLARE table_oid regclass;
BEGIN
 FOREACH table_oid IN ARRAY ARRAY[
  'public.tenants'::regclass,'public.users'::regclass,'auth.users'::regclass,
  'auth.sessions'::regclass,'auth.refresh_tokens'::regclass,'public.mobile_api_sessions'::regclass,
  'public.powerhub_user_device_locks'::regclass,'cron.job'::regclass,
  'public.platform_access_invitations'::regclass,'public.access_invitations'::regclass
 ] LOOP
  IF NOT has_table_privilege(table_oid,'SELECT') OR row_security_active(table_oid) THEN
   RAISE EXCEPTION 'POWERHUB_REUSE_INVENTORY_VISIBILITY_UNVERIFIED';
  END IF;
 END LOOP;
END
$visibility$;
SELECT jsonb_build_object(
 'format','powerhub-staging-reuse-session-inventory-v2',
 'snapshot_at',transaction_timestamp(),
 'read_only',current_setting('transaction_read_only')::boolean,
 'trial_tenants',(SELECT count(*) FROM public.tenants),
 'application_users',(SELECT count(*) FROM public.users),
 'auth_users',(SELECT count(*) FROM auth.users),
 'retained_auth_sessions',(SELECT count(*) FROM auth.sessions),
 'auth_sessions_without_elapsed_not_after',(SELECT count(*) FROM auth.sessions WHERE not_after IS NULL OR not_after>transaction_timestamp()),
 'refresh_records_not_marked_revoked',(SELECT count(*) FROM auth.refresh_tokens WHERE revoked IS DISTINCT FROM true),
 'mobile_sessions_without_revocation_or_elapsed_expiry',(SELECT count(*) FROM public.mobile_api_sessions WHERE revoked_at IS NULL AND (expires_at IS NULL OR expires_at>transaction_timestamp())),
 'web_device_locks_without_elapsed_expiry',(SELECT count(*) FROM public.powerhub_user_device_locks WHERE locked_until IS NULL OR locked_until>transaction_timestamp()),
 -- Do not return any invitation identities, addresses, tokens, roles or tenant IDs.
 -- Missing expiry is counted conservatively as unresolved, not as usable.
 'platform_invitations_not_closed_or_elapsed',(SELECT count(*) FROM public.platform_access_invitations
   WHERE status::text='invited' AND (expires_at IS NULL OR expires_at>=transaction_timestamp())),
 'tenant_invitations_not_closed_or_elapsed',(SELECT count(*) FROM public.access_invitations
   WHERE status::text='invited' AND (expires_at IS NULL OR expires_at>=transaction_timestamp())),
 'cron_jobs',(SELECT count(*) FROM cron.job),
 'cron_jobs_not_marked_inactive',(SELECT count(*) FROM cron.job WHERE active IS DISTINCT FROM false),
 'legacy_credentials_retired',false,'target_pairing_verified',false,'release_authorized',false);
ROLLBACK;
