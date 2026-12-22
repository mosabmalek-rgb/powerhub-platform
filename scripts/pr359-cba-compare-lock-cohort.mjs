// Compare two outputs of the catalog-only probe; this never connects to a database.
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { pathToFileURL } from 'node:url';

const digestPattern = /^[a-f0-9]{64}$/;
const kinds = ['foreign_key', 'relation', 'routine', 'routine_detail', 'trigger'];
const incomingKind = 'incoming_external_foreign_key';
const allowed = new Set([...kinds, incomingKind, 'missing_routine']);

// Match jsonb_agg(... ORDER BY identity COLLATE "C")::text in the probe.
export function routineDetailDigest(pairs) {
  const ordered = [...pairs].sort((a,b) => Buffer.compare(Buffer.from(a[0]), Buffer.from(b[0])));
  const canonical = '[' + ordered.map(([signature, digest]) =>
    '[' + JSON.stringify(signature) + ', {"digest": ' + JSON.stringify(digest) + '}]').join(', ') + ']';
  return createHash('sha256').update(canonical, 'utf8').digest('hex');
}

export function readProbe(input) {
  const content = input.trim();
  const rows = content.startsWith('[') ? JSON.parse(content) : content.split(/\r?\n/).map(line => {
    const fields = line.split('|');
    if (fields.length !== 4) throw new Error('Invalid catalog probe line');
    const [kind, objects, digest, detail] = fields;
    return { kind, objects: Number(objects), digest, detail: detail ? JSON.parse(detail) : null };
  });
  if (!Array.isArray(rows)) throw new Error('Expected catalog probe rows');
  const summary = new Map();
  for (const {kind, objects, digest, detail} of rows) {
    if (!allowed.has(kind) || summary.has(kind) || !Number.isSafeInteger(objects) ||
        objects < 1 || typeof digest !== 'string' || !digestPattern.test(digest)) {
      throw new Error('Invalid or duplicate catalog probe row');
    }
    summary.set(kind, {objects, digest, detail});
  }
  if (kinds.some(kind => !summary.has(kind))) throw new Error('Incomplete catalog probe');
  const routines = summary.get('routine');
  const detail = summary.get('routine_detail');
  if (routines.objects !== detail.objects || routines.digest !== detail.digest ||
      !Array.isArray(detail.detail) || detail.detail.length !== detail.objects) {
    throw new Error('Routine detail does not match summary');
  }
  const definitions = new Map();
  for (const pair of detail.detail) {
    if (!Array.isArray(pair) || pair.length !== 2 || typeof pair[0] !== 'string' ||
        !/^[a-z][a-z0-9_]*\(.*\)$/.test(pair[0]) || definitions.has(pair[0]) ||
        typeof pair[1] !== 'string' || !digestPattern.test(pair[1])) {
      throw new Error('Invalid or duplicate routine signature');
    }
    definitions.set(...pair);
  }
  if (routineDetailDigest([...definitions]) !== routines.digest) throw new Error('Routine detail digest mismatch');
  return { summary, definitions };
}

export function verifyRestoredLockCohort(input) {
  const {summary, definitions} = readProbe(input);
  if (summary.size !== 6 || !summary.has(incomingKind) || summary.get('relation').objects !== 14 ||
      summary.get('relation').detail !== null || definitions.size < 10 ||
      ['routine','foreign_key','trigger',incomingKind].some(kind => summary.get(kind).detail !== null)) {
    throw new Error('Incomplete restored lock cohort');
  }
  return {scope:'restored catalog fingerprints only',relations:14,routines:definitions.size,
    routineDigest:summary.get('routine').digest,triggerDefinitions:summary.get('trigger').objects,
    foreignKeys:summary.get('foreign_key').objects,incomingExternalForeignKeys:summary.get(incomingKind).objects,hostedCompatibilityApproved:false,globalOrderApproved:false};
}

export function compareProbes(reference, target) {
  const signatures = [...new Set([...reference.definitions.keys(), ...target.definitions.keys()])].sort();
  const routines = signatures.map(signature => {
    const a = reference.definitions.get(signature), b = target.definitions.get(signature);
    return { signature, status: a === undefined ? 'target_only'
      : b === undefined ? 'reference_only' : a === b ? 'identical' : 'different' };
  });
  const scope = [...kinds.filter(kind => kind !== 'routine_detail'), incomingKind];
  const catalog = scope.filter(kind => kind !== incomingKind || reference.summary.has(kind) || target.summary.has(kind)).map(kind => {
    const a = reference.summary.get(kind), b = target.summary.get(kind);
    if (!a || !b) return {kind,referenceObjects:a?.objects??null,targetObjects:b?.objects??null,identical:false};
    return { kind, referenceObjects: a.objects, targetObjects: b.objects,
      identical: a.objects === b.objects && a.digest === b.digest };
  });
  return { catalog, routines, hostedCompatibilityApproved: false, globalOrderApproved: false };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [reference, target, ...rest] = process.argv.slice(2);
  if (!reference || !target || rest.length) throw new Error('Usage: compare-lock-cohort <reference-probe> <target-probe>');
  console.log(JSON.stringify(compareProbes(readProbe(readFileSync(reference, 'utf8')),
    readProbe(readFileSync(target, 'utf8'))), null, 2));
}
