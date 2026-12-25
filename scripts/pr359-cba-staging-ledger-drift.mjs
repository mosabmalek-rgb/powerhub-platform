import { readFileSync, readdirSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

const namePattern = /^[a-z0-9_]+$/i;
const filePattern = /^(\d{4}|\d{8}|\d{14})_([a-z0-9_]+)\.sql$/i;
const versionPattern = /^(\d{4}|\d{8}|\d{14})$/;

const append = (map, key, value) => map.set(key, [...(map.get(key) ?? []), value]);
const order = values => [...values].sort();

export function inspectStagingLedger(files, ledger) {
  if (!Array.isArray(files) || !files.length || !Array.isArray(ledger) || !ledger.length)
    throw new Error('Nonempty local inventory and Staging ledger required');
  const byVersion = new Map(), localByName = new Map(), remoteByVersion = new Map(), remoteByName = new Map();
  if (new Set(files).size !== files.length) throw new Error('Duplicate local filename');
  for (const file of order(files)) {
    const match = typeof file === 'string' && file.match(filePattern);
    if (!match) throw new Error('Malformed local migration file');
    const [, version, name] = match;
    append(byVersion, version, { version, name, file });
    append(localByName, name, file);
  }
  for (const row of ledger) {
    const { version, name } = row ?? {};
    if (typeof version !== 'string' || !versionPattern.test(version)
        || typeof name !== 'string' || !namePattern.test(name)
        || remoteByVersion.has(version)) throw new Error('Invalid or duplicate Staging migration identity');
    remoteByVersion.set(version, name);
    append(remoteByName, name, version);
  }
  const remoteVersions = order(remoteByVersion.keys());
  const lastTimestamp = remoteVersions.filter(v => v.length === 14).at(-1);
  if (!lastTimestamp) throw new Error('Missing dated entry in Staging ledger');
  const localVersions = order(byVersion.keys());
  const localMissingVersions = localVersions.filter(v => !remoteByVersion.has(v));
  const sameVersionDifferentName = localVersions.filter(v => remoteByVersion.has(v)
    && !byVersion.get(v).some(row => row.name === remoteByVersion.get(v)));
  const sameNameDifferentVersion = remoteVersions.flatMap(version => {
    const name = remoteByVersion.get(version);
    const localFiles = (localByName.get(name) ?? []).filter(f => !f.startsWith(version + '_'));
    return localFiles.length ? [{ version, name, localFiles }] : [];
  });
  const duplicates = map => order(map.keys()).filter(k => map.get(k).length > 1);
  const ambiguousLocalVersions = duplicates(byVersion);
  const ambiguousLocalNames = duplicates(localByName);
  const ambiguousRemoteNames = duplicates(remoteByName);
  const remoteOnlyVersions = remoteVersions.filter(v => !byVersion.has(v));
  const missingNotAfterWatermark = localMissingVersions.filter(v => v.length !== 14 || v <= lastTimestamp);
  const unverifiedNewerVersions = localMissingVersions.filter(v => v.length === 14 && v > lastTimestamp);
  const appendOnlyShape = [sameVersionDifferentName, sameNameDifferentVersion, ambiguousLocalVersions,
    ambiguousLocalNames, ambiguousRemoteNames, remoteOnlyVersions, missingNotAfterWatermark]
    .every(x => x.length === 0);
  return {
    format: 'powerhub-staging-ledger-drift-v1', localFiles: files.length, localVersions: byVersion.size,
    remoteVersions: remoteByVersion.size, lastTimestamp, sameVersionDifferentName, sameNameDifferentVersion,
    ambiguousLocalVersions, ambiguousLocalNames, ambiguousRemoteNames, remoteOnlyVersions, localMissingVersions,
    missingNotAfterWatermark, unverifiedNewerVersions, appendOnlyShape,
    // Matching names and timestamps do not prove equality of applied SQL or schema.
    sqlContentVerified: false, installationAuthorized: false,
  };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [, , dir, ledgerPath, ...rest] = process.argv;
  try {
    if (!dir || !ledgerPath || rest.length) throw new Error('Usage: node scripts/pr359-cba-staging-ledger-drift.mjs <migration-directory> <staging-ledger.json>');
    const files = readdirSync(dir, { withFileTypes:true }).filter(f => f.name.endsWith('.sql'));
    if (files.some(f => !f.isFile())) throw new Error('Migration inventory must contain regular SQL files');
    const snapshot = JSON.parse(readFileSync(ledgerPath, 'utf8'));
    const result = inspectStagingLedger(files.map(f => f.name), Array.isArray(snapshot) ? snapshot : snapshot.migrations);
    console.log(JSON.stringify(result, null, 2));
    if (!result.appendOnlyShape) process.exitCode = 2;
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
