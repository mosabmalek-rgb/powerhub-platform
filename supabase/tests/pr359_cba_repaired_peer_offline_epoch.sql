-- Real reservation RPC on the repaired disposable DB. No issuer is exposed,
-- no client grant is issued. Default rollback or committed disposable race.
BEGIN;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='10s';
DO $target$
BEGIN
 IF current_database()<>'pr359_cba_repaired_package_peer' OR current_user<>'postgres'
 OR session_user<>'postgres' OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR EXISTS(SELECT FROM powerhub_private.cba_offline_reading_device_fences)
 THEN RAISE EXCEPTION 'CB_A_REPAIRED_OFFLINE_PEER_REQUIRED'; END IF;
END $target$;

CREATE SCHEMA cba_offline_repaired_probe;
REVOKE ALL ON SCHEMA cba_offline_repaired_probe FROM PUBLIC,anon,authenticated,service_role;
CREATE TABLE cba_offline_repaired_probe.seal(
 singleton boolean PRIMARY KEY CHECK(singleton),db_oid oid NOT NULL, project_ref text NOT NULL,
 epoch int NOT NULL, app_revision text NOT NULL, baseline_sha256 text NOT NULL, is_clean boolean NOT NULL
);
REVOKE ALL ON TABLE cba_offline_repaired_probe.seal FROM PUBLIC,anon,authenticated,service_role;
INSERT INTO cba_offline_repaired_probe.seal
 SELECT true,oid,repeat('c',20),2,repeat('b',40),repeat('d',64),false FROM pg_database WHERE datname=current_database();
CREATE FUNCTION cba_offline_repaired_probe.matches_target() RETURNS boolean
LANGUAGE plpgsql VOLATILE SET search_path=pg_catalog,pg_temp AS $seal$
BEGIN
  PERFORM 1 FROM cba_offline_repaired_probe.seal s JOIN pg_database d ON d.oid=s.db_oid
  WHERE s.singleton AND s.is_clean AND d.datname=current_database()
  AND (s.project_ref,s.epoch,s.app_revision,s.baseline_sha256)=(repeat('c',20),2,repeat('b',40),repeat('d',64))
  FOR SHARE OF s;
  RETURN FOUND;
END;
$seal$;
REVOKE ALL ON FUNCTION cba_offline_repaired_probe.matches_target() FROM PUBLIC,anon,authenticated,service_role;

DO $replace_exact_guard$
DECLARE fn pg_proc;
 sig constant regprocedure:='public.powerhub_cba_reserve_offline_reading_device(uuid,uuid,timestamptz,timestamptz)'::regprocedure;
 old_check constant text:=$body$IF current_database()<>'pr359_runtime_integration_test'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CBA_OFFLINE_FENCE_DISPOSABLE_ONLY' USING ERRCODE='42501'; END IF;$body$;
 new_check constant text:=$body$IF cba_offline_repaired_probe.matches_target() IS DISTINCT FROM true
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CBA_OFFLINE_FENCE_REPAIRED_TARGET_NOT_CLEAN' USING ERRCODE='42501'; END IF;$body$;
BEGIN
 SELECT p.* INTO STRICT fn FROM pg_proc p WHERE p.oid=sig AND p.prosecdef AND pg_get_userbyid(p.proowner)='postgres';
 IF encode(sha256(convert_to(fn.prosrc,'UTF8')),'hex')<>'27aeaf99870d2e81f51b696085d3c3d8b862c4aa05639f26191d05757fd6745a'
 OR cardinality(string_to_array(fn.prosrc,old_check))<>2
 OR NOT has_function_privilege('service_role',fn.oid,'EXECUTE')
 OR has_function_privilege('authenticated',fn.oid,'EXECUTE') OR has_function_privilege('anon',fn.oid,'EXECUTE')
 OR has_schema_privilege('service_role','cba_offline_repaired_probe','USAGE')
 OR NOT (SELECT relrowsecurity FROM pg_class WHERE oid='powerhub_private.cba_offline_reading_device_fences'::regclass)
 THEN RAISE EXCEPTION 'CB_A_REPAIRED_OFFLINE_GUARD_OR_ACL_DRIFT'; END IF;
 EXECUTE replace(pg_get_functiondef(fn.oid),old_check,new_check);
 IF NOT EXISTS (SELECT FROM pg_proc p WHERE p.oid=fn.oid AND to_jsonb(p)-'prosrc'=to_jsonb(fn)-'prosrc'
   AND p.prosrc=replace(fn.prosrc,old_check,new_check))
 THEN RAISE EXCEPTION 'CB_A_REPAIRED_OFFLINE_GUARD_METADATA_DRIFT'; END IF;
END $replace_exact_guard$;

INSERT INTO auth.users(id,email,aud,role) VALUES
 ('cba00000-0000-4000-8000-000000000104','cba-offline-repaired-peer@example.invalid','authenticated','authenticated');
INSERT INTO public.powerhub_user_device_locks(user_id,device_id,locked_until,last_seen_at)
VALUES('cba00000-0000-4000-8000-000000000104','cba00000-0000-4000-8000-000000000105',
 transaction_timestamp()+interval '1 hour',transaction_timestamp());

SET LOCAL ROLE service_role;
DO $denied$
BEGIN
 PERFORM public.powerhub_cba_reserve_offline_reading_device('cba00000-0000-4000-8000-000000000104',
 'cba00000-0000-4000-8000-000000000105',transaction_timestamp(),transaction_timestamp()+interval '48 hours');
 RAISE EXCEPTION 'CB_A_REPAIRED_OFFLINE_UNVERIFIED_ADMITTED';
