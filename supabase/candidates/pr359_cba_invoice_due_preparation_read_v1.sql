-- Unmounted owner-only restored-clone SQL source parity, not an RPC or worker.
-- No DDL, queue/claim/reclaim, provider, network, or observation-store write.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
DO $read$
DECLARE
  v_at timestamptz:=statement_timestamp();
  v_fixture bigint; v_excluded integer; v_provider integer;
  v_observed integer; v_selected integer; v_tenants integer; v_reserved integer;
  v_digest text; v_queue_before text; v_queue_after text; v_deferred integer; v_possible_backlog boolean;
BEGIN
  IF current_database()<>'pr359_runtime_integration_test'
    OR current_user<>'postgres' OR session_user<>'postgres'
    OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
    OR current_setting('transaction_read_only')<>'on'
    OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
    OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
    OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
  THEN RAISE EXCEPTION 'CBA_INVOICE_DUE_READ_DISPOSABLE_ONLY'; END IF;

  -- Exact preexisting independently committed source crosswalk. The three
  -- actual eligible-by-time pending receipts are deliberately NOT invoices.
  SELECT id INTO STRICT v_fixture FROM public.tenants WHERE slug='cba-a2-vis-fixture';
  SELECT count(*) FILTER(WHERE m.channel='sms' AND m.event_type='payment_received'
      AND m.status='pending' AND m.invoice_id IS NULL
      AND (m.scheduled_at IS NULL OR m.scheduled_at<=v_at)),
    count(*) FILTER(WHERE m.provider_message_id IS NOT NULL OR m.provider_request_started_at IS NOT NULL
      OR m.status IN ('submitted','delivered','read'))
    INTO v_excluded,v_provider FROM public.notification_messages m WHERE m.tenant_id=v_fixture;
  IF v_excluded<>3 OR v_provider<>0
  THEN RAISE EXCEPTION 'CBA_INVOICE_DUE_READ_SOURCE_UNVERIFIED'; END IF;

  SELECT encode(sha256(convert_to(coalesce(jsonb_agg(jsonb_build_array(m.id,m.payment_id,m.channel,m.event_type,m.status,m.invoice_id,m.scheduled_at,m.provider_message_id,m.provider_request_started_at) ORDER BY m.id)::text,'[]'),'UTF8')),'hex')
    INTO v_queue_before FROM public.notification_messages m WHERE m.tenant_id=v_fixture;

  -- Mirrors server/invoice-due-query.ts (ordered, bounded, no DML).
  -- PostgreSQL ASC default NULLS LAST made explicit; no cursor is returned.
  -- Source estimate mirrors server/invoice-scheduler-budget-candidate.ts:
  -- 3 discovery + 8 per prefix unit + 2 per distinct prefix tenant, max 40.
  WITH due AS MATERIALIZED (
    SELECT m.id,m.tenant_id,m.scheduled_at,m.created_at
      FROM public.notification_messages m
      WHERE m.channel='sms' AND m.event_type='invoice_issued' AND m.status='pending'
        AND (m.scheduled_at IS NULL OR m.scheduled_at<=v_at)
      ORDER BY m.scheduled_at ASC NULLS LAST,m.created_at ASC NULLS LAST,m.id ASC
      LIMIT 200
  ), ranked AS (
    SELECT id,tenant_id,row_number() OVER(ORDER BY scheduled_at ASC NULLS LAST,created_at ASC NULLS LAST,id ASC) AS ordinal,
       row_number() OVER(PARTITION BY tenant_id ORDER BY scheduled_at ASC NULLS LAST,created_at ASC NULLS LAST,id ASC) AS tenant_ordinal
    FROM due
  ), priced AS (
    SELECT *,3+sum(8+CASE WHEN tenant_ordinal=1 THEN 2 ELSE 0 END) OVER(ORDER BY ordinal ROWS UNBOUNDED PRECEDING) AS cost
    FROM ranked
  )
  SELECT count(*),count(*) FILTER(WHERE cost<=40),count(DISTINCT tenant_id) FILTER(WHERE cost<=40),
    coalesce(max(cost) FILTER(WHERE cost<=40),3),
    encode(sha256(convert_to('invoice-due-page-v1|'||coalesce(string_agg(id::text||':'||tenant_id::text,',' ORDER BY ordinal),''),'UTF8')),'hex')
  INTO v_observed,v_selected,v_tenants,v_reserved,v_digest FROM priced;
  v_deferred:=v_observed-v_selected;
  v_possible_backlog:=v_observed=200;

  -- Actual zero/exclusion only. No positive page, ordering/cap runtime,
  -- Deno/Edge, PostgREST adapter, durable observation or delivery proof.
  -- The private ordered digest is never output and is not a live identity.
  IF (v_observed,v_selected,v_tenants,v_reserved,v_deferred,v_possible_backlog)
       IS DISTINCT FROM (0,0,0,3,0,false)
     OR v_digest IS DISTINCT FROM encode(sha256(convert_to('invoice-due-page-v1|','UTF8')),'hex')
  THEN RAISE EXCEPTION 'CBA_INVOICE_DUE_READ_PARITY_UNVERIFIED'; END IF;
  SELECT encode(sha256(convert_to(coalesce(jsonb_agg(jsonb_build_array(m.id,m.payment_id,m.channel,m.event_type,m.status,m.invoice_id,m.scheduled_at,m.provider_message_id,m.provider_request_started_at) ORDER BY m.id)::text,'[]'),'UTF8')),'hex')
    INTO v_queue_after FROM public.notification_messages m WHERE m.tenant_id=v_fixture;
  IF v_queue_before IS DISTINCT FROM v_queue_after
  THEN RAISE EXCEPTION 'CBA_INVOICE_DUE_READ_QUEUE_CHANGED'; END IF;
  RAISE NOTICE 'PR359_CBA_INDEPENDENT_INVOICE_DUE_SQL_SOURCE_PARITY_PASS excluded_payment_receipts=3 observed=0 planned=0 tenant_audits=0 reserved_calls=3 known_deferred=0 possible_backlog=false read_only=true queue_snapshot_unchanged=true canonical_empty_digest_verified=true positive_due_page_verified=false ordering_cap_runtime_verified=false postgrest_verified=false edge_verified=false durable_observation_verified=false provider_attempts=0 execution_authorized=false activation_authorized=false release_authorized=false';

  -- Separate pure-input SQL exercise: no app-table inserts, temporary
  -- relations, or changes to the actual-source exclusion evidence above.
  -- The two pages test PostgreSQL's ordering/filter/cap and prefix price on
  -- literal synthetic input only; neither proves a positive app source.
  DECLARE
    v_size integer; v_order integer[]; v_expected_order integer[];
  BEGIN
    FOREACH v_size IN ARRAY ARRAY[5,205] LOOP
      WITH synthetic AS (
        SELECT i AS id,
          CASE WHEN i IN (1,2) THEN 10 WHEN i=3 THEN 11 ELSE 12 END AS tenant_id,
          CASE WHEN i>=v_size-1 THEN NULL::timestamptz
               WHEN i=2 THEN v_at-interval '2 hours'
               ELSE v_at-interval '1 hour' END AS scheduled_at,
          CASE WHEN i>=v_size-1 THEN v_at-interval '3 hours'
               WHEN i=1 THEN v_at-interval '1 minute' ELSE v_at END AS created_at,
          'sms'::text AS channel,'invoice_issued'::text AS event_type,'pending'::text AS status
        FROM generate_series(1,v_size) AS i
        UNION ALL
        SELECT n,99,v_at+delay,v_at-interval '4 hours',channel,event_type,status
        FROM (VALUES
          (10001,interval '1 hour','sms','invoice_issued','pending'),
          (10002,interval '-4 hours','whatsapp','invoice_issued','pending'),
          (10003,interval '-4 hours','sms','payment_received','pending'),
          (10004,interval '-4 hours','sms','invoice_issued','submitted')
        ) AS rejected(n,delay,channel,event_type,status)
      ), due AS MATERIALIZED (
        SELECT m.id,m.tenant_id,m.scheduled_at,m.created_at
        FROM synthetic m
        WHERE m.channel='sms' AND m.event_type='invoice_issued' AND m.status='pending'
          AND (m.scheduled_at IS NULL OR m.scheduled_at<=v_at)
        ORDER BY m.scheduled_at ASC NULLS LAST,m.created_at ASC NULLS LAST,m.id ASC
        LIMIT 200
      ), ranked AS (
        SELECT id,tenant_id,row_number() OVER(ORDER BY scheduled_at ASC NULLS LAST,created_at ASC NULLS LAST,id ASC) AS ordinal,
          row_number() OVER(PARTITION BY tenant_id ORDER BY scheduled_at ASC NULLS LAST,created_at ASC NULLS LAST,id ASC) AS tenant_ordinal
        FROM due
      ), priced AS (
        SELECT *,3+sum(8+CASE WHEN tenant_ordinal=1 THEN 2 ELSE 0 END) OVER(ORDER BY ordinal ROWS UNBOUNDED PRECEDING) AS cost
        FROM ranked
      )
      SELECT array_agg(id ORDER BY ordinal),count(*),count(*) FILTER(WHERE cost<=40),
        count(DISTINCT tenant_id) FILTER(WHERE cost<=40),coalesce(max(cost) FILTER(WHERE cost<=40),3)
      INTO v_order,v_observed,v_selected,v_tenants,v_reserved FROM priced;
      v_expected_order:=ARRAY[2,1]||ARRAY(SELECT generate_series(3,least(v_size,200)));
      IF v_order IS DISTINCT FROM v_expected_order
        OR (v_observed,v_selected,v_tenants,v_reserved)
           IS DISTINCT FROM (least(v_size,200),3,2,31)
      THEN RAISE EXCEPTION 'CBA_INVOICE_DUE_SYNTHETIC_ORDER_BUDGET_MISMATCH'; END IF;
    END LOOP;
    RAISE NOTICE 'PR359_CBA_INVOICE_DUE_SYNTHETIC_SQL_ORDER_CAP_PASS cases=2 synthetic_only=true nulls_last=true ties_by_created_and_id=true negative_filters=true cap_observed=200 prefix_selected=3 tenant_audits=2 reserved_calls=31 actual_positive_source_verified=false durable_observation_verified=false provider_attempts=0 execution_authorized=false activation_authorized=false release_authorized=false';
  END;
END
$read$;
COMMIT;
