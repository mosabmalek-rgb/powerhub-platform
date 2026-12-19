-- Runs inside a rollback-only transaction in the guarded restored-clone race harness.
CREATE FUNCTION cba_offline_issuer_race.reserve_for_live_device(
 p_user uuid, p_device uuid, p_issued timestamptz, p_until timestamptz
)
RETURNS TABLE(user_id uuid, device_id uuid, reserved_until timestamptz)
LANGUAGE plpgsql SET search_path TO pg_catalog AS $body$
DECLARE
 live public.powerhub_user_device_locks%ROWTYPE;
 observed_at timestamptz;
BEGIN
 IF p_user IS NULL OR p_device IS NULL OR p_issued IS NULL OR p_until IS NULL
    OR NOT isfinite(p_issued) OR NOT isfinite(p_until)
    OR p_until <= p_issued OR p_until - p_issued > interval '48 hours' THEN RETURN; END IF;
 -- Match the existing device claim's row-first lock order. Never refresh,
 -- replace, or acquire the online lease as a side effect of issuing a grant.
 SELECT d.* INTO live FROM public.powerhub_user_device_locks d
 WHERE d.user_id=p_user FOR UPDATE;
 IF NOT FOUND THEN RETURN; END IF;
 observed_at := clock_timestamp();
 IF p_issued > observed_at OR p_until <= observed_at OR live.device_id <> p_device
    OR NOT isfinite(live.locked_until) OR live.locked_until <= observed_at
    OR NOT isfinite(live.last_seen_at) OR live.last_seen_at > observed_at
    OR live.last_seen_at <= observed_at - interval '15 minutes' THEN RETURN; END IF;
 IF NOT cba_offline_issuer_race.cba_offline_reserve(p_user,p_device,observed_at,p_until)
 THEN RETURN; END IF;
 RETURN QUERY SELECT f.user_id,f.device_id,f.reserved_until
 FROM cba_offline_issuer_race.cba_offline_issuer_fence f WHERE f.user_id=p_user;
END
$body$;
REVOKE ALL ON FUNCTION cba_offline_issuer_race.reserve_for_live_device(uuid,uuid,timestamptz,timestamptz) FROM PUBLIC, anon, authenticated;
DO $checks$
DECLARE
 u constant uuid := '33333333-3333-4333-8333-333333333333';
 a constant uuid := 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
 b constant uuid := 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
 t constant timestamptz := date_trunc('second',clock_timestamp());
 due constant timestamptz := t + interval '48 hours';
 original jsonb;
BEGIN
 INSERT INTO auth.users(id,email,aud,role) VALUES (u,'cba-device-fence@example.invalid','authenticated','authenticated');
 IF EXISTS(SELECT FROM cba_offline_issuer_race.reserve_for_live_device(u,a,t,due))
 THEN RAISE EXCEPTION 'CB_A_OFFLINE_DEVICE_ABSENT_ACCEPTED'; END IF;

 INSERT INTO public.powerhub_user_device_locks(user_id,device_id,locked_until,last_seen_at)
 VALUES (u,a,t+interval '1 hour',t-interval '16 minutes');
 IF EXISTS(SELECT FROM cba_offline_issuer_race.reserve_for_live_device(u,a,t,due))
 THEN RAISE EXCEPTION 'CB_A_OFFLINE_DEVICE_STALE_ACCEPTED'; END IF;
 UPDATE public.powerhub_user_device_locks SET last_seen_at=t,locked_until=t-interval '1 second' WHERE user_id=u;
 IF EXISTS(SELECT FROM cba_offline_issuer_race.reserve_for_live_device(u,a,t,due))
 THEN RAISE EXCEPTION 'CB_A_OFFLINE_DEVICE_EXPIRED_ACCEPTED'; END IF;
 UPDATE public.powerhub_user_device_locks SET locked_until=t+interval '1 hour' WHERE user_id=u;
 IF EXISTS(SELECT FROM cba_offline_issuer_race.reserve_for_live_device(u,b,t,due))
 OR EXISTS(SELECT FROM cba_offline_issuer_race.cba_offline_issuer_fence WHERE user_id=u)
 THEN RAISE EXCEPTION 'CB_A_OFFLINE_DEVICE_WRONG_LEASE_ACCEPTED'; END IF;

 SELECT to_jsonb(d) INTO original FROM public.powerhub_user_device_locks d WHERE d.user_id=u;
 IF NOT EXISTS(SELECT FROM cba_offline_issuer_race.reserve_for_live_device(u,a,t,due)
               WHERE user_id=u AND device_id=a AND reserved_until=due)
 OR (SELECT to_jsonb(d) FROM public.powerhub_user_device_locks d WHERE d.user_id=u) IS DISTINCT FROM original
 THEN RAISE EXCEPTION 'CB_A_OFFLINE_DEVICE_ACTIVE_NOT_RESERVED_WITHOUT_MUTATION'; END IF;
 UPDATE public.powerhub_user_device_locks SET device_id=b WHERE user_id=u;
 IF EXISTS(SELECT FROM cba_offline_issuer_race.reserve_for_live_device(u,b,t,due))
 OR EXISTS(SELECT FROM cba_offline_issuer_race.reserve_for_live_device(u,a,t,due))
 OR NOT EXISTS(SELECT FROM cba_offline_issuer_race.cba_offline_issuer_fence
               WHERE user_id=u AND device_id=a AND reserved_until=due)
 THEN RAISE EXCEPTION 'CB_A_OFFLINE_DEVICE_HANDOVER_CHANGED_HOLD'; END IF;
END
$checks$;
