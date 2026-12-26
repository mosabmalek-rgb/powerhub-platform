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
const name = 'chat_conversation_receive';
const relation = 'realtime.messages';
const original = `CREATE POLICY ${name} ON ${relation} USING (public.ph_scope(id));`;
const batch = sql => `BEGIN;\n${captureManagedPolicies}\n${sql}\n${assertManagedPoliciesUnchanged}\nCOMMIT;`;
export const cases = {
  seed,
  positive: batch(`CREATE TABLE public.ph_positive_marker(id integer);
    ALTER TABLE public.ph_member ADD COLUMN unused text;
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
  missing: `BEGIN; DROP POLICY ${name} ON ${relation}; ${captureManagedPolicies} COMMIT;`,
  verify: `SELECT to_regclass('public.ph_positive_marker') IS NOT NULL AND
    to_regclass('public.ph_rejected_marker') IS NULL AND
    (SELECT count(*) FROM pg_catalog.pg_policy WHERE polrelid IN ('realtime.messages'::regclass,'storage.objects'::regclass))=7
    AND (SELECT count(*) FROM pg_class WHERE oid IN ('realtime.messages'::regclass,'storage.objects'::regclass) AND relrowsecurity)=2;`,
};
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  if (!Object.hasOwn(cases, process.argv[2])) throw new Error('Unknown policy rehearsal fixture');
  process.stdout.write(cases[process.argv[2]] + '\n');
}
