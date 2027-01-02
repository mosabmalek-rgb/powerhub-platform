\set ON_ERROR_STOP on
-- Read-only prospective bounded input check against existing ordinary source
-- fixture. Not a scheduler, RPC, migration, or repaired/hosted acceptance.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
DO $bounded$
DECLARE
  v_plan bigint; v_generator bigint; v_tenant bigint:=10; v_site bigint:=100;
  v_due numeric; v_prior_hours numeric; v_cap integer;
  v_raw_count bigint; v_effective_count bigint; v_hours numeric; v_complete boolean;
BEGIN
  IF current_database()<>'maintenance_phase_c_test'
    OR current_user<>'postgres' OR session_user<>current_user
    OR current_setting('transaction_read_only')<>'on' OR pg_is_in_recovery()
  THEN RAISE EXCEPTION 'CBA_MAINTENANCE_SOURCE_DISPOSABLE_READ_ONLY'; END IF;
  SELECT p.id,p.generator_id,p.next_due_operating_hours,g.operating_hours
    INTO STRICT v_plan,v_generator,v_due,v_prior_hours
    FROM public.generator_maintenance_preventive_plans p
    JOIN public.generators g ON g.tenant_id=p.tenant_id AND g.site_id=p.site_id AND g.id=p.generator_id
    WHERE p.tenant_id=v_tenant AND p.site_id=v_site AND p.is_active
      AND p.plan_code='MAINT-C-CORR-PLAN-01' AND p.next_due_at IS NULL;
  IF v_generator<>30000 OR v_due IS DISTINCT FROM 99::numeric
    OR NOT EXISTS(SELECT 1 FROM public.generator_maintenance_alert_events a
      WHERE a.tenant_id=v_tenant AND a.site_id=v_site AND a.plan_id=v_plan
        AND a.alert_type='due_soon' AND a.observed_operating_hours=98)
  THEN RAISE EXCEPTION 'CBA_MAINTENANCE_SOURCE_FIXTURE_UNVERIFIED'; END IF;

  -- The existing evaluator uses maximum uncorrected history, never the
  -- maximum of a truncated prefix. Limit raw history with one-row lookahead
  -- and explicitly withhold an estimate under saturation. This establishes
  -- logical inputs exposed, NOT physical scan/correction lookup cost.
  FOREACH v_cap IN ARRAY ARRAY[1,2] LOOP
    WITH raw AS MATERIALIZED (
      SELECT r.id,r.tenant_id,r.reading_value
        FROM public.generator_fuel_readings r
        WHERE r.tenant_id=v_tenant AND r.site_id=v_site AND r.generator_id=v_generator
          AND r.reading_type='operating_hours'
        ORDER BY r.id LIMIT v_cap+1
    ), raw_size AS MATERIALIZED (
      SELECT count(*) AS n FROM raw
    ), active AS MATERIALIZED (
      SELECT r.* FROM raw r CROSS JOIN raw_size z
        WHERE z.n<=v_cap AND NOT EXISTS(
          SELECT 1 FROM public.generator_fuel_readings c
          WHERE c.tenant_id=r.tenant_id AND c.corrects_reading_id=r.id)
    )
    SELECT z.n,z.n<=v_cap,CASE WHEN z.n<=v_cap THEN count(a.id) END,
      CASE WHEN z.n<=v_cap THEN greatest(coalesce(v_prior_hours,0),coalesce(max(a.reading_value),0)) END
      INTO v_raw_count,v_complete,v_effective_count,v_hours
      FROM raw_size z LEFT JOIN active a ON true GROUP BY z.n;
    IF v_raw_count<>2 OR (v_cap=1 AND (v_complete OR v_hours IS NOT NULL OR v_effective_count IS NOT NULL))
      OR (v_cap=2 AND (NOT v_complete OR v_hours IS DISTINCT FROM 98::numeric OR v_effective_count IS DISTINCT FROM 1::bigint))
    THEN RAISE EXCEPTION 'CBA_MAINTENANCE_CORRECTED_HISTORY_BOUND_FAILED'; END IF;
  END LOOP;
  -- Existing stored ordinary evaluator result was observed, not invoked.
  RAISE NOTICE 'PR359_CBA_MAINTENANCE_CORRECTED_HISTORY_READ_BOUND_PASS actual_fixture=true raw_rows=2 corrected_away=1 effective_hours=98 cap1_unknown=true cap2_complete=true ordinary_alert_consistent=true read_only=true physical_cost_verified=false global_plan_bound_verified=false durable_observation_verified=false activation_authorized=false release_authorized=false';
