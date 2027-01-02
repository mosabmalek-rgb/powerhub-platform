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
  'public.platform_access_invitations'::regclass,'public.access_invitations'::regclass,
  'net.http_request_queue'::regclass,'net._http_response'::regclass
 ] LOOP
  IF NOT has_table_privilege(table_oid,'SELECT') OR row_security_active(table_oid) THEN
   RAISE EXCEPTION 'POWERHUB_REUSE_INVENTORY_VISIBILITY_UNVERIFIED';
  END IF;
 END LOOP;
END
$visibility$;
WITH observed AS (
 SELECT pg_has_role(current_user,'pg_read_all_stats','USAGE') AS worker_stats_visible,
   current_setting('cron.launch_active_jobs',true) AS launcher_setting
)
SELECT jsonb_build_object(
 'format','powerhub-staging-reuse-session-inventory-v3',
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
 'cron_launch_active_jobs',CASE launcher_setting WHEN 'on' THEN true WHEN 'off' THEN false ELSE NULL END,
 -- Only labelled backends are counted; other sessions and external workers are not excluded.
 'cron_execution_workers_observed',CASE WHEN worker_stats_visible THEN (
   SELECT count(*) FROM pg_stat_activity
   WHERE backend_type LIKE 'pg_cron%' AND backend_type<>'pg_cron launcher'
 ) ELSE NULL END,
 'pending_net_requests',(SELECT count(*) FROM net.http_request_queue),
 'retained_net_responses',(SELECT count(*) FROM net._http_response),
 'legacy_credentials_retired',false,'target_pairing_verified',false,'external_workers_drained',false,'release_authorized',false)
FROM observed;
ROLLBACK;