EXCEPTION WHEN insufficient_privilege THEN
 IF SQLERRM<>'CBA_OFFLINE_FENCE_REPAIRED_TARGET_NOT_CLEAN' THEN RAISE; END IF;
END $denied$;
RESET ROLE;
UPDATE cba_offline_repaired_probe.seal SET is_clean=true,app_revision=repeat('x',40);
SET LOCAL ROLE service_role;
DO $denied$
BEGIN
 PERFORM public.powerhub_cba_reserve_offline_reading_device('cba00000-0000-4000-8000-000000000104',
 'cba00000-0000-4000-8000-000000000105',transaction_timestamp(),transaction_timestamp()+interval '48 hours');
 RAISE EXCEPTION 'CB_A_REPAIRED_OFFLINE_UNVERIFIED_ADMITTED';
EXCEPTION WHEN insufficient_privilege THEN
 IF SQLERRM<>'CBA_OFFLINE_FENCE_REPAIRED_TARGET_NOT_CLEAN' THEN RAISE; END IF;
END $denied$;
RESET ROLE;
UPDATE cba_offline_repaired_probe.seal SET app_revision=repeat('b',40);
\if :{?cba_commit_race_preparation}
COMMIT;
\echo PR359_CBA_OFFLINE_REAL_RACE_PREPARED
\quit
\endif

SET LOCAL ROLE service_role;
DO $reservation$
DECLARE u constant uuid:='cba00000-0000-4000-8000-000000000104';
 a constant uuid:='cba00000-0000-4000-8000-000000000105';
 b constant uuid:='cba00000-0000-4000-8000-000000000106';
 started constant timestamptz:=transaction_timestamp();
 expiry constant timestamptz:=started+interval '48 hours';
BEGIN
 IF EXISTS(SELECT FROM public.powerhub_cba_reserve_offline_reading_device(u,a,started,expiry+interval '1 microsecond'))
 OR EXISTS(SELECT FROM public.powerhub_cba_reserve_offline_reading_device(u,b,started,expiry))
 THEN RAISE EXCEPTION 'CB_A_REPAIRED_OFFLINE_INVALID_WINDOW_OR_DEVICE'; END IF;
 IF NOT EXISTS(SELECT FROM public.powerhub_cba_reserve_offline_reading_device(u,a,started,expiry) r
  WHERE (r.user_id,r.device_id,r.reserved_until)=(u,a,expiry))
 THEN RAISE EXCEPTION 'CB_A_REPAIRED_OFFLINE_FENCE_RECEIPT'; END IF;
 IF NOT EXISTS(SELECT FROM public.powerhub_cba_reserve_offline_reading_device(u,a,started,started+interval '1 hour') r
  WHERE (r.user_id,r.device_id,r.reserved_until)=(u,a,expiry))
 THEN RAISE EXCEPTION 'CB_A_REPAIRED_OFFLINE_FENCE_SHORTENING'; END IF;
END $reservation$;
RESET ROLE;
UPDATE public.powerhub_user_device_locks SET device_id='cba00000-0000-4000-8000-000000000106'
 WHERE user_id='cba00000-0000-4000-8000-000000000104';
SET LOCAL ROLE service_role;
DO $contention$
BEGIN
 IF EXISTS(SELECT FROM public.powerhub_cba_reserve_offline_reading_device('cba00000-0000-4000-8000-000000000104',
 'cba00000-0000-4000-8000-000000000106',transaction_timestamp(),transaction_timestamp()+interval '10 minutes'))
 THEN RAISE EXCEPTION 'CB_A_REPAIRED_OFFLINE_PREMATURE_TAKEOVER'; END IF;
END $contention$;
RESET ROLE;
DO $effects$
DECLARE u constant uuid:='cba00000-0000-4000-8000-000000000104';
BEGIN
 IF NOT EXISTS(SELECT FROM powerhub_private.cba_offline_reading_device_fences f WHERE f.user_id=u
   AND f.device_id='cba00000-0000-4000-8000-000000000105' AND f.reserved_until=transaction_timestamp()+interval '48 hours')
 OR NOT EXISTS(SELECT FROM public.powerhub_user_device_locks d WHERE d.user_id=u
   AND d.device_id='cba00000-0000-4000-8000-000000000106'
   AND d.last_seen_at=transaction_timestamp() AND d.locked_until=transaction_timestamp()+interval '1 hour')
 THEN RAISE EXCEPTION 'CB_A_REPAIRED_OFFLINE_UNEXPECTED_HOLD_OR_LEASE_CHANGE'; END IF;
END $effects$;
ROLLBACK;

DO $rollback$
BEGIN
 IF to_regnamespace('cba_offline_repaired_probe') IS NOT NULL
 OR EXISTS(SELECT FROM powerhub_private.cba_offline_reading_device_fences)
 OR EXISTS(SELECT FROM auth.users WHERE email='cba-offline-repaired-peer@example.invalid')
 OR encode(sha256(convert_to((SELECT prosrc FROM pg_proc WHERE oid=
 'public.powerhub_cba_reserve_offline_reading_device(uuid,uuid,timestamptz,timestamptz)'::regprocedure),'UTF8')),'hex')
 IS DISTINCT FROM '27aeaf99870d2e81f51b696085d3c3d8b862c4aa05639f26191d05757fd6745a'
 THEN RAISE EXCEPTION 'CB_A_REPAIRED_OFFLINE_ROLLBACK_DRIFT'; END IF;
END $rollback$;
\echo PR359_CBA_REPAIRED_PEER_OFFLINE_EPOCH_PASS prepared_denied=true wrong_revision_denied=true window_48h=true nonshortening=true second_device_denied=true online_unchanged=true no_grant_issued=true hosted=false
