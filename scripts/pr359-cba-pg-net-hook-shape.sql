-- Read-only structural observations, not a proof of hook behavior.
-- Do not emit routine source, privilege statements, or configuration values other
-- than the routine's postgres function-local search path.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout='8s';
WITH hook AS (
 SELECT e.evtname,e.evtevent,e.evtenabled,e.evttags, n.nspname,p.proname,p.prosecdef,(SELECT array_agg(v ORDER BY v) FROM unnest(p.proconfig) v WHERE v LIKE 'search_path=%') proconfig,pg_get_userbyid(p.proowner) owner,p.prosrc, l.lanname
 FROM pg_event_trigger e JOIN pg_proc p ON p.oid=e.evtfoid JOIN pg_namespace n ON n.oid=p.pronamespace JOIN pg_language l ON l.oid=p.prolang
 WHERE e.evtname='issue_pg_net_access'
)
SELECT jsonb_build_object('format','powerhub-pg-net-hook-shape-v1','hook',(SELECT to_jsonb(h)-'prosrc' ||
jsonb_build_object('body_digest',encode(sha256(convert_to(h.prosrc,'UTF8')),'hex'),
 'event_command_scan',h.prosrc ~* 'pg_event_trigger_ddl_commands\s*\(',
 'extension_catalog',h.prosrc ~* '\mpg_extension\M',
 'mentions_pg_net',h.prosrc ~* '''pg_net''',
 'delegated_grant_helper',h.prosrc ~* 'extensions\.apply_pg_net_grants\s*\(',
 'explicit_grant',h.prosrc ~* '\mgrant\s+',
 'mentions_network_http',h.prosrc ~* '\mnet\.http_'
) FROM hook h),'grant_helper_present',to_regprocedure('extensions.apply_pg_net_grants()') IS NOT NULL)::text AS snapshot;
ROLLBACK;
