import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

const relations = [
  'public.powerhub_payment_completion_events_v2',
  'public.powerhub_payment_completion_targets_v2',
  'public.notification_messages',
  'public.financial_gl_entries',
  'public.financial_gl_lines',
  'powerhub_private.cba_offline_reading_device_fences',
];
const routines = [
  'public.powerhub_cba_reserve_offline_reading_device(uuid,uuid,timestamptz,timestamptz)',
  'public.powerhub_http_rate_limit_consume(text,text,integer,integer)',
  'public.powerhub_guard_locked_financial_settlement()',
];
const extensions = ['pg_net', 'pg_cron', 'pg_trgm', 'pgcrypto', 'uuid-ossp', 'supabase_vault'];
const roles = ['anon', 'authenticated', 'service_role'];
const session = ['directPostgres', 'superuser', 'bypassRls', 'cronLauncherOff', 'cronLauncherSettingObserved'];
const forbidden = ['appDatabasePairingVerified', 'hostedCompatibilityApproved', 'restoreOrReleaseAuthorized'];
const formatV1 = 'powerhub-cba-target-catalog-readiness-v1';
const formatV2 = 'powerhub-cba-target-catalog-readiness-v2';
const flag = v => typeof v === 'boolean';
const digest = v => typeof v === 'string' && /^[a-f0-9]{64}$/.test(v);
const object = v => !!v && typeof v === 'object' && !Array.isArray(v);
const hasKeys = (v, keys) => object(v) && Object.keys(v).length === keys.length
  && keys.every(k => Object.hasOwn(v, k));

function validate(v, label) {
  function need(ok, field) {
    if (!ok) throw new Error(`${label}: invalid or incomplete ${field}`);
  }
  const hasExtensionSchemas = v?.format === formatV2;
  need(hasKeys(v, ['format', 'serverVersionNum', 'snapshotReadOnly', 'catalogInputsPresent',
    'producerAttemptUuidPresent', 'relations', 'routines', 'extensions', ...(hasExtensionSchemas ? ['extensionSchemas'] : []), 'managedRealtime', 'session', ...forbidden]), 'snapshot');
  need((v.format === formatV1 || hasExtensionSchemas) && v.snapshotReadOnly === true && forbidden.every(k => v[k] === false), 'provenance flags');
  need(Number.isSafeInteger(v.serverVersionNum) && v.serverVersionNum >= 100000, 'serverVersionNum');
  need(flag(v.producerAttemptUuidPresent), 'producerAttemptUuidPresent');
  need(hasKeys(v.relations, relations), 'relations');
  for (const k of relations) {
    const r = v.relations[k];
    need(hasKeys(r, ['present', 'rls']) && flag(r.present) && flag(r.rls) && (r.present || !r.rls), k);
  }
  need(!v.producerAttemptUuidPresent || v.relations['public.notification_messages'].present, 'producer column relation');
  need(hasKeys(v.routines, routines), 'routines');
  for (const k of routines) {
    const r = v.routines[k];
    need(hasKeys(r, ['present', 'securityDefiner', 'definitionSha256', 'bodySha256', 'executeRoles'])
      && flag(r.present) && flag(r.securityDefiner), k);
    need(r.present
      ? digest(r.definitionSha256) && digest(r.bodySha256) && hasKeys(r.executeRoles, roles)
        && roles.every(role => flag(r.executeRoles[role]))
      : r.definitionSha256 === null && r.bodySha256 === null && !r.securityDefiner
        && hasKeys(r.executeRoles, []), k);
  }
  need(v.catalogInputsPresent === (v.producerAttemptUuidPresent
    && relations.every(k => v.relations[k].present) && routines.every(k => v.routines[k].present)), 'catalogInputsPresent');
  need(object(v.extensions) && Object.entries(v.extensions)
    .every(([k, x]) => extensions.includes(k) && typeof x === 'string' && x.length > 0), 'extensions');
  if (hasExtensionSchemas) need(hasKeys(v.extensionSchemas, Object.keys(v.extensions))
    && Object.values(v.extensionSchemas).every(s => typeof s === 'string' && s.length > 0), 'extensionSchemas');
  const m = v.managedRealtime;
  need(hasKeys(m, ['overloads', 'definition_sha256']) && Number.isSafeInteger(m.overloads) && m.overloads >= 0
    && (m.overloads === 0 ? m.definition_sha256 === null
      : Array.isArray(m.definition_sha256) && m.definition_sha256.length === m.overloads
        && m.definition_sha256.every(digest)), 'managedRealtime');
  need(hasKeys(v.session, session) && session.every(k => flag(v.session[k]))
    && (!v.session.cronLauncherOff || v.session.cronLauncherSettingObserved), 'session');
}