END
$bounded$;
-- Fuel uses two separately bounded raw streams. Never infer a low
-- level from only one truncated source or from an obsolete corrected point.
-- This is limited to the ordinary low-level alert source, not rate-report
-- completeness or skip-locked global setting discovery.
DO $fuel_bound$
DECLARE
  v_setting bigint; v_tank bigint; v_tenant bigint:=10; v_site bigint:=100; v_generator bigint:=10000;
  v_threshold numeric; v_expected_key text; v_expected_value numeric; v_cap integer;
  v_readings bigint; v_fills bigint; v_complete boolean; v_key text; v_value numeric;
BEGIN
  IF current_database()<>'maintenance_phase_c_test'
    OR current_user<>'postgres' OR session_user<>current_user
    OR current_setting('transaction_read_only')<>'on' OR pg_is_in_recovery()
  THEN RAISE EXCEPTION 'CBA_FUEL_SOURCE_DISPOSABLE_READ_ONLY'; END IF;
  SELECT s.id,s.tank_warehouse_id,s.low_level_threshold_liters
    INTO STRICT v_setting,v_tank,v_threshold
    FROM public.generator_fuel_alert_settings s
    JOIN public.inventory_warehouses w ON w.tenant_id=s.tenant_id AND w.site_id=s.site_id AND w.id=s.tank_warehouse_id
    WHERE s.tenant_id=v_tenant AND s.site_id=v_site AND s.generator_id=v_generator
      AND s.is_enabled AND w.code='GEN-10000-TANK-B';
  SELECT d.signal_key,d.measured_value INTO STRICT v_expected_key,v_expected_value
    FROM public.powerhub_fuel_alert_dispatches d
    JOIN public.powerhub_fuel_alert_states st ON st.tenant_id=d.tenant_id AND st.site_id=d.site_id
      AND st.setting_id=d.setting_id AND st.alert_type=d.alert_type AND st.episode_no=d.episode_no
    WHERE d.tenant_id=v_tenant AND d.site_id=v_site AND d.setting_id=v_setting
      AND d.alert_type='low_fuel_level' AND d.episode_no=2 AND st.is_active
      AND st.last_signal_key=d.signal_key;
  IF v_threshold IS DISTINCT FROM 11::numeric OR v_expected_value IS DISTINCT FROM 8::numeric
    OR v_expected_key IS NULL THEN RAISE EXCEPTION 'CBA_FUEL_BOUND_FIXTURE_UNVERIFIED'; END IF;
  FOREACH v_cap IN ARRAY ARRAY[1,32] LOOP
    WITH raw_readings AS MATERIALIZED (
      SELECT r.id,r.tenant_id,r.recorded_at,r.reading_value
        FROM public.generator_fuel_readings r
        WHERE r.tenant_id=v_tenant AND r.site_id=v_site AND r.generator_id=v_generator
          AND r.reading_type='tank_level' AND r.tank_warehouse_id=v_tank
        ORDER BY r.id LIMIT v_cap+1
    ), raw_fills AS MATERIALIZED (
      SELECT e.id,e.occurred_at,e.level_after_liters
        FROM public.generator_fuel_events e
        WHERE e.tenant_id=v_tenant AND e.site_id=v_site AND e.generator_id=v_generator
          AND e.destination_warehouse_id=v_tank AND e.level_after_liters IS NOT NULL
        ORDER BY e.id LIMIT v_cap+1
    ), sizes AS MATERIALIZED (
      SELECT (SELECT count(*) FROM raw_readings) AS n_readings,(SELECT count(*) FROM raw_fills) AS n_fills
    ), points AS MATERIALIZED (
      SELECT 'reading:'||r.id::text AS point_key,r.reading_value AS point_value,r.recorded_at AS point_at,0 AS priority,r.id AS point_id
        FROM raw_readings r CROSS JOIN sizes z
        WHERE z.n_readings<=v_cap AND z.n_fills<=v_cap AND NOT EXISTS(
          SELECT 1 FROM public.generator_fuel_readings c
          WHERE c.tenant_id=r.tenant_id AND c.corrects_reading_id=r.id)
      UNION ALL
      SELECT 'fill:'||e.id::text,e.level_after_liters,e.occurred_at,1,e.id
        FROM raw_fills e CROSS JOIN sizes z WHERE z.n_readings<=v_cap AND z.n_fills<=v_cap
    )
    SELECT z.n_readings,z.n_fills,z.n_readings<=v_cap AND z.n_fills<=v_cap,p.point_key,p.point_value
      INTO v_readings,v_fills,v_complete,v_key,v_value
      FROM sizes z LEFT JOIN LATERAL (
        SELECT p.point_key,p.point_value FROM points p WHERE p.point_value IS NOT NULL
        ORDER BY p.point_at DESC,p.priority DESC,p.point_id DESC LIMIT 1
      ) p ON true;
    IF (v_cap=1 AND (v_complete OR v_key IS NOT NULL OR v_value IS NOT NULL))
      OR (v_cap=32 AND (NOT v_complete OR v_readings<2 OR v_fills<1
        OR v_key IS DISTINCT FROM v_expected_key OR v_value IS DISTINCT FROM v_expected_value))
    THEN RAISE EXCEPTION 'CBA_FUEL_LOW_LEVEL_INPUT_BOUND_FAILED'; END IF;
  END LOOP;
  RAISE NOTICE 'PR359_CBA_FUEL_LOW_LEVEL_READ_BOUND_PASS actual_fixture=true cap1_unknown=true cap32_complete=true ordinary_episode_consistent=true measured_liters=8 read_only=true physical_cost_verified=false rate_window_bound_verified=false global_settings_bound_verified=false durable_observation_verified=false activation_authorized=false release_authorized=false';
