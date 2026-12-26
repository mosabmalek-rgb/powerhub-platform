// SQL fragments for a reviewed single-session in-place migration rehearsal.
// This is not a migration runner, does not connect, and must not select targets.
// Pin the direct routines as well as the policy: CREATE OR REPLACE can
// change access with the same OID and the same policy dependency rows.
// Pin effective catalog inputs to direct relation/column references without
// blocking unrelated additive columns or tracking table data/physical stats.
// This is not a census of transitive routine calls or role memberships.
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
const rows = required.map(parts => `(${parts.map(x => `'${x}'`).join(',')})`).join(',');
export const captureManagedPolicies = snapshot('before') + `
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

export const assertManagedPoliciesUnchanged = snapshot('after') + `
DO $ph_managed_policies$
BEGIN
 IF EXISTS (
   (SELECT * FROM pg_temp.ph_managed_policy_before EXCEPT SELECT * FROM pg_temp.ph_managed_policy_after)
   UNION ALL
   (SELECT * FROM pg_temp.ph_managed_policy_after EXCEPT SELECT * FROM pg_temp.ph_managed_policy_before)
 ) THEN RAISE EXCEPTION 'POWERHUB_STAGING_POLICY_CHANGED';
 END IF;
END
$ph_managed_policies$;`;