export function verifyRestoredTargetReadiness(candidate) {
  validate(candidate, 'candidate');
  if (candidate.format === formatV2 && candidate.extensionSchemas.pg_trgm !== 'extensions') {
    throw new Error('candidate: restored pg_trgm placement in extensions required');
  }
  if (!candidate.catalogInputsPresent || !candidate.session.cronLauncherOff) {
    throw new Error('candidate: complete isolated restore evidence required');
  }
}

export function compareTargetReadiness(candidate, target) {
  verifyRestoredTargetReadiness(candidate);
  validate(target, 'target');
  const differences = [];
  const record = (field, a, b) => { if (a !== b) differences.push(field); };
  record('postgresMajor', Math.floor(candidate.serverVersionNum / 10000), Math.floor(target.serverVersionNum / 10000));
  record('producerAttemptUuidPresent', candidate.producerAttemptUuidPresent, target.producerAttemptUuidPresent);
  for (const k of relations) {
    const a = candidate.relations[k], b = target.relations[k];
    record(`relation:${k}:present`, a.present, b.present);
    if (b.present) record(`relation:${k}:rls`, a.rls, b.rls);
  }
  for (const k of routines) {
    const a = candidate.routines[k], b = target.routines[k];
    record(`routine:${k}:present`, a.present, b.present);
    if (!b.present) continue;
    for (const f of ['securityDefiner', 'definitionSha256', 'bodySha256']) record(`routine:${k}:${f}`, a[f], b[f]);
    for (const role of roles) record(`routine:${k}:execute:${role}`, a.executeRoles[role], b.executeRoles[role]);
  }
  for (const k of extensions) record(`extension:${k}`, candidate.extensions[k], target.extensions[k]);
  const extensionSchemaComparisonComplete = candidate.format === formatV2 && target.format === formatV2;
  if (extensionSchemaComparisonComplete) {
    for (const k of extensions) record(`extensionSchema:${k}`, candidate.extensionSchemas[k], target.extensionSchemas[k]);
  }
  const pgTrgmPlacement = snapshot => snapshot.format !== formatV2 ? 'UNVERIFIED'
    : snapshot.extensionSchemas.pg_trgm === 'extensions' ? 'MATCH' : 'MISMATCH';
  record('managedRealtime.overloads', candidate.managedRealtime.overloads, target.managedRealtime.overloads);
  record('managedRealtime.definitionSha256',
    JSON.stringify(candidate.managedRealtime.definition_sha256), JSON.stringify(target.managedRealtime.definition_sha256));
  return { catalogOnly: true, inspectedCatalogFieldsMatch: differences.length === 0, differences,
    // Session privilege and scheduler settings describe observation context, not schema parity.
    extensionSchemaComparisonComplete,
    managedPgTrgmPlacement: { candidate: pgTrgmPlacement(candidate), target: pgTrgmPlacement(target) },
    observation: { candidate: candidate.session, target: target.session },
    appDatabasePairingVerified: false, hostedCompatibilityApproved: false, restoreOrReleaseAuthorized: false };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    if (process.argv.length !== 4) throw new Error('usage: node scripts/pr359-cba-compare-target-readiness.mjs candidate.json target.json');
    const [candidate, target] = process.argv.slice(2).map(file => JSON.parse(readFileSync(file, 'utf8')));
    const report = compareTargetReadiness(candidate, target);
    console.log(JSON.stringify(report, null, 2));
    if (!report.inspectedCatalogFieldsMatch || !report.extensionSchemaComparisonComplete) process.exitCode = 2;
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