END
$fuel_bound$;
-- Prospective source discovery only. Within a single local snapshot,
-- walk bounded ordered pages of actual eligible plan/setting rows. The
-- independent complete set below is test-only, never an execution path.
-- No FOR UPDATE, SKIP LOCKED, claim, cursor persistence or evaluator call.
DO $plan_pages$
DECLARE
  v_family text; v_expected text[]; v_seen text[];
  v_prev_tenant bigint; v_prev_site bigint; v_prev_id bigint;
  v_row record; v_page_rows integer; v_pages integer;
  v_more boolean; v_page_size constant integer:=25;
BEGIN
  IF current_database()<>'maintenance_phase_c_test'
    OR current_user<>'postgres' OR session_user<>current_user
    OR current_setting('transaction_read_only')<>'on' OR pg_is_in_recovery()
  THEN RAISE EXCEPTION 'CBA_ALERT_PAGES_DISPOSABLE_READ_ONLY'; END IF;
  FOREACH v_family IN ARRAY ARRAY['maintenance','fuel'] LOOP
    WITH candidates AS (
      SELECT p.tenant_id,p.site_id,p.id
        FROM public.generator_maintenance_preventive_plans p
        WHERE v_family='maintenance' AND p.is_active
      UNION ALL
      SELECT s.tenant_id,s.site_id,s.id
        FROM public.generator_fuel_alert_settings s
        JOIN public.generators g ON g.tenant_id=s.tenant_id AND g.site_id=s.site_id AND g.id=s.generator_id
        JOIN public.inventory_warehouses w ON w.tenant_id=s.tenant_id AND w.site_id=s.site_id AND w.id=s.tank_warehouse_id
        WHERE v_family='fuel' AND s.is_enabled
          AND (s.low_level_threshold_liters IS NOT NULL OR s.abnormal_litres_per_hour_threshold IS NOT NULL)
    )
    SELECT coalesce(array_agg(format('%s:%s:%s',tenant_id,site_id,id) ORDER BY tenant_id,site_id,id),ARRAY[]::text[])
      INTO v_expected FROM candidates;
    -- The existing Delta fixture inserts 501 active plans then deletes one.
    -- Validate that saturation case explicitly rather than require a tiny source.
    IF (v_family='maintenance' AND (SELECT count(*) FROM public.generator_maintenance_preventive_plans p
          WHERE p.tenant_id=10 AND p.site_id=100 AND p.is_active AND p.plan_code LIKE 'DELTA-BOUND-PLAN-%')<>500)
       OR cardinality(v_expected)<(CASE WHEN v_family='maintenance' THEN 500 ELSE 1 END)
       OR cardinality(v_expected)>32*v_page_size
    THEN RAISE EXCEPTION 'CBA_ALERT_PAGES_FIXTURE_SCOPE_UNVERIFIED'; END IF;
    v_seen:=ARRAY[]::text[]; v_prev_tenant:=NULL; v_prev_site:=NULL; v_prev_id:=NULL; v_pages:=0;
    LOOP
      v_pages:=v_pages+1; v_page_rows:=0; v_more:=false;
      IF v_pages>32 THEN RAISE EXCEPTION 'CBA_ALERT_PAGES_TEST_BOUND'; END IF;
      FOR v_row IN
        WITH candidates AS (
          SELECT p.tenant_id,p.site_id,p.id
            FROM public.generator_maintenance_preventive_plans p
            WHERE v_family='maintenance' AND p.is_active
          UNION ALL
          SELECT s.tenant_id,s.site_id,s.id
            FROM public.generator_fuel_alert_settings s
            JOIN public.generators g ON g.tenant_id=s.tenant_id AND g.site_id=s.site_id AND g.id=s.generator_id
            JOIN public.inventory_warehouses w ON w.tenant_id=s.tenant_id AND w.site_id=s.site_id AND w.id=s.tank_warehouse_id
            WHERE v_family='fuel' AND s.is_enabled
              AND (s.low_level_threshold_liters IS NOT NULL OR s.abnormal_litres_per_hour_threshold IS NOT NULL)
        )
        SELECT c.tenant_id,c.site_id,c.id FROM candidates c
          WHERE v_prev_tenant IS NULL OR (c.tenant_id,c.site_id,c.id)>(v_prev_tenant,v_prev_site,v_prev_id)
          ORDER BY c.tenant_id,c.site_id,c.id LIMIT v_page_size+1
      LOOP
        v_page_rows:=v_page_rows+1;
        IF v_page_rows<=v_page_size THEN
          v_seen:=array_append(v_seen,format('%s:%s:%s',v_row.tenant_id,v_row.site_id,v_row.id));
          v_prev_tenant:=v_row.tenant_id; v_prev_site:=v_row.site_id; v_prev_id:=v_row.id;
        ELSE
          v_more:=true;
        END IF;
      END LOOP;
      IF v_page_rows=0 OR v_page_rows>v_page_size+1 THEN RAISE EXCEPTION 'CBA_ALERT_PAGES_CURSOR_BOUND'; END IF;
      EXIT WHEN NOT v_more;
    END LOOP;
    IF v_seen IS DISTINCT FROM v_expected OR v_pages<>(cardinality(v_expected)+v_page_size-1)/v_page_size
    THEN RAISE EXCEPTION 'CBA_ALERT_PAGES_SOURCE_ORDER_MISMATCH'; END IF;
  END LOOP;
  RAISE NOTICE 'PR359_CBA_ALERT_DISCOVERY_LOCAL_SNAPSHOT_PAGES_PASS actual_fixture=true families=2 page_size=25 lookahead=1 delta_active_plans=500 exact_same_snapshot_sets=true no_skipped_rows=true read_only=true concurrent_changes_verified=false lock_admission_verified=false physical_cost_verified=false durable_cursor_verified=false activation_authorized=false release_authorized=false';
