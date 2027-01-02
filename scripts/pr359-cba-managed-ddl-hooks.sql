-- Read-only inventory. A digest and trigger metadata only, never source text,
-- request payloads, or invocation of a provider routine.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout='8s';
WITH hooks AS (
 SELECT e.evtname,e.evtevent,e.evtenabled,e.evttags,p.prosecdef,
 pg_get_userbyid(p.proowner) AS owner,p.proconfig,n.nspname||'.'||p.proname AS routine,
 encode(sha256(convert_to(pg_get_functiondef(p.oid),'UTF8')),'hex') AS sha256
 FROM pg_event_trigger e JOIN pg_proc p ON p.oid=e.evtfoid JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE e.evtenabled<>'D'
)
SELECT jsonb_build_object('format','powerhub-cba-managed-ddl-hooks-v1',
 'version',current_setting('server_version_num')::int,
 'hooks',(SELECT coalesce(jsonb_agg(to_jsonb(h) ORDER BY h.evtname),'[]'::jsonb) FROM hooks h),
 'workers',jsonb_build_object(
  'cronJobsRelation',to_regclass('cron.job') IS NOT NULL,
  'networkQueueRelation',to_regclass('net.http_request_queue') IS NOT NULL,
  'extensions',(SELECT coalesce(jsonb_agg(extname ORDER BY extname),'[]'::jsonb) FROM pg_extension WHERE extname IN ('pg_cron','pg_net')),
  'targetWorkerCount',(SELECT count(*) FROM pg_stat_activity
    WHERE datname=current_database() AND (coalesce(backend_type,'')~*'(cron|pg_net)' OR coalesce(application_name,'')~*'^pg[_ -]?(cron|net)'))),
 'targetAppAbsent',to_regclass('public.tenants') IS NULL
)::text;
ROLLBACK;
