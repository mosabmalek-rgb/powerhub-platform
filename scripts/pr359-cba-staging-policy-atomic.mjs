// SQL fragments for a reviewed single-session in-place migration rehearsal.
// This is not a migration runner, does not connect, and must not select targets.
// Pin the direct routines as well as the policy: CREATE OR REPLACE can
// change access with the same OID and the same policy dependency rows.
// Pin effective catalog inputs to direct relation/column references without
// blocking unrelated additive columns or tracking table data/physical stats.
// Pin upstream memberships and effective role inputs for the scoped principals.
// This is not a census of transitive routine calls, all login roles, or runtime configuration.
// Keep the release runner's transaction and migration lock around both fragments.
const required = [
  ['realtime', 'messages', 'chat_conversation_receive'],
  ['realtime', 'messages', 'chat_conversation_send'],
  ['realtime', 'messages', 'chat_support_receive_conversation'],
  ['realtime', 'messages', 'chat_support_send_conversation'],
  ['realtime', 'messages', 'chat_user_notification_receive'],
  ['realtime', 'messages', 'powerhub_delta_revision_receive'],
  ['storage', 'objects', 'chat_storage_select_conversation_access'],
];

function snapshot(phase) {
  return `
CREATE TEMP TABLE ph_managed_policy_${phase} ON COMMIT DROP AS
SELECT n.nspname AS schema_name, c.relname AS table_name, p.polname AS policy_name,
       c.relowner, pg_catalog.pg_get_userbyid(c.relowner) AS table_owner_name,
       c.relrowsecurity, c.relforcerowsecurity, c.relacl,
       ARRAY(SELECT CASE WHEN id=0 THEN 'PUBLIC' ELSE pg_catalog.pg_get_userbyid(id)::text END
             FROM pg_catalog.unnest(p.polroles) AS roles(id) ORDER BY id) AS role_names,
       pg_catalog.to_jsonb(p) AS policy_row,
       ARRAY(SELECT pg_catalog.to_jsonb(d)::text FROM pg_catalog.pg_depend d
             WHERE d.classid='pg_catalog.pg_policy'::pg_catalog.regclass
               AND d.objid=p.oid ORDER BY d.refclassid,d.refobjid,d.refobjsubid,d.deptype,d.objsubid)
         AS dependency_rows,
       ARRAY(SELECT pg_catalog.to_jsonb(proc)::text FROM pg_catalog.pg_depend d
             JOIN pg_catalog.pg_proc proc ON proc.oid=d.refobjid
             WHERE d.classid='pg_catalog.pg_policy'::pg_catalog.regclass
               AND d.objid=p.oid AND d.refclassid='pg_catalog.pg_proc'::pg_catalog.regclass
             ORDER BY proc.oid,d.deptype,d.refobjsubid,d.objsubid)
         AS direct_routine_rows,
       ARRAY(SELECT pg_catalog.jsonb_build_array(ref.oid,ref.relnamespace,ref.relname,ref.relkind,
               ref.relowner,ref.relrowsecurity,ref.relforcerowsecurity,ref.relacl,
               att.attnum,att.attname,att.atttypid,att.atttypmod,att.attcollation,att.attacl,att.attisdropped,
               (SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(rp) ORDER BY rp.oid)
                  FROM pg_catalog.pg_policy rp WHERE rp.polrelid=ref.oid))::text
             FROM pg_catalog.pg_depend d
             JOIN pg_catalog.pg_class ref ON ref.oid=d.refobjid
             LEFT JOIN pg_catalog.pg_attribute att ON att.attrelid=ref.oid AND att.attnum=d.refobjsubid
             WHERE d.classid='pg_catalog.pg_policy'::pg_catalog.regclass AND d.objid=p.oid
               AND d.refclassid='pg_catalog.pg_class'::pg_catalog.regclass
             ORDER BY ref.oid,d.refobjsubid,d.deptype,d.objsubid)
         AS direct_relation_rows
  FROM pg_catalog.pg_policy p JOIN pg_catalog.pg_class c ON c.oid=p.polrelid
  JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname IN ('auth','storage','realtime','vault','cron','net','extensions','supabase_migrations');
`;
}
// Record explicit role fields only: do not read passwords or role config.
function snapshotRoles(phase) {
  return `
CREATE TEMP TABLE ph_managed_policy_roles_${phase} ON COMMIT DROP AS
WITH RECURSIVE managed AS (
  SELECT p.oid, p.polroles, c.relowner
  FROM pg_catalog.pg_policy p JOIN pg_catalog.pg_class c ON c.oid=p.polrelid
  JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname IN ('auth','storage','realtime','vault','cron','net','extensions','supabase_migrations')
), roots(oid) AS (
  SELECT relowner FROM managed
  UNION SELECT role_id FROM managed CROSS JOIN LATERAL pg_catalog.unnest(polroles) AS roles(role_id) WHERE role_id <> 0
  UNION SELECT oid FROM pg_catalog.pg_roles WHERE rolname IN ('postgres','anon','authenticated','service_role','authenticator')
  UNION SELECT r.proowner FROM managed m JOIN pg_catalog.pg_depend d ON d.objid=m.oid
    JOIN pg_catalog.pg_proc r ON r.oid=d.refobjid
    WHERE d.classid='pg_catalog.pg_policy'::pg_catalog.regclass AND d.refclassid='pg_catalog.pg_proc'::pg_catalog.regclass
  UNION SELECT c.relowner FROM managed m JOIN pg_catalog.pg_depend d ON d.objid=m.oid
    JOIN pg_catalog.pg_class c ON c.oid=d.refobjid
    WHERE d.classid='pg_catalog.pg_policy'::pg_catalog.regclass AND d.refclassid='pg_catalog.pg_class'::pg_catalog.regclass
), role_scope(oid) AS (
  SELECT oid FROM roots
  UNION
  SELECT a.roleid FROM role_scope s JOIN pg_catalog.pg_auth_members a ON a.member=s.oid
)
SELECT r.oid, r.rolname, r.rolsuper, r.rolinherit, r.rolcreaterole, r.rolcreatedb,
       r.rolcanlogin, r.rolreplication, r.rolbypassrls,
       ARRAY(SELECT pg_catalog.jsonb_build_array(a.roleid,a.grantor,a.admin_option,a.inherit_option,a.set_option)::text
             FROM pg_catalog.pg_auth_members a WHERE a.member=r.oid ORDER BY a.roleid,a.grantor) AS memberships
FROM role_scope s JOIN pg_catalog.pg_roles r ON r.oid=s.oid;`;
}
// A table/routine grant alone cannot describe access: the containing schema
// can change USAGE or owner without changing the referenced object or policy.
function snapshotNamespaces(phase) {
  return `
CREATE TEMP TABLE ph_managed_policy_namespaces_${phase} ON COMMIT DROP AS
WITH managed AS (
  SELECT p.oid, c.relnamespace
  FROM pg_catalog.pg_policy p JOIN pg_catalog.pg_class c ON c.oid=p.polrelid
  JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname IN ('auth','storage','realtime','vault','cron','net','extensions','supabase_migrations')
), direct_dep AS (
  SELECT d.refclassid,d.refobjid FROM managed m JOIN pg_catalog.pg_depend d ON d.objid=m.oid
  WHERE d.classid='pg_catalog.pg_policy'::pg_catalog.regclass
), namespaces(oid) AS (
  SELECT relnamespace FROM managed
  UNION SELECT r.pronamespace FROM direct_dep d JOIN pg_catalog.pg_proc r ON r.oid=d.refobjid
    WHERE d.refclassid='pg_catalog.pg_proc'::pg_catalog.regclass
  UNION SELECT c.relnamespace FROM direct_dep d JOIN pg_catalog.pg_class c ON c.oid=d.refobjid
    WHERE d.refclassid='pg_catalog.pg_class'::pg_catalog.regclass
)
SELECT n.oid,n.nspname,n.nspowner,n.nspacl,
       r.rolname AS owner_name,r.rolsuper,r.rolinherit,r.rolcanlogin,r.rolbypassrls
FROM namespaces d JOIN pg_catalog.pg_namespace n ON n.oid=d.oid
JOIN pg_catalog.pg_roles r ON r.oid=n.nspowner;`;
}
const rows = required.map(parts => `(${parts.map(x => `'${x}'`).join(',')})`).join(',');
export const captureManagedPolicies = snapshot('before') + snapshotRoles('before') + snapshotNamespaces('before') + `
DO $ph_managed_policies$
BEGIN
 IF EXISTS (
   SELECT 1 FROM (VALUES ${rows}) AS r(s,t,p)
    WHERE NOT EXISTS (SELECT 1 FROM pg_temp.ph_managed_policy_before b
     WHERE (b.schema_name,b.table_name,b.policy_name)=(r.s,r.t,r.p) AND b.relrowsecurity)
 ) THEN RAISE EXCEPTION 'POWERHUB_STAGING_POLICY_BASELINE_MISSING';
 END IF;
END
$ph_managed_policies$;`;