END
$plan_pages$;
-- The rate evaluator needs the two latest uncorrected hour readings.
-- A complete-history bound would permanently defer large histories. A
-- bounded ordered prefix can establish the first two effective rows, but
-- must preserve UNKNOWN if further raw rows could change an incomplete pair.
-- Delta history here is synthetic (including future timestamps); this is
-- source ordering only, not a valid consumption window or alert decision.
DO $hour_pair$
DECLARE
  v_generator bigint; v_cap integer; v_raw_count bigint;
  v_effective_count bigint; v_reference bigint[]; v_pair bigint[];
  v_status text;
BEGIN
  IF current_database()<>'maintenance_phase_c_test'
    OR current_user<>'postgres' OR session_user<>current_user
    OR current_setting('transaction_read_only')<>'on' OR pg_is_in_recovery()
  THEN RAISE EXCEPTION 'CBA_FUEL_HOUR_PAIR_DISPOSABLE_READ_ONLY'; END IF;
  IF (SELECT count(*) FROM public.generator_fuel_readings r
        WHERE r.tenant_id=10 AND r.site_id=100 AND r.generator_id=10000
          AND r.reading_type='operating_hours' AND r.operation_key LIKE 'delta-bounded-reading-%')<>500
  THEN RAISE EXCEPTION 'CBA_FUEL_HOUR_PAIR_FIXTURE_UNVERIFIED'; END IF;
  FOREACH v_generator IN ARRAY ARRAY[10000::bigint,30000::bigint] LOOP
    -- Existing evaluator order, using the complete effective-query reference
    -- solely for verification, not as a bounded production path.
    SELECT coalesce(array_agg(q.id ORDER BY q.recorded_at DESC,q.id DESC),ARRAY[]::bigint[])
      INTO v_reference FROM (
        SELECT r.id,r.recorded_at FROM public.generator_fuel_readings r
        WHERE r.tenant_id=10 AND r.site_id=100 AND r.generator_id=v_generator
          AND r.reading_type='operating_hours'
          AND NOT EXISTS(SELECT 1 FROM public.generator_fuel_readings c
            WHERE c.tenant_id=r.tenant_id AND c.corrects_reading_id=r.id)
        ORDER BY r.recorded_at DESC,r.id DESC LIMIT 2
      ) q;
    IF cardinality(v_reference)<>(CASE WHEN v_generator=10000 THEN 2 ELSE 1 END)
    THEN RAISE EXCEPTION 'CBA_FUEL_HOUR_PAIR_REFERENCE_UNVERIFIED'; END IF;
    FOREACH v_cap IN ARRAY ARRAY[1,2] LOOP
      WITH raw AS MATERIALIZED (
        SELECT r.id,r.tenant_id,r.recorded_at FROM public.generator_fuel_readings r
        WHERE r.tenant_id=10 AND r.site_id=100 AND r.generator_id=v_generator
          AND r.reading_type='operating_hours'
        ORDER BY r.recorded_at DESC,r.id DESC LIMIT v_cap+1
      ), prefix AS MATERIALIZED (
        SELECT * FROM raw ORDER BY recorded_at DESC,id DESC LIMIT v_cap
      ), effective AS MATERIALIZED (
        SELECT p.id,p.recorded_at FROM prefix p
        WHERE NOT EXISTS(SELECT 1 FROM public.generator_fuel_readings c
          WHERE c.tenant_id=p.tenant_id AND c.corrects_reading_id=p.id)
        ORDER BY p.recorded_at DESC,p.id DESC LIMIT 2
      ), sizes AS (
        SELECT (SELECT count(*) FROM raw) AS n_raw,(SELECT count(*) FROM effective) AS n_effective
      )
      SELECT z.n_raw,z.n_effective,
        CASE WHEN z.n_effective=2 THEN 'two'
             WHEN z.n_raw<=v_cap THEN 'insufficient' ELSE 'unknown' END,
        CASE WHEN z.n_effective=2 OR z.n_raw<=v_cap THEN
          coalesce((SELECT array_agg(e.id ORDER BY e.recorded_at DESC,e.id DESC) FROM effective e),ARRAY[]::bigint[])
        END
      INTO v_raw_count,v_effective_count,v_status,v_pair FROM sizes z;
      IF (v_cap=1 AND (v_status IS DISTINCT FROM 'unknown' OR v_pair IS NOT NULL OR v_raw_count<>2))
        OR (v_cap=2 AND v_generator=10000 AND (v_status IS DISTINCT FROM 'two' OR v_raw_count<>3
            OR v_effective_count<>2 OR v_pair IS DISTINCT FROM v_reference))
        OR (v_cap=2 AND v_generator=30000 AND (v_status IS DISTINCT FROM 'insufficient' OR v_raw_count<>2
            OR v_effective_count<>1 OR v_pair IS DISTINCT FROM v_reference))
      THEN RAISE EXCEPTION 'CBA_FUEL_HOUR_PAIR_PREFIX_UNVERIFIED'; END IF;
    END LOOP;
  END LOOP;
  RAISE NOTICE 'PR359_CBA_FUEL_HOUR_PAIR_PREFIX_PASS actual_fixture=true delta_history_rows=500 latest_pair_from_two_raw=true corrected_incomplete_pair_unknown=true complete_single_pair_insufficient=true no_rate_decision=true synthetic_future_history=true read_only=true physical_cost_verified=false durable_observation_verified=false activation_authorized=false release_authorized=false';
