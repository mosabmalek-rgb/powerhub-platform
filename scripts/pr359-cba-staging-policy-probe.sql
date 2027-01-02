-- Read-only before/after evidence for an in-place Staging migration.
-- Compare semantic policies and dependencies; never authorize installation from this report.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path=pg_catalog;
SET LOCAL statement_timeout='10s';
WITH managed AS (
 SELECT p.*,c.relrowsecurity,c.relforcerowsecurity,c.relowner,n.nspname,c.relname
 FROM pg_policy p JOIN pg_class c ON c.oid=p.polrelid
 JOIN pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname IN ('auth','storage','realtime','vault','cron','net','extensions','supabase_migrations')
), refs AS (
 SELECT DISTINCT m.oid,obj.identity
 FROM managed m JOIN pg_depend d ON d.classid='pg_policy'::regclass AND d.objid=m.oid
 CROSS JOIN LATERAL pg_identify_object(d.refclassid,d.refobjid,d.refobjsubid) obj
 WHERE d.refclassid IN ('pg_class'::regclass,'pg_proc'::regclass,'pg_type'::regclass)
 AND obj.schema IN ('public','private','powerhub_private')
), evidence AS (
 SELECT m.nspname AS schema,m.relname AS relation,m.polname AS policy,
  m.polcmd AS command,m.polpermissive AS permissive,
  m.relrowsecurity AS rls_enabled,m.relforcerowsecurity AS rls_forced,
  pg_get_userbyid(m.relowner) AS table_owner,
  pg_has_role(current_user,m.relowner,'SET') AS connection_can_set_table_owner,
  roles.names AS roles,(SELECT jsonb_agg(r.identity ORDER BY r.identity COLLATE "C") FROM refs r WHERE r.oid=m.oid) AS application_dependencies,
  encode(sha256(convert_to(jsonb_build_array(m.polcmd,m.polpermissive,roles.names,
   pg_get_expr(m.polqual,m.polrelid),pg_get_expr(m.polwithcheck,m.polrelid))::text,'UTF8')),'hex') AS policy_sha256
 FROM managed m CROSS JOIN LATERAL (
  SELECT jsonb_agg(role_name ORDER BY role_name COLLATE "C") AS names
  FROM (SELECT CASE WHEN id=0 THEN 'PUBLIC' ELSE pg_get_userbyid(id)::text END AS role_name
        FROM unnest(m.polroles) ids(id)) named
 ) roles
 WHERE EXISTS(SELECT 1 FROM refs r WHERE r.oid=m.oid)
)
SELECT jsonb_build_object(
 'format','powerhub-cba-managed-policy-preservation-v1',
 'catalog_read_only',current_setting('transaction_read_only')::boolean,
 'policies',coalesce(jsonb_agg(to_jsonb(e) ORDER BY e.schema COLLATE "C",e.relation COLLATE "C",e.policy COLLATE "C"),'[]'::jsonb),
 'installation_authorized',false
) AS preservation_evidence FROM evidence e;
ROLLBACK;
