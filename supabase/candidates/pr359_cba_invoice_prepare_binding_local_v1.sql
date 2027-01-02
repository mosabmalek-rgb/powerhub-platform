-- Owner-approved isolated preparation-state rehearsal; NOT a migration, actor,
-- work reservation, queue writer or scheduler. Source mode "actual" reads
-- the exact restored application table; "fixture" is explicitly synthetic
-- positive test input, not authority to bypass the installed producer fence.
\set ON_ERROR_STOP on
BEGIN;
DO $guard$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR session_user<>current_user OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR to_regnamespace('cba_invoice_prepare_test') IS NOT NULL
 OR (SELECT count(*) FROM public.notification_messages n JOIN public.tenants t ON t.id=n.tenant_id
      WHERE t.slug='cba-a2-vis-fixture' AND n.event_type='payment_received' AND n.channel='sms'
      AND n.status='pending' AND n.provider_request_started_at IS NULL AND n.provider_message_id IS NULL)<>3
 OR EXISTS(SELECT FROM public.notification_messages WHERE channel='sms' AND event_type='invoice_issued' AND status='pending')
 THEN RAISE EXCEPTION 'CBA_INVOICE_PREPARE_TEST_SCOPE'; END IF;
END $guard$;
CREATE SCHEMA cba_invoice_prepare_test AUTHORIZATION postgres;
REVOKE ALL ON SCHEMA cba_invoice_prepare_test FROM PUBLIC,anon,authenticated,service_role;
CREATE TABLE cba_invoice_prepare_test.scope (
 singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton),
 revision text NOT NULL CHECK(revision~'^[a-f0-9]{40}$'),
 anchor timestamptz NOT NULL,
 queue_sha text NOT NULL CHECK(queue_sha~'^[a-f0-9]{64}$')
);
CREATE FUNCTION cba_invoice_prepare_test.queue_sha()
RETURNS text LANGUAGE sql STABLE SECURITY INVOKER SET search_path=pg_catalog,pg_temp AS $$
 SELECT encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(n) ORDER BY n.id)::text,'[]'),'UTF8')),'hex')
 FROM public.notification_messages n
$$;
SET LOCAL timezone='UTC';
INSERT INTO cba_invoice_prepare_test.scope(revision,anchor,queue_sha)
VALUES(:'revision',date_trunc('minute',clock_timestamp()),cba_invoice_prepare_test.queue_sha());
CREATE TABLE cba_invoice_prepare_test.source_fixture (
 id bigint PRIMARY KEY, tenant_id bigint NOT NULL, channel text NOT NULL,
 event_type text NOT NULL, status text NOT NULL, scheduled_at timestamptz, created_at timestamptz NOT NULL
);
INSERT INTO cba_invoice_prepare_test.source_fixture
SELECT i,CASE WHEN i<=2 THEN 10 WHEN i=3 THEN 11 ELSE 12 END,'sms','invoice_issued','pending',
 CASE WHEN i>=4 THEN NULL ELSE s.anchor-interval '1 hour' END,
 s.anchor-interval '2 hours' FROM cba_invoice_prepare_test.scope s CROSS JOIN generate_series(1,5) AS i;
INSERT INTO cba_invoice_prepare_test.source_fixture
SELECT id,99,channel,event_type,status,s.anchor+delay,s.anchor-interval '3 hours'
FROM cba_invoice_prepare_test.scope s CROSS JOIN (VALUES
 (10001,'sms','invoice_issued','pending',interval '1 day'),
 (10002,'whatsapp','invoice_issued','pending',interval '-1 day'),
 (10003,'sms','payment_received','pending',interval '-1 day'),
 (10004,'sms','invoice_issued','submitted',interval '-1 day')) AS n(id,channel,event_type,status,delay);
