import test from 'node:test';
import assert from 'node:assert/strict';
import { compareTargetReadiness } from './pr359-cba-compare-target-readiness.mjs';

const relationKeys = [
  'public.powerhub_payment_completion_events_v2', 'public.powerhub_payment_completion_targets_v2',
  'public.notification_messages', 'public.financial_gl_entries', 'public.financial_gl_lines',
  'powerhub_private.cba_offline_reading_device_fences',
];
const routineKeys = [
  'public.powerhub_cba_reserve_offline_reading_device(uuid,uuid,timestamptz,timestamptz)',
  'public.powerhub_http_rate_limit_consume(text,text,integer,integer)',
  'public.powerhub_guard_locked_financial_settlement()',
];
const fixture = () => ({
  format: 'powerhub-cba-target-catalog-readiness-v1', serverVersionNum: 170006,
  snapshotReadOnly: true, catalogInputsPresent: true, producerAttemptUuidPresent: true,
  relations: Object.fromEntries(relationKeys.map(k => [k, { present: true, rls: true }])),
  routines: Object.fromEntries(routineKeys.map(k => [k, { present: true, securityDefiner: true,
    definitionSha256: 'a'.repeat(64), bodySha256: 'b'.repeat(64),
    executeRoles: { anon: false, authenticated: false, service_role: true } }])),
  extensions: { pg_net: '0.19.5' },
  managedRealtime: { overloads: 1, definition_sha256: ['c'.repeat(64)] },
  session: { directPostgres: true, superuser: false, bypassRls: true, cronLauncherOff: true,
    cronLauncherSettingObserved: true },
  appDatabasePairingVerified: false, hostedCompatibilityApproved: false, restoreOrReleaseAuthorized: false,
});

test('matching catalog and differing observation context confer no authorization', () => {
  const candidate = fixture(), target = fixture();
  target.serverVersionNum = 170007;
  target.session.cronLauncherOff = false;
  const result = compareTargetReadiness(candidate, target);
  assert.deepEqual(result.differences, []);
  assert.equal(result.inspectedCatalogFieldsMatch, true);
  for (const key of ['appDatabasePairingVerified', 'hostedCompatibilityApproved', 'restoreOrReleaseAuthorized'])
    assert.equal(result[key], false);
});

test('missing inputs, changed grants, RLS and dependencies are visible separately', () => {
  const candidate = fixture(), target = fixture();
  target.serverVersionNum = 180001;
  target.relations[relationKeys[0]] = { present: false, rls: false };
  target.relations[relationKeys[1]].rls = false;
  target.producerAttemptUuidPresent = target.catalogInputsPresent = false;
  target.routines[routineKeys[0]] = { present: false, securityDefiner: false, definitionSha256: null,
    bodySha256: null, executeRoles: {} };
  target.routines[routineKeys[1]].executeRoles.anon = true;
  target.routines[routineKeys[1]].bodySha256 = 'd'.repeat(64);
  target.managedRealtime = { overloads: 0, definition_sha256: null };
  delete target.extensions.pg_net;
  assert.deepEqual(compareTargetReadiness(candidate, target).differences, [
    'postgresMajor', 'producerAttemptUuidPresent', `relation:${relationKeys[0]}:present`,
    `relation:${relationKeys[1]}:rls`, `routine:${routineKeys[0]}:present`,
    `routine:${routineKeys[1]}:bodySha256`, `routine:${routineKeys[1]}:execute:anon`,
    'extension:pg_net', 'managedRealtime.overloads', 'managedRealtime.definitionSha256',
  ]);
});

test('incomplete, inconsistent and elevated snapshots fail closed', () => {
  for (const mutate of [
    t => { delete t.relations[relationKeys[0]]; },
    t => { delete t.routines[routineKeys[0]].executeRoles.anon; },
    t => { t.routines[routineKeys[0]].bodySha256 = 'truncated'; },
    t => { t.catalogInputsPresent = false; },
    t => { t.restoreOrReleaseAuthorized = true; },
    t => { t.snapshotReadOnly = false; },
    t => { t.managedRealtime.overloads = 2; },
    t => { t.session.cronLauncherSettingObserved = false; },
  ]) {
    const target = fixture();
    mutate(target);
    assert.throws(() => compareTargetReadiness(fixture(), target), /^Error: target: invalid/);
  }
  const candidate = fixture();
  candidate.session.cronLauncherOff = false;
  assert.throws(() => compareTargetReadiness(candidate, fixture()), /isolated restore evidence required/);
});

const v2Fixture = () => ({
  ...fixture(), format: 'powerhub-cba-target-catalog-readiness-v2',
  extensions: { pg_net: '0.19.5', pg_trgm: '1.6' },
  extensionSchemas: { pg_net: 'extensions', pg_trgm: 'extensions' },
});

test('equal extension versions do not hide a different managed extension namespace', () => {
  const candidate = v2Fixture(), target = v2Fixture();
  target.extensionSchemas.pg_trgm = 'public';
  const result = compareTargetReadiness(candidate, target);
  assert.deepEqual(result.differences, ['extensionSchema:pg_trgm']);
  assert.equal(result.inspectedCatalogFieldsMatch, false);
  assert.deepEqual(result.managedPgTrgmPlacement, { candidate: 'MATCH', target: 'MISMATCH' });
  assert.equal(result.hostedCompatibilityApproved, false);
});

test('v2 independently restored prerequisite cannot be omitted on both sides', () => {
  const candidate = v2Fixture(), target = v2Fixture();
  for (const snapshot of [candidate, target]) {
    delete snapshot.extensions.pg_trgm;
    delete snapshot.extensionSchemas.pg_trgm;
  }
  assert.throws(() => compareTargetReadiness(candidate, target), /pg_trgm placement/);
});

test('legacy target placement is unverified, not presumed wrong or equal', () => {
  const target = fixture();
  target.extensions.pg_trgm = '1.6';
  const result = compareTargetReadiness(v2Fixture(), target);
  assert.deepEqual(result.differences, []);
  assert.deepEqual(result.managedPgTrgmPlacement, { candidate: 'MATCH', target: 'UNVERIFIED' });
  assert.equal(result.extensionSchemaComparisonComplete, false);
  assert.equal(compareTargetReadiness(v2Fixture(), v2Fixture()).extensionSchemaComparisonComplete, true);
  assert.equal(result.hostedCompatibilityApproved, false);
});

test('v2 namespace and version catalogs must describe exactly the same extensions', () => {
  const target = v2Fixture();
  delete target.extensionSchemas.pg_trgm;
  assert.throws(() => compareTargetReadiness(v2Fixture(), target), /incomplete extensionSchemas/);
});
