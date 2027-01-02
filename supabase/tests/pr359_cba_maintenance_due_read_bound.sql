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
COMMIT;