export const assertManagedPoliciesUnchanged = snapshot('after') + snapshotRoles('after') + snapshotNamespaces('after') + `
DO $ph_managed_policies$
BEGIN
 IF EXISTS (
   (SELECT * FROM pg_temp.ph_managed_policy_before EXCEPT SELECT * FROM pg_temp.ph_managed_policy_after)
   UNION ALL
   (SELECT * FROM pg_temp.ph_managed_policy_after EXCEPT SELECT * FROM pg_temp.ph_managed_policy_before)
 ) THEN RAISE EXCEPTION 'POWERHUB_STAGING_POLICY_CHANGED';
 END IF;
 IF EXISTS (
   (SELECT * FROM pg_temp.ph_managed_policy_roles_before EXCEPT SELECT * FROM pg_temp.ph_managed_policy_roles_after)
   UNION ALL
   (SELECT * FROM pg_temp.ph_managed_policy_roles_after EXCEPT SELECT * FROM pg_temp.ph_managed_policy_roles_before)
 ) THEN RAISE EXCEPTION 'POWERHUB_STAGING_POLICY_ROLE_CHANGED';
 END IF;
 IF EXISTS (
   (SELECT * FROM pg_temp.ph_managed_policy_namespaces_before EXCEPT SELECT * FROM pg_temp.ph_managed_policy_namespaces_after)
   UNION ALL
   (SELECT * FROM pg_temp.ph_managed_policy_namespaces_after EXCEPT SELECT * FROM pg_temp.ph_managed_policy_namespaces_before)
 ) THEN RAISE EXCEPTION 'POWERHUB_STAGING_POLICY_NAMESPACE_CHANGED';
 END IF;
END
$ph_managed_policies$;`;
