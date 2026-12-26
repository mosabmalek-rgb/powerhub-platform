import { pathToFileURL } from 'node:url';
// Synthetic PostgreSQL fixtures only. No hosted connection information.
import { captureManagedPolicies, assertManagedPoliciesUnchanged } from './pr359-cba-staging-policy-atomic.mjs';

export const seed = `
CREATE SCHEMA realtime;
CREATE SCHEMA storage;
CREATE TABLE realtime.messages(id integer);
CREATE TABLE storage.objects(id integer);
CREATE TABLE public.ph_member(id integer, enabled boolean);
ALTER TABLE public.ph_member ENABLE ROW LEVEL SECURITY;
CREATE POLICY ph_member_lookup ON public.ph_member USING (enabled);
ALTER TABLE realtime.messages ENABLE ROW LEVEL SECURITY;
ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY;
CREATE FUNCTION public.ph_scope(integer) RETURNS boolean LANGUAGE sql AS 'SELECT $1 > 0';
${['chat_conversation_receive','chat_conversation_send','chat_support_receive_conversation',
'chat_support_send_conversation','chat_user_notification_receive','powerhub_delta_revision_receive']
.map(id => `CREATE POLICY ${id} ON realtime.messages USING (public.ph_scope(id));`).join('\n')}
CREATE POLICY chat_storage_select_conversation_access ON storage.objects USING (public.ph_scope(id) AND EXISTS (SELECT 1 FROM public.ph_member m WHERE m.id=objects.id AND m.enabled));
`;
// PostgreSQL roles are cluster-wide. Only the dedicated role rehearsal uses
// this augmentation; A2/A4 reuse the role-free seed in other databases.
const roleSeed = seed + `
CREATE ROLE ph_fixture_policy_user NOLOGIN;
CREATE ROLE ph_fixture_policy_parent NOLOGIN;
CREATE ROLE ph_fixture_policy_unrelated NOLOGIN;
GRANT ph_fixture_policy_parent TO ph_fixture_policy_user WITH INHERIT FALSE;
ALTER POLICY chat_storage_select_conversation_access ON storage.objects TO ph_fixture_policy_user;
CREATE SCHEMA ph_policy_routine_schema;
CREATE SCHEMA ph_policy_unrelated_schema;
CREATE FUNCTION ph_policy_routine_schema.ph_guard(integer) RETURNS boolean LANGUAGE sql AS 'SELECT $1 >= 0';
ALTER POLICY chat_storage_select_conversation_access ON storage.objects
  USING (ph_policy_routine_schema.ph_guard(id) AND EXISTS (SELECT 1 FROM public.ph_member m WHERE m.id=objects.id AND m.enabled));

`;
const name = 'chat_conversation_receive';
const relation = 'realtime.messages';
const original = `CREATE POLICY ${name} ON ${relation} USING (public.ph_scope(id));`;
const batch = sql => `BEGIN;\n${captureManagedPolicies}\n${sql}\n${assertManagedPoliciesUnchanged}\nCOMMIT;`;
export const cases = {
  seed,
  roleSeed,
  positive: batch(`CREATE TABLE public.ph_positive_marker(id integer);
    ALTER TABLE public.ph_member ADD COLUMN unused text;
    ALTER ROLE ph_fixture_policy_unrelated NOINHERIT;
    GRANT USAGE ON SCHEMA ph_policy_unrelated_schema TO ph_fixture_policy_user;
    CREATE OR REPLACE FUNCTION public.ph_scope(integer) RETURNS boolean LANGUAGE sql AS 'SELECT $1 > 0';`),
  removed: batch(`CREATE TABLE public.ph_rejected_marker(id integer); DROP POLICY ${name} ON ${relation};`),
  replaced: batch(`CREATE TABLE public.ph_rejected_marker(id integer); DROP POLICY ${name} ON ${relation}; ${original}`),
  altered: batch(`CREATE TABLE public.ph_rejected_marker(id integer); ALTER POLICY ${name} ON ${relation} USING (id<5);`),
  disabled: batch(`CREATE TABLE public.ph_rejected_marker(id integer); ALTER TABLE ${relation} DISABLE ROW LEVEL SECURITY;`),
  helperBody: batch(`CREATE TABLE public.ph_rejected_marker(id integer);
    CREATE OR REPLACE FUNCTION public.ph_scope(integer) RETURNS boolean LANGUAGE sql AS 'SELECT true';`),
  helperConfig: batch(`CREATE TABLE public.ph_rejected_marker(id integer);
    ALTER FUNCTION public.ph_scope(integer) SET search_path TO pg_catalog;`),
  helperAcl: batch(`CREATE TABLE public.ph_rejected_marker(id integer);
    REVOKE EXECUTE ON FUNCTION public.ph_scope(integer) FROM PUBLIC;`),
  relationAcl: batch(`CREATE TABLE public.ph_rejected_marker(id integer);
    GRANT SELECT ON public.ph_member TO PUBLIC;`),
  columnAcl: batch(`CREATE TABLE public.ph_rejected_marker(id integer);
    GRANT SELECT (enabled) ON public.ph_member TO PUBLIC;`),
  referencedPolicy: batch(`CREATE TABLE public.ph_rejected_marker(id integer);
    ALTER POLICY ph_member_lookup ON public.ph_member USING (false);`),
  roleMembershipOption: batch(`CREATE TABLE public.ph_rejected_marker(id integer);
    GRANT ph_fixture_policy_parent TO ph_fixture_policy_user WITH INHERIT TRUE;`),
  roleInheritedEdge: batch(`CREATE TABLE public.ph_rejected_marker(id integer);
    GRANT ph_fixture_policy_unrelated TO ph_fixture_policy_parent;`),
  roleInheritedAttribute: batch(`CREATE TABLE public.ph_rejected_marker(id integer);
    ALTER ROLE ph_fixture_policy_parent BYPASSRLS;`),
  namespaceManaged: batch(`CREATE TABLE public.ph_rejected_marker(id integer);
    GRANT USAGE ON SCHEMA storage TO ph_fixture_policy_user;`),
  namespaceDirectRelation: batch(`CREATE TABLE public.ph_rejected_marker(id integer);
    REVOKE USAGE ON SCHEMA public FROM PUBLIC;`),
  namespaceDirectRoutine: batch(`CREATE TABLE public.ph_rejected_marker(id integer);
    GRANT USAGE ON SCHEMA ph_policy_routine_schema TO ph_fixture_policy_user;`),
  namespaceOwner: batch(`CREATE TABLE public.ph_rejected_marker(id integer);
    ALTER SCHEMA ph_policy_routine_schema OWNER TO ph_fixture_policy_parent;`),
  missing: `BEGIN; DROP POLICY ${name} ON ${relation}; ${captureManagedPolicies} COMMIT;`,
  verify: `SELECT to_regclass('public.ph_positive_marker') IS NOT NULL AND
    to_regclass('public.ph_rejected_marker') IS NULL AND
    (SELECT count(*) FROM pg_catalog.pg_policy WHERE polrelid IN ('realtime.messages'::regclass,'storage.objects'::regclass))=7
    AND EXISTS (SELECT 1 FROM pg_auth_members WHERE member='ph_fixture_policy_user'::regrole AND roleid='ph_fixture_policy_parent'::regrole AND NOT inherit_option)
    AND NOT EXISTS (SELECT 1 FROM pg_auth_members WHERE member='ph_fixture_policy_parent'::regrole AND roleid='ph_fixture_policy_unrelated'::regrole)
    AND NOT (SELECT rolbypassrls FROM pg_roles WHERE oid='ph_fixture_policy_parent'::regrole)
    AND NOT has_schema_privilege('ph_fixture_policy_user','storage','USAGE')
    AND has_schema_privilege('ph_fixture_policy_user','public','USAGE')
    AND NOT has_schema_privilege('ph_fixture_policy_user','ph_policy_routine_schema','USAGE')
    AND has_schema_privilege('ph_fixture_policy_user','ph_policy_unrelated_schema','USAGE')
    AND (SELECT nspowner FROM pg_namespace WHERE nspname='ph_policy_routine_schema')='postgres'::regrole
    AND (SELECT count(*) FROM pg_class WHERE oid IN ('realtime.messages'::regclass,'storage.objects'::regclass) AND relrowsecurity)=2;`,
};
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  if (!Object.hasOwn(cases, process.argv[2])) throw new Error('Unknown policy rehearsal fixture');
  process.stdout.write(cases[process.argv[2]] + '\n');
}