CREATE TABLE cba_invoice_prepare_test.observations (
 occurrence_at timestamptz PRIMARY KEY,
 source_kind text NOT NULL CHECK(source_kind IN ('actual','fixture')),
 source_revision text NOT NULL CHECK(source_revision~'^[a-f0-9]{40}$'),
 page_sha text NOT NULL CHECK(page_sha~'^[a-f0-9]{64}$'),
 typed_sha text NOT NULL CHECK(typed_sha~'^[a-f0-9]{64}$'),
 observed integer NOT NULL CHECK(observed BETWEEN 0 AND 200),
 planned integer NOT NULL CHECK(planned BETWEEN 0 AND 4 AND planned<=observed),
 tenant_audits integer NOT NULL CHECK(tenant_audits BETWEEN 0 AND planned),
 reserved integer NOT NULL CHECK(reserved=3+8*planned+2*tenant_audits AND reserved<=40),
 possible_backlog boolean NOT NULL CHECK(possible_backlog=(observed=200)),
 originating_xact xid8 NOT NULL,
 local_only boolean NOT NULL DEFAULT true CHECK(local_only),
 execution_authorized boolean NOT NULL DEFAULT false CHECK(NOT execution_authorized),
 activation_authorized boolean NOT NULL DEFAULT false CHECK(NOT activation_authorized),
 release_authorized boolean NOT NULL DEFAULT false CHECK(NOT release_authorized)
);
CREATE TABLE cba_invoice_prepare_test.conflicts (
 occurrence_at timestamptz NOT NULL REFERENCES cba_invoice_prepare_test.observations(occurrence_at),
 attempt_sha text NOT NULL CHECK(attempt_sha~'^[a-f0-9]{64}$'),
 PRIMARY KEY(occurrence_at,attempt_sha)
);
CREATE FUNCTION cba_invoice_prepare_test.immutable()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,pg_temp AS $$
BEGIN RAISE EXCEPTION 'CBA_INVOICE_PREPARE_IMMUTABLE'; END $$;
CREATE TRIGGER observation_immutable BEFORE UPDATE OR DELETE ON cba_invoice_prepare_test.observations
FOR EACH ROW EXECUTE FUNCTION cba_invoice_prepare_test.immutable();
CREATE TRIGGER observation_no_truncate BEFORE TRUNCATE ON cba_invoice_prepare_test.observations
FOR EACH STATEMENT EXECUTE FUNCTION cba_invoice_prepare_test.immutable();
CREATE TRIGGER conflict_immutable BEFORE UPDATE OR DELETE ON cba_invoice_prepare_test.conflicts
FOR EACH ROW EXECUTE FUNCTION cba_invoice_prepare_test.immutable();
CREATE TRIGGER conflict_no_truncate BEFORE TRUNCATE ON cba_invoice_prepare_test.conflicts
FOR EACH STATEMENT EXECUTE FUNCTION cba_invoice_prepare_test.immutable();
ALTER TABLE cba_invoice_prepare_test.scope ENABLE ROW LEVEL SECURITY;
ALTER TABLE cba_invoice_prepare_test.source_fixture ENABLE ROW LEVEL SECURITY;
ALTER TABLE cba_invoice_prepare_test.observations ENABLE ROW LEVEL SECURITY;
ALTER TABLE cba_invoice_prepare_test.conflicts ENABLE ROW LEVEL SECURITY;