END
$hour_pair$;
-- A full-history maximum is unnecessary when the largest effective
-- reading is already present in a bounded descending prefix. MAX ignores
-- NULLs. If every observed prefix row was corrected and there is lookahead,
-- deliberately withhold the result, even when the stored generator value is
-- known. This is source arithmetic only, not a maintenance execution decision.
DO $maintenance_max_prefix$
DECLARE
  v_generator bigint; v_cap integer; v_raw_count bigint; v_first_corrected boolean;
  v_prior numeric; v_reference numeric; v_prefix_max numeric; v_result numeric;
  v_status text; v_unknown_seen boolean:=false; v_large_exact boolean:=false;
BEGIN
  IF current_database()<>'maintenance_phase_c_test' OR current_user<>'postgres'
    OR session_user<>current_user OR current_setting('transaction_read_only')<>'on'
    OR pg_is_in_recovery()
  THEN RAISE EXCEPTION 'CBA_MAINTENANCE_MAX_PREFIX_DISPOSABLE_ONLY'; END IF;
  FOREACH v_generator IN ARRAY ARRAY[10000::bigint,30000::bigint] LOOP
    SELECT g.operating_hours INTO STRICT v_prior FROM public.generators g
    WHERE g.tenant_id=10 AND g.site_id=100 AND g.id=v_generator;
    -- Independent complete source reference, identical to the ordinary
    -- evaluator's MAX and correction predicate. Never a production scan plan.
    SELECT greatest(coalesce(v_prior,0),coalesce(max(r.reading_value),0))
      INTO v_reference FROM public.generator_fuel_readings r
      WHERE r.tenant_id=10 AND r.site_id=100 AND r.generator_id=v_generator
        AND r.reading_type='operating_hours'
        AND NOT EXISTS(SELECT 1 FROM public.generator_fuel_readings c
          WHERE c.tenant_id=r.tenant_id AND c.corrects_reading_id=r.id);
    SELECT EXISTS(SELECT 1 FROM public.generator_fuel_readings c
        WHERE c.tenant_id=q.tenant_id AND c.corrects_reading_id=q.id)
      INTO STRICT v_first_corrected
      FROM (SELECT r.id,r.tenant_id FROM public.generator_fuel_readings r
        WHERE r.tenant_id=10 AND r.site_id=100 AND r.generator_id=v_generator
          AND r.reading_type='operating_hours' AND r.reading_value IS NOT NULL
        ORDER BY r.reading_value DESC,r.id DESC LIMIT 1) q;
    FOREACH v_cap IN ARRAY ARRAY[1,2] LOOP
      WITH raw AS MATERIALIZED (
        SELECT r.id,r.tenant_id,r.reading_value FROM public.generator_fuel_readings r
        WHERE r.tenant_id=10 AND r.site_id=100 AND r.generator_id=v_generator
          AND r.reading_type='operating_hours' AND r.reading_value IS NOT NULL
        ORDER BY r.reading_value DESC,r.id DESC LIMIT v_cap+1
      ), prefix AS MATERIALIZED (
        SELECT * FROM raw ORDER BY reading_value DESC,id DESC LIMIT v_cap
      ), effective AS MATERIALIZED (
        SELECT p.reading_value FROM prefix p
        WHERE NOT EXISTS(SELECT 1 FROM public.generator_fuel_readings c
          WHERE c.tenant_id=p.tenant_id AND c.corrects_reading_id=p.id)
      ), sizes AS (
        SELECT (SELECT count(*) FROM raw) AS n_raw,
          (SELECT max(e.reading_value) FROM effective e) AS effective_max
      )
      SELECT z.n_raw,z.effective_max,
        CASE WHEN z.effective_max IS NOT NULL OR z.n_raw<=v_cap THEN 'exact' ELSE 'unknown' END,
        CASE WHEN z.effective_max IS NOT NULL OR z.n_raw<=v_cap
          THEN greatest(coalesce(v_prior,0),coalesce(z.effective_max,0)) END
      INTO v_raw_count,v_prefix_max,v_status,v_result FROM sizes z;
      IF v_raw_count>v_cap+1 OR
        (v_status='exact' AND v_result IS DISTINCT FROM v_reference) OR
        (v_status='unknown' AND (v_result IS NOT NULL OR v_prefix_max IS NOT NULL OR v_raw_count<=v_cap))
      THEN RAISE EXCEPTION 'CBA_MAINTENANCE_MAX_PREFIX_RESULT_MISMATCH'; END IF;
      IF v_cap=1 AND v_first_corrected AND v_raw_count=2 THEN
        IF v_status<>'unknown' THEN RAISE EXCEPTION 'CBA_MAINTENANCE_MAX_PREFIX_CORRECTED_NOT_DEFERRED'; END IF;
        v_unknown_seen:=true;
      END IF;
      IF v_generator=10000 AND v_status='exact' AND v_raw_count=v_cap+1 THEN v_large_exact:=true; END IF;
      IF v_generator=30000 AND v_cap=2 AND (v_raw_count<>2 OR v_status<>'exact' OR v_result IS DISTINCT FROM 98::numeric)
      THEN RAISE EXCEPTION 'CBA_MAINTENANCE_MAX_PREFIX_SMALL_HISTORY_MISMATCH'; END IF;
    END LOOP;
  END LOOP;
  IF NOT v_large_exact OR NOT v_unknown_seen THEN
    RAISE EXCEPTION 'CBA_MAINTENANCE_MAX_PREFIX_FIXTURE_MISSING_CASE';
  END IF;
  RAISE NOTICE 'PR359_CBA_MAINTENANCE_MAX_PREFIX_PASS actual_fixture=true large_history_exact_with_bounded_prefix=true corrected_top_unknown=true complete_corrected_history_exact=true read_only=true physical_cost_verified=false execution_authorized=false activation_authorized=false release_authorized=false';
