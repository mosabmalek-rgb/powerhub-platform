-- Non-authorizing, aggregate-only inspection. Bind the exact target outside SQL.
-- Never invokes an initializer or promotes an account. Re-run after reset.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path=pg_catalog;
SET LOCAL statement_timeout='12s';
SET LOCAL lock_timeout='2s';
DO $visibility$
DECLARE relation_oid regclass;
BEGIN
  FOREACH relation_oid IN ARRAY ARRAY['public.users'::regclass,'auth.users'::regclass] LOOP
    IF NOT has_table_privilege(relation_oid,'SELECT') OR row_security_active(relation_oid) THEN
      RAISE EXCEPTION 'POWERHUB_FIRST_OWNER_VISIBILITY_UNVERIFIED';
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM pg_roles WHERE rolname IN ('anon','authenticated','service_role'))<>3 THEN
    RAISE EXCEPTION 'POWERHUB_FIRST_OWNER_RUNTIME_ROLES_UNVERIFIED';
  END IF;
END
$visibility$;
WITH privileged AS (
  SELECT p.role,p.platform_role,p.account_status,p.auth_user_id,
         a.id IS NOT NULL AS auth_profile_exists,a.email_confirmed_at,a.deleted_at,a.banned_until,
         (SELECT count(*) FROM public.users other WHERE other.auth_user_id=p.auth_user_id) AS auth_profile_count
  FROM public.users p LEFT JOIN auth.users a ON a.id=p.auth_user_id
  WHERE p.role='admin' OR p.platform_role IN ('platform_owner','platform_admin','finance_admin','platform_support')
), profiles AS (
  SELECT count(*) AS privileged_total,
         count(*) FILTER (WHERE role='admin' AND platform_role='platform_owner'
           AND account_status='active' AND auth_profile_count=1 AND email_confirmed_at IS NOT NULL
           AND deleted_at IS NULL AND (banned_until IS NULL OR banned_until<=transaction_timestamp())) AS eligible_owner_shape,
         jsonb_build_object(
           'not_owner_role',count(*) FILTER (WHERE role IS DISTINCT FROM 'admin' OR platform_role IS DISTINCT FROM 'platform_owner'),
           'inactive_profile',count(*) FILTER (WHERE account_status IS DISTINCT FROM 'active'),
           'missing_auth_link',count(*) FILTER (WHERE auth_user_id IS NULL),
           'missing_auth_record',count(*) FILTER (WHERE auth_user_id IS NOT NULL AND NOT auth_profile_exists),
           'shared_auth_link',count(*) FILTER (WHERE auth_profile_count>1),
           'unconfirmed_auth',count(*) FILTER (WHERE auth_profile_exists AND email_confirmed_at IS NULL),
           'deleted_auth',count(*) FILTER (WHERE deleted_at IS NOT NULL),
           'banned_auth',count(*) FILTER (WHERE banned_until>transaction_timestamp())
         ) AS privileged_profile_blockers
  FROM privileged
), historical AS (
  -- Include same-name overloads: a default argument may leave the old
  -- zero-argument call usable after EXECUTE was revoked on the original.
  SELECT p.oid,p.proowner,p.proacl,
    p.prokind<>'f' OR p.pronargs<>0 AS nonoriginal_signature
  FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
  WHERE n.nspname='public' AND p.prokind IN ('f','p')
    AND p.proname IN ('powerhub_staging_bootstrap_first_platform_admin',
      'powerhub_staging_transfer_platform_admin_to_known_e2e_account')
), legacy AS (
  SELECT count(*) AS historical_present,
         count(*) FILTER (WHERE nonoriginal_signature) AS additional_signatures,
         count(*) FILTER (WHERE EXISTS(
           SELECT FROM aclexplode(coalesce(h.proacl,acldefault('f',h.proowner))) acl
           WHERE acl.privilege_type='EXECUTE' AND acl.grantee<>h.proowner
         ) OR EXISTS(
           SELECT FROM pg_roles r WHERE r.rolname IN ('anon','authenticated','service_role')
             AND has_function_privilege(r.oid,h.oid,'EXECUTE')
         )) AS historical_callable
  FROM historical h
)
SELECT jsonb_build_object(
 'format','powerhub-first-owner-inventory-v2',
 'snapshot_at',transaction_timestamp(),
 'read_only',current_setting('transaction_read_only')::boolean,
 'retained_privileged_profiles',privileged_total,
 'eligible_owner_profile_shape',eligible_owner_shape,
 'privileged_profile_blockers',privileged_profile_blockers,
 'historical_trial_admin_routines',historical_present,
 'historical_trial_admin_routines_with_nonowner_access',historical_callable,
 'historical_trial_admin_additional_signatures',additional_signatures,
 'result', CASE
   WHEN historical_callable<>0 THEN 'TRIAL_ADMIN_ROUTINES_EXPOSED'
   WHEN additional_signatures<>0 THEN 'TRIAL_ADMIN_SIGNATURES_REQUIRE_RECONCILIATION'
   WHEN privileged_total=0 THEN 'NO_PRIVILEGED_PROFILE'
   WHEN privileged_total=1 AND eligible_owner_shape=1 THEN 'ONE_OWNER_REQUIRES_IDENTITY_AND_LOGIN_PROOF'
   ELSE 'PRIVILEGED_PROFILES_REQUIRE_RECONCILIATION'
 END,
 'designated_owner_verified',false,'authenticated_owner_path_verified',false,'release_authorized',false
) FROM profiles CROSS JOIN legacy;
ROLLBACK;
