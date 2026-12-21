// Compare two outputs of the catalog-only probe; this never connects to a database.
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

const digestPattern = /^[a-f0-9]{64}$/;
const kinds = ['foreign_key', 'relation', 'routine', 'routine_detail', 'trigger'];
const allowed = new Set([...kinds, 'missing_routine']);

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
  return { summary, definitions };
}

export function compareProbes(reference, target) {
  const signatures = [...new Set([...reference.definitions.keys(), ...target.definitions.keys()])].sort();
  const routines = signatures.map(signature => {
    const a = reference.definitions.get(signature), b = target.definitions.get(signature);
    return { signature, status: a === undefined ? 'target_only'
      : b === undefined ? 'reference_only' : a === b ? 'identical' : 'different' };
  });
  const catalog = kinds.filter(kind => kind !== 'routine_detail').map(kind => {
    const a = reference.summary.get(kind), b = target.summary.get(kind);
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
