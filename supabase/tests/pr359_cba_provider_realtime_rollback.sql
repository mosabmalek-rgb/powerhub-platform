-- Local-only semantic check. No provider DDL/grants or committed broadcast.
BEGIN;
DO $probe$
DECLARE probe_topic constant text:='cba-provider-rollback-probe-20261217';
 supplied_id constant text:='cba-supplied-id'; n integer;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR pg_is_in_recovery() THEN RAISE EXCEPTION 'CB_A_REALTIME_DISPOSABLE_ONLY'; END IF;
 IF EXISTS(SELECT 1 FROM realtime.messages m WHERE m.topic=probe_topic) THEN RAISE EXCEPTION 'CB_A_REALTIME_PROBE_COLLISION'; END IF;
 PERFORM realtime.send(jsonb_build_object('probe',1),'cba-probe-generated',probe_topic,true);
 PERFORM realtime.send(jsonb_build_object('probe',2,'id',supplied_id),'cba-probe-supplied',probe_topic,true);
 SELECT count(*) INTO n FROM realtime.messages m WHERE m.topic=probe_topic AND m.private=true AND m.extension='broadcast';
 IF n<>2 OR NOT EXISTS(SELECT 1 FROM realtime.messages m WHERE m.topic=probe_topic AND m.event='cba-probe-generated'
  AND m.payload->>'probe'='1' AND m.payload->>'id'=m.id::text)
 OR NOT EXISTS(SELECT 1 FROM realtime.messages m WHERE m.topic=probe_topic AND m.event='cba-probe-supplied'
  AND m.payload->>'probe'='2' AND m.payload->>'id'=supplied_id)
 THEN RAISE EXCEPTION 'CB_A_REALTIME_PROVIDER_PAYLOAD_CONTRACT'; END IF;
END $probe$;
ROLLBACK;
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
DO $verify$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR EXISTS(SELECT 1 FROM realtime.messages m WHERE m.topic='cba-provider-rollback-probe-20261217') THEN
  RAISE EXCEPTION 'CB_A_REALTIME_ROLLBACK_BOUNDARY'; END IF;
END $verify$;
SELECT jsonb_build_object('format','powerhub-cba-local-realtime-rollback-v1','generatedPayloadIdMatched',true,
 'suppliedPayloadIdPreserved',true,'privateBroadcastRowsObserved',2,'committedProbeRows',0,'hostedInvoked',false)::text;
COMMIT;
