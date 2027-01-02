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
COMMIT;
