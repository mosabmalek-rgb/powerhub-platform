-- Disposable candidate: align both reading writers on the scoped parent row.
-- Keep cycle validation and trigger binding unchanged. The old numeric key
-- preceded that row only for direct writes and inverted the RPC lock order.
BEGIN;
DO $reading_cycle_lock$
DECLARE
  guard oid := to_regprocedure('public.powerhub_enforce_single_reading_per_cycle()');
  writer oid := to_regprocedure('public.powerhub_create_reading(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric,text,text,text,text,boolean,boolean,boolean)');
  old_anchor constant text := $old$  -- Match the existing reading-creation RPC lock so all writer paths serialize
  -- on the same subscriber before checking the cycle window.
  perform pg_advisory_xact_lock(new.subscriber_id);
$old$;
  retained_anchor constant text := $keep$  from public.subscribers s
  where s.id = new.subscriber_id
    and s.tenant_id = new.tenant_id
  for update;
$keep$;
  before_def text;
  after_def text;
  writer_def text;
  before_metadata jsonb;
  before_trigger text;
BEGIN
  IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
    OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
    OR pg_is_in_recovery() THEN RAISE EXCEPTION 'CB_A_READING_CYCLE_LOCK_DISPOSABLE_ONLY'; END IF;
  SELECT pg_get_functiondef(p.oid),to_jsonb(p)-'prosrc'
    INTO STRICT before_def,before_metadata FROM pg_catalog.pg_proc p WHERE p.oid=guard;
  SELECT pg_get_triggerdef(t.oid) INTO STRICT before_trigger
    FROM pg_catalog.pg_trigger t WHERE t.tgrelid='public.meter_readings'::regclass
      AND t.tgfoid=guard AND NOT t.tgisinternal AND t.tgenabled='O'
      AND t.tgname='powerhub_enforce_single_reading_per_cycle';
  SELECT lower(pg_get_functiondef(writer)) INTO writer_def;
  IF (length(before_def)-length(replace(before_def,old_anchor,'')))/length(old_anchor)<>1
    OR strpos(before_def,retained_anchor)<=strpos(before_def,old_anchor)
    OR strpos(before_def,'READING_ALREADY_EXISTS_IN_CYCLE')<=strpos(before_def,retained_anchor)
    OR writer_def IS NULL OR strpos(writer_def,'pg_advisory_')>0
    OR strpos(writer_def,'from public.subscribers')=0
    OR strpos(writer_def,'for update;')<=strpos(writer_def,'from public.subscribers')
    OR strpos(writer_def,'insert into public.meter_readings')<=strpos(writer_def,'for update;') THEN
    RAISE EXCEPTION 'CB_A_READING_CYCLE_LOCK_SOURCE_DRIFT';
  END IF;
  after_def:=replace(before_def,old_anchor,'  -- The scoped subscriber row is shared with the reading-creation RPC.'||chr(10));
  EXECUTE after_def;
  IF pg_get_functiondef(guard) IS DISTINCT FROM after_def
    OR (SELECT to_jsonb(p)-'prosrc' FROM pg_catalog.pg_proc p WHERE p.oid=guard) IS DISTINCT FROM before_metadata
    OR (SELECT pg_get_triggerdef(t.oid) FROM pg_catalog.pg_trigger t
      WHERE t.tgrelid='public.meter_readings'::regclass AND t.tgfoid=guard
        AND t.tgenabled='O' AND t.tgname='powerhub_enforce_single_reading_per_cycle') IS DISTINCT FROM before_trigger
  THEN RAISE EXCEPTION 'CB_A_READING_CYCLE_LOCK_METADATA_DRIFT'; END IF;
END $reading_cycle_lock$;
COMMIT;
