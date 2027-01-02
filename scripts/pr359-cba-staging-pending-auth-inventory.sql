-- Read-only continuation-state inventory for Staging reuse. No token, code,
-- identity, timestamp from individual rows, or provider credential leaves the DB.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path=pg_catalog;
SET LOCAL statement_timeout='12s';
SET LOCAL lock_timeout='2s';
DO $visibility$
DECLARE rel regclass;
BEGIN
 FOREACH rel IN ARRAY ARRAY[
  to_regclass('auth.flow_state'),to_regclass('auth.one_time_tokens'),
  to_regclass('auth.mfa_challenges'),to_regclass('auth.oauth_authorizations'),
  to_regclass('auth.oauth_consents'),to_regclass('auth.saml_relay_states')
 ] LOOP
  IF rel IS NULL OR NOT has_table_privilege(rel,'SELECT') OR row_security_active(rel) THEN
   RAISE EXCEPTION 'POWERHUB_PENDING_AUTH_INVENTORY_VISIBILITY_UNVERIFIED';
  END IF;
 END LOOP;
END $visibility$;
SELECT jsonb_build_object(
 'format','powerhub-staging-pending-auth-inventory-v1',
 'snapshot_at',transaction_timestamp(),
 'read_only',current_setting('transaction_read_only')::boolean,
 'retained_auth_flows',(SELECT count(*) FROM auth.flow_state),
 'retained_one_time_records',(SELECT count(*) FROM auth.one_time_tokens),
 'one_time_records_without_elapsed_expiry',(SELECT count(*) FROM auth.one_time_tokens
   WHERE expires_at IS NULL OR expires_at>transaction_timestamp()),
 'retained_mfa_challenges',(SELECT count(*) FROM auth.mfa_challenges),
 'retained_oauth_authorizations',(SELECT count(*) FROM auth.oauth_authorizations),
 'oauth_authorizations_without_elapsed_expiry',(SELECT count(*) FROM auth.oauth_authorizations
   WHERE expires_at IS NULL OR expires_at>transaction_timestamp()),
 'retained_oauth_consents',(SELECT count(*) FROM auth.oauth_consents),
 'oauth_consents_without_revocation',(SELECT count(*) FROM auth.oauth_consents WHERE revoked_at IS NULL),
 'retained_saml_relay_states',(SELECT count(*) FROM auth.saml_relay_states),
 'credential_validity_verified',false,'legacy_credentials_retired',false,'release_authorized',false);
ROLLBACK;
