-- Candidate-only catalog identities. No application rows, DDL, or grants.
BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path TO pg_catalog, public;
WITH roots AS (
 SELECT n.nspname AS schema, c.relname AS name,
   n.nspname||'.'||c.relname||'#'||c.relkind::text AS id,
   'relation'::text AS kind
 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname IN ('public','private','powerhub_private') AND c.relkind IN ('r','p','v','m','S')
 UNION ALL
 SELECT n.nspname,p.proname,p.oid::regprocedure::text,'function'::text
 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE n.nspname IN ('public','private','powerhub_private') AND p.prokind='f'
)
SELECT jsonb_build_object(
 'schemas',(SELECT jsonb_agg(nspname ORDER BY nspname) FROM pg_namespace
   WHERE nspname IN ('public','private','powerhub_private')),
 'objects',coalesce(jsonb_agg(to_jsonb(roots) ORDER BY schema,kind,id),'[]'::jsonb)
)::text FROM roots;
COMMIT;