END
$maintenance_max_prefix$;
COMMIT;

-- Disposable-only, rollback-only planner experiment. The logical prefix
-- alone does not prove a physical bound: the existing timestamp index may
-- still scan/sort the complete generator history. Compare the natural plan
-- with a prospective partial value-order index; do not force planner switches
-- or change the application schema/migrations.
BEGIN;
DO $index_guard$
BEGIN
  IF current_database()<>'maintenance_phase_c_test' OR current_user<>'postgres'
    OR session_user<>current_user OR pg_is_in_recovery()
    OR to_regclass('public.cba_fixture_maintenance_hours_value_idx') IS NOT NULL
    OR (SELECT count(*) FROM public.generator_fuel_readings r
        WHERE r.tenant_id=10 AND r.site_id=100 AND r.generator_id=10000
          AND r.reading_type='operating_hours' AND r.operation_key LIKE 'delta-bounded-reading-%')<>500
  THEN RAISE EXCEPTION 'CBA_MAINTENANCE_INDEX_DISPOSABLE_FIXTURE_ONLY'; END IF;
END
$index_guard$;
-- The Delta fixture inserts hundreds of rows immediately before this test.
-- Refresh only the disposable table statistics before either observation.
-- ANALYZE may update local planner statistics beyond transaction rollback;
-- the fixture database is disposable and no application data is changed.
ANALYZE public.generator_fuel_readings;
DO $index_plan$
DECLARE
  v_query constant text:='SELECT id,tenant_id,reading_value FROM public.generator_fuel_readings
    WHERE tenant_id=10 AND site_id=100 AND generator_id=10000
      AND reading_type=''operating_hours'' AND reading_value IS NOT NULL
    ORDER BY reading_value DESC,id DESC LIMIT 3';
  v_before jsonb; v_after jsonb;
  v_before_rows numeric; v_after_rows numeric;
  v_before_sort boolean; v_after_sort boolean; v_candidate_selected boolean;
  v_old_ids bigint[]; v_new_ids bigint[];
