-- Only the isolated repaired-default native CI fixture. No production
-- initializer, no persistent routine, no existing-profile elevation.
BEGIN;
SET LOCAL lock_timeout='5s';
SET LOCAL statement_timeout='20s';
LOCK TABLE public.users IN SHARE ROW EXCLUSIVE MODE;
CREATE TEMP TABLE cba_native_owner_identity(subject uuid NOT NULL) ON COMMIT DROP;
INSERT INTO cba_native_owner_identity VALUES (:'cba_owner_subject'::uuid);
CREATE FUNCTION pg_temp.cba_native_first_owner(p_subject uuid)
RETURNS boolean LANGUAGE plpgsql AS $fixture$
DECLARE expected uuid;
BEGIN
 IF current_database()<>'postgres' OR current_user<>'postgres' OR session_user<>'postgres'
 OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 THEN RAISE EXCEPTION 'CB_A_NATIVE_OWNER_FIXTURE_SCOPE'; END IF;
 SELECT subject INTO STRICT expected FROM pg_temp.cba_native_owner_identity;
 IF p_subject IS DISTINCT FROM expected THEN RAISE EXCEPTION 'CB_A_NATIVE_OWNER_OTHER_SUBJECT'; END IF;
 IF EXISTS(SELECT FROM public.users) OR EXISTS(SELECT FROM public.tenants)
 OR EXISTS(SELECT FROM public.tenant_members) OR EXISTS(SELECT FROM public.staff_profiles)
 OR EXISTS(SELECT FROM public.tenant_subscriptions)
 THEN RAISE EXCEPTION 'CB_A_NATIVE_OWNER_NOT_EMPTY'; END IF;
 IF (SELECT count(*) FROM auth.users)<>1 OR NOT EXISTS(
  SELECT FROM auth.users WHERE id=expected AND email='cba-native-first-platform-owner@example.invalid'
  AND role='authenticated' AND aud='authenticated' AND email_confirmed_at IS NOT NULL
  AND deleted_at IS NULL AND (banned_until IS NULL OR banned_until<=transaction_timestamp()))
 THEN RAISE EXCEPTION 'CB_A_NATIVE_OWNER_AUTH_SHAPE'; END IF;
 -- New profile only. Never UPDATE a user, grant a database role, expose a
 -- public routine, or accept an identity beyond the fixed synthetic fixture.
 INSERT INTO public.users(auth_user_id,email,name,role,platform_role,account_status,must_change_password)
 VALUES(expected,'cba-native-first-platform-owner@example.invalid','Synthetic first platform owner',
 'admin','platform_owner','active',false);
 RETURN true;
END; $fixture$;
REVOKE ALL ON FUNCTION pg_temp.cba_native_first_owner(uuid) FROM PUBLIC,anon,authenticated,service_role;
DO $proof$
DECLARE expected uuid; other uuid:=gen_random_uuid();
BEGIN
 SELECT subject INTO STRICT expected FROM pg_temp.cba_native_owner_identity;
 IF other=expected THEN RAISE EXCEPTION 'CB_A_NATIVE_OWNER_UUID_COLLISION'; END IF;
 BEGIN
  PERFORM pg_temp.cba_native_first_owner(other);
  RAISE EXCEPTION 'CB_A_NATIVE_OWNER_OTHER_UNEXPECTED';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM<>'CB_A_NATIVE_OWNER_OTHER_SUBJECT' THEN RAISE; END IF;
 END;
 IF EXISTS(SELECT FROM public.users) THEN RAISE EXCEPTION 'CB_A_NATIVE_OWNER_OTHER_MUTATED'; END IF;
 IF NOT pg_temp.cba_native_first_owner(expected) THEN RAISE EXCEPTION 'CB_A_NATIVE_OWNER_INSERT_RESULT'; END IF;
 BEGIN
  PERFORM pg_temp.cba_native_first_owner(expected);
  RAISE EXCEPTION 'CB_A_NATIVE_OWNER_REPLAY_UNEXPECTED';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM<>'CB_A_NATIVE_OWNER_NOT_EMPTY' THEN RAISE; END IF;
 END;
 IF (SELECT count(*) FROM public.users)<>1 OR NOT EXISTS(
 SELECT FROM public.users WHERE auth_user_id=expected AND email='cba-native-first-platform-owner@example.invalid'
 AND role='admin' AND platform_role='platform_owner' AND account_status='active' AND must_change_password=false)
 THEN RAISE EXCEPTION 'CB_A_NATIVE_OWNER_LINKAGE_MISMATCH'; END IF;
END; $proof$;
DROP FUNCTION pg_temp.cba_native_first_owner(uuid);
COMMIT;
SELECT 'CB_A_NATIVE_OWNER_FIXTURE_COMMITTED';
