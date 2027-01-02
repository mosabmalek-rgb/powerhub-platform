-- Aggregate only; never select token material, user identities, or keys.
-- A link describes storage/cascade scope, not current credential validity.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path=pg_catalog;
SET LOCAL statement_timeout='12s';
SET LOCAL lock_timeout='2s';
DO $visibility$
DECLARE rel regclass;
BEGIN
 FOREACH rel IN ARRAY ARRAY[to_regclass('auth.refresh_tokens'),to_regclass('auth.sessions'),to_regclass('auth.users'),
  to_regclass('auth.webauthn_challenges'),to_regclass('auth.webauthn_credentials'),to_regclass('auth.scim_users')]
 LOOP
  IF rel IS NULL OR NOT has_table_privilege(rel,'SELECT') OR row_security_active(rel) THEN
   RAISE EXCEPTION 'POWERHUB_REFRESH_LINK_INVENTORY_VISIBILITY_UNVERIFIED';
  END IF;
 END LOOP;
END $visibility$;
WITH classified AS (
 SELECT CASE
  WHEN t.session_id IS NULL THEN 'missing_session_link'
  WHEN s.id IS NULL THEN 'session_row_missing'
  WHEN t.user_id IS NULL OR t.user_id::text IS DISTINCT FROM s.user_id::text THEN 'user_mismatch_or_unknown'
  WHEN u.id IS NULL THEN 'user_row_missing'
  ELSE 'matching_session_and_user'
 END AS disposition, t.revoked
 FROM auth.refresh_tokens t LEFT JOIN auth.sessions s ON s.id=t.session_id
 LEFT JOIN auth.users u ON u.id=s.user_id
)
SELECT jsonb_build_object(
 'format','powerhub-staging-refresh-link-inventory-v1','read_only',current_setting('transaction_read_only')::boolean,
 'snapshot_at',transaction_timestamp(),
 'retained_refresh_records',count(*),
 'retained_refresh_records_without_matching_session',count(*) FILTER (WHERE disposition IN ('missing_session_link','session_row_missing')),
 'refresh_records_not_marked_revoked',count(*) FILTER (WHERE revoked IS DISTINCT FROM true),
 'not_revoked_matching_session_and_user',count(*) FILTER (WHERE revoked IS DISTINCT FROM true AND disposition='matching_session_and_user'),
 'not_revoked_missing_session_link',count(*) FILTER (WHERE revoked IS DISTINCT FROM true AND disposition='missing_session_link'),
 'not_revoked_session_row_missing',count(*) FILTER (WHERE revoked IS DISTINCT FROM true AND disposition='session_row_missing'),
 'not_revoked_user_mismatch_or_unknown',count(*) FILTER (WHERE revoked IS DISTINCT FROM true AND disposition='user_mismatch_or_unknown'),
 'not_revoked_user_row_missing',count(*) FILTER (WHERE revoked IS DISTINCT FROM true AND disposition='user_row_missing'),
 'retained_webauthn_challenges',(SELECT count(*) FROM auth.webauthn_challenges),
 'retained_webauthn_credentials',(SELECT count(*) FROM auth.webauthn_credentials),
 'retained_scim_users',(SELECT count(*) FROM auth.scim_users),
 'credential_validity_verified',false,'deletion_authorized',false,'release_authorized',false)
FROM classified;
ROLLBACK;