BEGIN
  EXECUTE 'SELECT array_agg(q.id ORDER BY q.reading_value DESC,q.id DESC) FROM ('||v_query||') q' INTO v_old_ids;
  IF cardinality(v_old_ids)<>3 THEN RAISE EXCEPTION 'CBA_MAINTENANCE_INDEX_SOURCE_FIXTURE'; END IF;
  EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) '||v_query INTO v_before;
  EXECUTE 'CREATE INDEX cba_fixture_maintenance_hours_value_idx
    ON public.generator_fuel_readings(tenant_id,site_id,generator_id,reading_value DESC,id DESC)
    WHERE reading_type=''operating_hours'' AND reading_value IS NOT NULL';
  EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) '||v_query INTO v_after;
  EXECUTE 'SELECT array_agg(q.id ORDER BY q.reading_value DESC,q.id DESC) FROM ('||v_query||') q' INTO v_new_ids;
  IF v_new_ids IS DISTINCT FROM v_old_ids THEN RAISE EXCEPTION 'CBA_MAINTENANCE_INDEX_CHANGED_PREFIX'; END IF;
  WITH RECURSIVE nodes(n) AS (
    SELECT v_before->0->'Plan' UNION ALL
    SELECT child FROM nodes CROSS JOIN LATERAL jsonb_array_elements(coalesce(n->'Plans','[]'::jsonb)) child
  )
  SELECT coalesce(sum(coalesce((n->>'Actual Rows')::numeric,0)*coalesce((n->>'Actual Loops')::numeric,0))
      FILTER (WHERE n->>'Relation Name'='generator_fuel_readings'),0),
    coalesce(bool_or(n->>'Node Type' IN ('Sort','Incremental Sort')),false)
    INTO v_before_rows,v_before_sort FROM nodes;
  WITH RECURSIVE nodes(n) AS (
    SELECT v_after->0->'Plan' UNION ALL
    SELECT child FROM nodes CROSS JOIN LATERAL jsonb_array_elements(coalesce(n->'Plans','[]'::jsonb)) child
  )
  SELECT coalesce(sum(coalesce((n->>'Actual Rows')::numeric,0)*coalesce((n->>'Actual Loops')::numeric,0))
      FILTER (WHERE n->>'Relation Name'='generator_fuel_readings'),0),
    coalesce(bool_or(n->>'Node Type' IN ('Sort','Incremental Sort')),false),
    coalesce(bool_or(n->>'Index Name'='cba_fixture_maintenance_hours_value_idx'),false)
    INTO v_after_rows,v_after_sort,v_candidate_selected FROM nodes;
  IF v_before_rows<3 OR v_after_rows<3 THEN RAISE EXCEPTION 'CBA_MAINTENANCE_INDEX_PLAN_UNOBSERVED'; END IF;
  -- A plan may legitimately vary with statistics/cost settings. Never claim
  -- a fixture bound when the candidate was not selected or still sorts.
  RAISE NOTICE 'PR359_CBA_MAINTENANCE_INDEX_PLAN_OBSERVED actual_fixture=true prefix_equal=true fresh_disposable_statistics=true raw_before_output_rows=% raw_after_output_rows=% sort_before=% sort_after=% candidate_selected=% fixture_prefix_plan_bounded=% correction_lookup_cost_verified=false runtime_budget_verified=false rollback_only=true activation_authorized=false release_authorized=false',
    v_before_rows,v_after_rows,v_before_sort,v_after_sort,v_candidate_selected,
    (v_candidate_selected AND NOT v_after_sort AND v_after_rows=3);
END
$index_plan$;
ROLLBACK;
DO $index_rollback$
BEGIN
  IF to_regclass('public.cba_fixture_maintenance_hours_value_idx') IS NOT NULL
  THEN RAISE EXCEPTION 'CBA_MAINTENANCE_INDEX_NOT_ROLLED_BACK'; END IF;
  RAISE NOTICE 'PR359_CBA_MAINTENANCE_INDEX_ROLLBACK_PASS installed=false release_authorized=false';
END
$index_rollback$;