CREATE FUNCTION cba_invoice_prepare_test.observe(p_offset integer,p_kind text,p_revision text)
RETURNS text LANGUAGE plpgsql VOLATILE SECURITY INVOKER SET search_path=pg_catalog,pg_temp AS $body$
DECLARE s cba_invoice_prepare_test.scope%ROWTYPE; prior cba_invoice_prepare_test.observations%ROWTYPE;
 occurrence timestamptz; n integer; chosen integer; tenants integer; cost integer; digest text; typed text;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR session_user<>current_user OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('transaction_isolation')<>'read committed'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('timezone') IS DISTINCT FROM 'UTC'
 OR p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 4 OR p_kind IS NULL OR p_kind NOT IN ('actual','fixture')
 OR p_revision IS NULL OR p_revision!~'^[a-f0-9]{40}$'
 THEN RAISE EXCEPTION 'CBA_INVOICE_PREPARE_LOCAL_ONLY'; END IF;
 SELECT * INTO STRICT s FROM cba_invoice_prepare_test.scope;
 occurrence:=s.anchor+make_interval(mins=>p_offset);
 -- Fixed restored-test binding/epoch/family/phase plus canonical occurrence;
 -- revision and source mode are pinned by the first writer, not key inputs.
 PERFORM pg_advisory_xact_lock(hashtextextended('cba-invoice-prepare-test:v1:'||extract(epoch FROM occurrence)::text,0));
 SELECT * INTO prior FROM cba_invoice_prepare_test.observations o WHERE o.occurrence_at=occurrence;
 IF FOUND THEN
   IF prior.source_revision<>p_revision OR prior.source_kind<>p_kind THEN
     INSERT INTO cba_invoice_prepare_test.conflicts
     VALUES(occurrence,encode(sha256(convert_to(jsonb_build_array(p_kind,p_revision)::text,'UTF8')),'hex'))
     ON CONFLICT DO NOTHING;
     RETURN 'RECONCILIATION_REQUIRED';
   END IF;
   IF EXISTS(SELECT FROM cba_invoice_prepare_test.conflicts c WHERE c.occurrence_at=occurrence)
   THEN RETURN 'RECONCILIATION_REQUIRED'; END IF;
   RETURN 'EXACT_REPLAY';
 END IF;
 IF p_revision<>s.revision THEN RAISE EXCEPTION 'CBA_INVOICE_PREPARE_REVISION_UNVERIFIED'; END IF;
 WITH candidates AS (
  SELECT id,tenant_id,scheduled_at,created_at FROM public.notification_messages
   WHERE p_kind='actual' AND channel='sms' AND event_type='invoice_issued' AND status='pending'
    AND (scheduled_at IS NULL OR scheduled_at<=occurrence)
  UNION ALL
  SELECT id,tenant_id,scheduled_at,created_at FROM cba_invoice_prepare_test.source_fixture
   WHERE p_kind='fixture' AND channel='sms' AND event_type='invoice_issued' AND status='pending'
    AND (scheduled_at IS NULL OR scheduled_at<=occurrence)
 ), due AS MATERIALIZED (
  SELECT * FROM candidates ORDER BY scheduled_at ASC NULLS LAST,created_at ASC NULLS LAST,id ASC LIMIT 200
 ), ranked AS (
  SELECT *,row_number() OVER(ORDER BY scheduled_at ASC NULLS LAST,created_at ASC NULLS LAST,id ASC) AS ordinal,
   row_number() OVER(PARTITION BY tenant_id ORDER BY scheduled_at ASC NULLS LAST,created_at ASC NULLS LAST,id ASC) AS tenant_ordinal FROM due
 ), priced AS (
  SELECT *,3+sum(8+CASE WHEN tenant_ordinal=1 THEN 2 ELSE 0 END) OVER(ORDER BY ordinal ROWS UNBOUNDED PRECEDING) AS price FROM ranked
 )
 SELECT count(*),count(*) FILTER(WHERE price<=40),count(DISTINCT tenant_id) FILTER(WHERE price<=40),coalesce(max(price) FILTER(WHERE price<=40),3),
  encode(sha256(convert_to('invoice-due-page-v1|'||coalesce(string_agg(id::text||':'||tenant_id::text,',' ORDER BY ordinal),''),'UTF8')),'hex'),
  encode(sha256(convert_to(coalesce(jsonb_agg(jsonb_build_array(id,tenant_id,scheduled_at,created_at) ORDER BY ordinal)::text,'[]'),'UTF8')),'hex')
 INTO n,chosen,tenants,cost,digest,typed FROM priced;
 INSERT INTO cba_invoice_prepare_test.observations(occurrence_at,source_kind,source_revision,page_sha,typed_sha,observed,planned,tenant_audits,reserved,possible_backlog,originating_xact)
 VALUES(occurrence,p_kind,p_revision,digest,typed,n,chosen,tenants,cost,n=200,pg_current_xact_id());
 RETURN 'OBSERVED';
END $body$;
-- Explicitly no client role can access the isolated private objects. Do not
-- change existing schema or role grants.
REVOKE ALL ON ALL TABLES IN SCHEMA cba_invoice_prepare_test FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA cba_invoice_prepare_test FROM PUBLIC,anon,authenticated,service_role;
DO $private$
BEGIN
 IF EXISTS(SELECT FROM unnest(ARRAY['anon','authenticated','service_role']) AS r(role_name)
 WHERE has_schema_privilege(r.role_name,'cba_invoice_prepare_test','USAGE')
 OR has_table_privilege(r.role_name,'cba_invoice_prepare_test.observations','SELECT,INSERT,UPDATE,DELETE')
 OR has_function_privilege(r.role_name,'cba_invoice_prepare_test.observe(integer,text,text)','EXECUTE'))
 THEN RAISE EXCEPTION 'CBA_INVOICE_PREPARE_PRIVATE_BOUNDARY'; END IF;
END $private$;
COMMIT;
