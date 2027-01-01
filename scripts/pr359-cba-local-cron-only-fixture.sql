-- Test-only SQL, dedicated network-none local container and empty database.
-- No hosted data, callback, provider, pg_net, business schema or real scheduler.
BEGIN;
DO $guard$
BEGIN
  IF current_database()<>'ph_cron_timing_fixture'
    OR current_user<>'postgres' OR session_user<>'postgres'
    OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
    OR current_setting('shared_preload_libraries')<>'pg_cron'
    OR current_setting('listen_addresses')<>''
    OR current_setting('cron.database_name')<>'ph_cron_timing_fixture'
    OR current_setting('cron.use_background_workers')<>'on'
    OR current_setting('TimeZone')<>'UTC' OR current_setting('cron.timezone')<>'UTC'
    OR current_setting('cron.log_run')<>'on' OR current_setting('cron.launch_active_jobs')<>'on'
    OR EXISTS(SELECT FROM pg_stat_activity WHERE lower(backend_type) LIKE '%pg_net%' OR lower(backend_type) LIKE '%net worker%')
    OR EXISTS(SELECT FROM pg_tables WHERE schemaname NOT IN('pg_catalog','information_schema'))
    OR EXISTS(SELECT FROM pg_extension WHERE extname<>'plpgsql')
    OR NOT EXISTS(SELECT FROM pg_available_extensions WHERE name='pg_cron')
  THEN RAISE EXCEPTION 'CBA_CRON_DISPOSABLE_ONLY'; END IF;
END
$guard$;
CREATE EXTENSION pg_cron;
CREATE SCHEMA ph_cron_fixture AUTHORIZATION postgres;
REVOKE ALL ON SCHEMA ph_cron_fixture FROM PUBLIC;
CREATE TABLE ph_cron_fixture.due_intent(
  intent_id integer PRIMARY KEY CHECK(intent_id BETWEEN 1 AND 20),
  due_at timestamptz NOT NULL
);
CREATE TABLE ph_cron_fixture.receipt(
  intent_id integer PRIMARY KEY REFERENCES ph_cron_fixture.due_intent(intent_id),
  source text NOT NULL CHECK(source IN ('native_cron','manual_external_like')),
  synthetic_only boolean NOT NULL DEFAULT true CHECK(synthetic_only)
);
CREATE TABLE ph_cron_fixture.audit(
  audit_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  source text NOT NULL CHECK(source IN ('native_cron','manual_external_like')),
  selected_count integer NOT NULL CHECK(selected_count BETWEEN 0 AND 2),
  observed_at timestamptz NOT NULL
);
ALTER TABLE ph_cron_fixture.due_intent ENABLE ROW LEVEL SECURITY;
ALTER TABLE ph_cron_fixture.receipt ENABLE ROW LEVEL SECURITY;
ALTER TABLE ph_cron_fixture.audit ENABLE ROW LEVEL SECURITY;

CREATE FUNCTION ph_cron_fixture.scan_due(p_source text)
RETURNS integer LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,pg_temp AS $scan$
DECLARE processed integer;
BEGIN
  IF current_database()<>'ph_cron_timing_fixture'
    OR current_user<>'postgres' OR session_user<>'postgres'
    OR inet_server_addr() IS NOT NULL
    OR current_setting('listen_addresses')<>''
    OR p_source IS NULL OR p_source NOT IN ('native_cron','manual_external_like')
  THEN RAISE EXCEPTION 'CBA_CRON_DISPOSABLE_ONLY'; END IF;
  -- Synthetic late wake = fresh bounded scan; never replay elapsed minute slots.
  -- Serialize ordinary fixture scan transactions; shared receipt identity survives restart.
  PERFORM pg_advisory_xact_lock(1448743929,1);
  WITH candidates AS (
    SELECT d.intent_id FROM ph_cron_fixture.due_intent d
    WHERE d.due_at<=statement_timestamp() AND NOT EXISTS(
      SELECT FROM ph_cron_fixture.receipt r WHERE r.intent_id=d.intent_id)
    ORDER BY d.due_at,d.intent_id LIMIT 2
  )
  INSERT INTO ph_cron_fixture.receipt(intent_id,source) SELECT intent_id,p_source FROM candidates
  ON CONFLICT(intent_id) DO NOTHING;
  GET DIAGNOSTICS processed=ROW_COUNT;
  INSERT INTO ph_cron_fixture.audit(source,selected_count,observed_at) VALUES(p_source,processed,statement_timestamp());
  RETURN processed;
END
$scan$;
REVOKE ALL ON ALL TABLES IN SCHEMA ph_cron_fixture FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA ph_cron_fixture FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA ph_cron_fixture FROM PUBLIC;
COMMIT;
