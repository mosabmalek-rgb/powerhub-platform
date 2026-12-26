import { createHash } from "node:crypto";
import { readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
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

// Intentionally not a SQL parser. Normalize only outer
// ASCII whitespace; comments, statement boundaries and literals remain exact.
function contentDigest(sql) {
  if (typeof sql !== 'string') throw new Error('Local SQL text required');
  const normalized = sql.replace(/^[ \t\n\r]+|[ \t\n\r]+$/g, '');
  if (!normalized) throw new Error('Missing local migration SQL');
  return createHash('sha256').update(normalized).digest('hex');
}

export function inspectStagingLedgerAliasContent(local, snapshot) {
  if (!(local instanceof Map) || snapshot?.format !== 'powerhub-staging-ledger-content-v1' ||
      snapshot.read_only !== true || typeof snapshot.snapshot_at !== 'string' ||
      !Number.isFinite(Date.parse(snapshot.snapshot_at)) || !Array.isArray(snapshot.rows) ||
      snapshot.record_count !== snapshot.rows.length)
    throw new Error('Complete read-only Staging ledger digests required');
  const ledger = snapshot.rows.map(row => {
    if (!Array.isArray(row) || row.length !== 3 || (row[2] !== null && (typeof row[2] !== 'string' || !/^[a-f0-9]{64}$/.test(row[2]))))
      throw new Error('Invalid Staging statement digest');
    return {version:row[0], name:row[1], digest:row[2]};
  });
  const base = inspectStagingLedger([...local.keys()], ledger);
  const byVersion = new Map(ledger.map(r => [r.version, r]));
  const localByDigest = new Map(), remoteByDigest = new Map(), digestByFile = new Map();
  for (const [file,sql] of [...local].sort(([a],[b])=>a<b?-1:a>b?1:0)) {
    const digest = contentDigest(sql);
    append(localByDigest,digest,file);
    digestByFile.set(file,digest);
  }
  for (const row of ledger) if (row.digest !== null) append(remoteByDigest,row.digest,row.version);
  // A corpus-wide pair cannot reuse a local file already matched (including
  // under its original version), or turn repeated identical remote entries
  // into independent evidence. Names and version proximity never break ties.
  const uniqueContentPairs = [...ledger].sort((a,b)=>a.version<b.version?-1:a.version>b.version?1:0).flatMap(row => {
    if (row.digest === null || remoteByDigest.get(row.digest)?.length !== 1 ||
        localByDigest.get(row.digest)?.length !== 1) return [];
    const [file] = localByDigest.get(row.digest);
    const [,localVersion,localName] = file.match(filePattern);
    const identity = localName === row.name ? (localVersion === row.version ? 'SAME_IDENTITY' : 'SAME_NAME_OTHER_VERSION') :
      (localVersion === row.version ? 'SAME_VERSION_OTHER_NAME' : 'OTHER_NAME_AND_VERSION');
    return [{recordedVersion:row.version,recordedName:row.name,localFile:file,identity}];
  });
  const uniqueByVersion = new Map(uniqueContentPairs.map(row=>[row.recordedVersion,row]));
  const aliases = base.sameNameDifferentVersion.map(({version,name,localFiles}) => {
    const remote = byVersion.get(version);
    const matches = remote.digest === null ? [] : localFiles.filter(f => digestByFile.get(f) === remote.digest);
    const pair = uniqueByVersion.get(version);
    const unique = localFiles.length === 1 && !base.ambiguousLocalNames.includes(name) && !base.ambiguousRemoteNames.includes(name);
    return {version,name,localFiles,exactContentMatches:matches,
      uniqueRecordedContentFile:pair?.localFile??null,
      disposition:!unique ? 'AMBIGUOUS_ALIAS' : remote.digest === null ? 'RECORDED_CONTENT_UNAVAILABLE' :
        matches.length === 1 ? 'EXACT_RECORDED_CONTENT_MATCH' : 'NO_EXACT_RECORDED_CONTENT_MATCH'};
  });
  return {format:'powerhub-staging-ledger-alias-content-v1', snapshotAt:snapshot.snapshot_at, aliases,uniqueContentPairs,
    schemaEquivalenceVerified:false, ledgerRepairAuthorized:false, installationAuthorized:false};
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [, , dir, ledgerPath, ...rest] = process.argv;
  try {
    if (!dir || !ledgerPath || rest.length) throw new Error('Usage: node scripts/pr359-cba-staging-ledger-drift.mjs <migration-directory> <staging-ledger.json>');
    const files = readdirSync(dir, { withFileTypes:true }).filter(f => f.name.endsWith('.sql'));
    if (files.some(f => !f.isFile())) throw new Error('Migration inventory must contain regular SQL files');
    const snapshot = JSON.parse(readFileSync(ledgerPath, 'utf8'));
    if (snapshot?.format === 'powerhub-staging-ledger-content-v1') {
      const local = new Map(files.map(f => [f.name, readFileSync(join(dir,f.name), 'utf8')]));
      console.log(JSON.stringify(inspectStagingLedgerAliasContent(local, snapshot), null, 2));
      process.exitCode = 2;
    } else {
      const result = inspectStagingLedger(files.map(f => f.name), Array.isArray(snapshot) ? snapshot : snapshot.migrations);
      console.log(JSON.stringify(result, null, 2));
      if (!result.appendOnlyShape) process.exitCode = 2;
    }
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
