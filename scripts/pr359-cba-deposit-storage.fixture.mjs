import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { cases as a2 } from './pr359-cba-a2-inert-staging-foundation.fixture.mjs';
import { captureManagedPolicies, assertManagedPoliciesUnchanged } from './pr359-cba-staging-policy-atomic.mjs';

// Synthetic rehearsal only. Never emit candidate writers, policies, ACL grants or triggers.
const source = readFileSync(new URL('../supabase/tests/fixtures/pr359_cba_deposit_reconciliation_candidate_20261210.sql', import.meta.url), 'utf8');
const pins = [
  ['receipt_corrections', 6, 'd7ebbe134241a6eb7ca2e446573838e93ece41bc0c571ad867ffa8a3e5c4736c'],
  ['refund_recoveries', 6, 'a7873d5a8aa4b994189ce41543511e880f5ef256482cb5fcdbadaacbf372e653'],
  ['application_corrections', 4, '98bc8cac0625e0b7f1a222be27683a0ba673c799cce61d0aff2e71ed14d0e9c7'],
  ['application_lot_restorations', 4, 'cd8ae20d3c7022a189a3f7f56d1f53cbbf3f37a7f909f9cef20a8d725681e71c'],
  ['application_executions', 2, '41c02cc9016cbbbac82b59f9aa9de5fa21c1c0021b1c23af7dfe71c36aa856bc'],
].map(([suffix, fks, sha]) => ({ name: 'public.financial_deposit_' + suffix + '_cba', fks, sha }));

const ddl = pins.map(({name, sha}) => {
  const start = source.indexOf('CREATE TABLE ' + name + ' (\n');
  const end = source.indexOf('\n);', start);
  const definition = source.slice(start, end + 3);
  if (start < 0 || end < 0 || createHash('sha256').update(definition).digest('hex') !== sha) {
    throw new Error('Unexpected deposit storage source definition: ' + name);
  }
  return `${definition}
ALTER TABLE ${name} ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE ${name} FROM PUBLIC, anon, authenticated, service_role;`;
}).join('\n');

const parents = ['billing_adjustments', 'financial_gl_entries', 'invoices', 'payments',
  'subscriber_balance_ledger', 'users'].map(n => 'public.' + n);
const values = pins.map(({name, fks}) => "('" + name + "'," + fks + ")").join(',');
const verify = `
SELECT bool_and(c.oid IS NOT NULL AND c.relkind='r' AND c.relrowsecurity
 AND NOT EXISTS (SELECT FROM pg_policy WHERE polrelid=c.oid)
 AND NOT EXISTS (SELECT FROM pg_trigger WHERE tgrelid=c.oid AND NOT tgisinternal)
 AND NOT EXISTS (SELECT FROM aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) acl
                 WHERE acl.grantee<>c.relowner)
 AND NOT EXISTS (SELECT FROM pg_attribute a WHERE a.attrelid=c.oid AND a.attacl IS NOT NULL)
 AND NOT EXISTS (SELECT FROM
     (VALUES ('anon'),('authenticated'),('service_role')) AS app(role)
     WHERE pg_has_role(app.role,c.relowner,'USAGE')
        OR has_table_privilege(app.role,c.oid,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER'))
 AND (SELECT count(*) FROM pg_constraint fk WHERE fk.conrelid=c.oid AND fk.contype='f')=v.fks
 AND NOT EXISTS (SELECT FROM pg_constraint fk WHERE fk.conrelid=c.oid AND fk.contype='f'
                 AND (NOT fk.convalidated OR fk.condeferrable OR fk.condeferred
                      OR fk.confupdtype<>'a' OR fk.confdeltype<>'a')))
FROM (VALUES ${values}) v(name,fks)
LEFT JOIN pg_class c ON c.oid=to_regclass(v.name)`;
function fragment(database, late = '') {
 if (!['ph_cba_deposit_storage_test','ph_a2_a4_staging_test'].includes(database)) throw new Error('Invalid disposable fixture database');
 return `
DO $fixture_guard$
BEGIN
  IF current_database()<>'${database}' OR current_user<>'postgres'
     OR to_regclass('public.ph_synthetic_deposit_storage_marker') IS NULL
  THEN RAISE EXCEPTION 'POWERHUB_DEPOSIT_STORAGE_FIXTURE_ONLY'; END IF;
  IF NOT pg_try_advisory_xact_lock(735130358,34821)
  THEN RAISE EXCEPTION 'POWERHUB_DEPOSIT_STORAGE_INSTALLER_BUSY'; END IF;
  -- All FK parents locked before the first child is created. Busy writers fail closed.
  LOCK TABLE ${parents.join(', ')} IN SHARE ROW EXCLUSIVE MODE NOWAIT;
END $fixture_guard$;
${ddl}
${late}
DO $verify$ BEGIN
 IF (${verify}) IS DISTINCT FROM true THEN RAISE EXCEPTION 'POWERHUB_DEPOSIT_STORAGE_NOT_INERT'; END IF;
END $verify$;`;
}
const install = (late = '') => `BEGIN;
SET LOCAL search_path=pg_catalog;
SET LOCAL statement_timeout='15s';
SET LOCAL lock_timeout='2s';
${captureManagedPolicies}
${fragment('ph_cba_deposit_storage_test', late)}
${assertManagedPoliciesUnchanged}
COMMIT;`;
export const combinedDepositStorage = fragment('ph_a2_a4_staging_test');
export const depositParentSeed = `
CREATE TABLE public.ph_synthetic_deposit_storage_marker(id integer PRIMARY KEY);
ALTER TABLE public.payments ADD PRIMARY KEY (id);
CREATE TABLE public.financial_gl_entries(id bigint, tenant_id bigint, site_id bigint, UNIQUE(id,tenant_id,site_id));
${parents.filter(n=>!n.endsWith('.payments')&&!n.endsWith('.financial_gl_entries')).map(n=>`CREATE TABLE ${n}(id bigint PRIMARY KEY);`).join('\n')}
`;
export const noDepositStorage = `NOT EXISTS(SELECT FROM (VALUES ${values}) v(name,fks) WHERE to_regclass(v.name) IS NOT NULL)`;

export const cases = {
  seed: a2.seed + depositParentSeed,
  install: install(),
  latePolicy: install('DROP POLICY chat_conversation_receive ON realtime.messages;'),
  lateAcl: install('GRANT SELECT ON public.financial_deposit_application_executions_cba TO service_role;'),
  removeParentKey: 'ALTER TABLE public.financial_gl_entries DROP CONSTRAINT financial_gl_entries_id_tenant_id_site_id_key;',
  restoreParentKey: 'ALTER TABLE public.financial_gl_entries ADD UNIQUE(id,tenant_id,site_id);',
  verifyInstalled: verify + ';',
  verifyRolledBack: `SELECT ${noDepositStorage}
    AND EXISTS(SELECT FROM pg_policy WHERE polrelid='realtime.messages'::regclass AND polname='chat_conversation_receive')
    AND EXISTS(SELECT FROM public.payments WHERE id=2);`,
  holdParentWriter: "BEGIN; SET LOCAL application_name='ph-deposit-parent-writer'; LOCK TABLE public.financial_gl_entries IN ROW EXCLUSIVE MODE; SELECT pg_sleep(5); ROLLBACK;",
};
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  if (!Object.hasOwn(cases, process.argv[2])) throw new Error('Unknown deposit storage fixture case');
  process.stdout.write(cases[process.argv[2]] + '\n');
}
