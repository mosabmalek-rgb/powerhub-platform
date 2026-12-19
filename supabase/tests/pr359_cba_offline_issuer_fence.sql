-- Disposable proof only. This creates no persistent object or online path.
BEGIN;
DO $guard$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR pg_is_in_recovery() THEN RAISE EXCEPTION 'CB_A_OFFLINE_FENCE_DISPOSABLE_ONLY'; END IF;
END $guard$;
CREATE TEMP TABLE cba_offline_issuer_fence (
 user_id uuid PRIMARY KEY,
 device_id uuid NOT NULL,
 reserved_until timestamptz NOT NULL
) ON COMMIT DROP;
-- The server would supply the already-derived signed expiry. Neither branch
-- selection, reconnect, nor a shorter reissue may release the previous hold.
CREATE FUNCTION pg_temp.cba_offline_reserve(p_user uuid,p_device uuid,p_now timestamptz,p_until timestamptz)
RETURNS boolean LANGUAGE sql SET search_path TO pg_catalog,pg_temp AS $reserve$
 WITH won AS (
  INSERT INTO pg_temp.cba_offline_issuer_fence AS fence(user_id,device_id,reserved_until)
  SELECT p_user,p_device,p_until
  WHERE p_user IS NOT NULL AND p_device IS NOT NULL
    AND CASE WHEN isfinite(p_now) AND isfinite(p_until)
        THEN p_until > p_now AND p_until-p_now <= interval '48 hours'
        ELSE false END
  ON CONFLICT (user_id) DO UPDATE
  SET device_id=excluded.device_id,reserved_until=greatest(fence.reserved_until,excluded.reserved_until)
  WHERE fence.device_id=excluded.device_id OR fence.reserved_until<=p_now
  RETURNING 1
 )
 SELECT EXISTS(SELECT 1 FROM won)
$reserve$;
DO $checks$
DECLARE
 u constant uuid := '11111111-1111-4111-8111-111111111111';
 v constant uuid := '22222222-2222-4222-8222-222222222222';
 a constant uuid := 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
 b constant uuid := 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
 t constant timestamptz := '2030-01-01 00:00:00Z';
 due constant timestamptz := t + interval '48 hours';
BEGIN
 IF NOT pg_temp.cba_offline_reserve(u,a,t,due) THEN RAISE EXCEPTION 'CB_A_OFFLINE_FENCE_INIT'; END IF;
 IF NOT pg_temp.cba_offline_reserve(u,a,t,due) THEN RAISE EXCEPTION 'CB_A_OFFLINE_FENCE_REPLAY'; END IF;
 IF NOT pg_temp.cba_offline_reserve(u,a,t+interval '1 hour',t+interval '2 hours') THEN RAISE EXCEPTION 'CB_A_OFFLINE_FENCE_REISSUE'; END IF;
 IF (SELECT reserved_until FROM pg_temp.cba_offline_issuer_fence WHERE user_id=u) IS DISTINCT FROM due THEN RAISE EXCEPTION 'CB_A_OFFLINE_FENCE_SHORTENED'; END IF;
 IF pg_temp.cba_offline_reserve(u,b,t+interval '16 minutes',due) THEN RAISE EXCEPTION 'CB_A_OFFLINE_FENCE_STALE_TAKEOVER'; END IF;
 IF pg_temp.cba_offline_reserve(u,b,due-interval '1 microsecond',due+interval '2 hours') THEN RAISE EXCEPTION 'CB_A_OFFLINE_FENCE_BEFORE_EXPIRY'; END IF;
 IF (SELECT device_id FROM pg_temp.cba_offline_issuer_fence WHERE user_id=u) IS DISTINCT FROM a THEN RAISE EXCEPTION 'CB_A_OFFLINE_FENCE_HOLD_CHANGED'; END IF;
 IF NOT pg_temp.cba_offline_reserve(v,b,t,due) THEN RAISE EXCEPTION 'CB_A_OFFLINE_FENCE_INDEPENDENT_USER'; END IF;
 IF pg_temp.cba_offline_reserve(u,b,t,due+interval '1 microsecond') THEN RAISE EXCEPTION 'CB_A_OFFLINE_FENCE_TOO_LONG'; END IF;
 IF pg_temp.cba_offline_reserve(u,b,due,due) THEN RAISE EXCEPTION 'CB_A_OFFLINE_FENCE_ZERO_WINDOW'; END IF;
 IF pg_temp.cba_offline_reserve(u,b,due,'infinity'::timestamptz) THEN RAISE EXCEPTION 'CB_A_OFFLINE_FENCE_INFINITY'; END IF;
 IF pg_temp.cba_offline_reserve(NULL,b,t,due) THEN RAISE EXCEPTION 'CB_A_OFFLINE_FENCE_NULL_USER'; END IF;
 IF pg_temp.cba_offline_reserve(u,NULL,t,due) THEN RAISE EXCEPTION 'CB_A_OFFLINE_FENCE_NULL_DEVICE'; END IF;
 IF pg_temp.cba_offline_reserve(u,b,NULL,due) THEN RAISE EXCEPTION 'CB_A_OFFLINE_FENCE_NULL_CLOCK'; END IF;
 IF pg_temp.cba_offline_reserve(u,b,t,NULL) THEN RAISE EXCEPTION 'CB_A_OFFLINE_FENCE_NULL_EXPIRY'; END IF;
 IF NOT pg_temp.cba_offline_reserve(u,b,due,due+interval '2 hours') THEN RAISE EXCEPTION 'CB_A_OFFLINE_FENCE_EXACT_TAKEOVER'; END IF;
 IF pg_temp.cba_offline_reserve(u,a,due,due+interval '1 hour') THEN RAISE EXCEPTION 'CB_A_OFFLINE_FENCE_PRIOR_DEVICE'; END IF;
 IF (SELECT device_id FROM pg_temp.cba_offline_issuer_fence WHERE user_id=u) IS DISTINCT FROM b THEN RAISE EXCEPTION 'CB_A_OFFLINE_FENCE_NEW_HOLD'; END IF;
END $checks$;
ROLLBACK;
DO $verify$
BEGIN
 IF to_regclass('pg_temp.cba_offline_issuer_fence') IS NOT NULL
 OR to_regprocedure('pg_temp.cba_offline_reserve(uuid,uuid,timestamptz,timestamptz)') IS NOT NULL
 THEN RAISE EXCEPTION 'CB_A_OFFLINE_FENCE_ROLLBACK'; END IF;
END $verify$;
SELECT jsonb_build_object('format','powerhub-cba-local-offline-issuer-fence-v1',
 'sameDeviceNonShortening',true,'secondDeviceDeniedBeforeExpiry',true,
 'takeoverAtExactExpiry',true,'independentUsers',true,'invalidWindowsDenied',true,
 'rolledBack',true,'concurrentSessionsTested',false,'runtimeIssuanceEnabled',false)::text;
