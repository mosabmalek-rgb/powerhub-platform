import {createHash} from 'node:crypto';
import test from 'node:test';
import assert from 'node:assert/strict';
import { inspectStagingLedger as inspect, inspectStagingLedgerAliasContent as inspectContent } from './pr359-cba-staging-ledger-drift.mjs';

const v1='20260101000000', v2='20260102000000', v3='20260103000000';
const row=(version,name)=>({version,name});

test('append-only shapes still do not prove content equality or authorize install', () => {
  const result=inspect([v1+'_base.sql',v2+'_new.sql'],[row(v1,'base')]);
  assert.equal(result.appendOnlyShape,true);
  assert.deepEqual(result.unverifiedNewerVersions,[v2]);
  assert.equal(result.sqlContentVerified,false);
  assert.equal(result.installationAuthorized,false);
});
test('aliases, unmatched versions and historical gaps block append-only recipes', () => {
  const result=inspect(['0001_base.sql','20250904_owner.sql',v1+'_first.sql',v3+'_last.sql'],[row(v2,'base'),row(v3,'last')]);
  assert.equal(result.appendOnlyShape,false);
  assert.deepEqual(result.sameNameDifferentVersion,[{version:v2,name:'base',localFiles:['0001_base.sql']}]);
  assert.deepEqual(result.missingNotAfterWatermark,['0001','20250904',v1]);
  assert.deepEqual(result.remoteOnlyVersions,[v2]);
  assert.deepEqual(result.unverifiedNewerVersions,[]);
});
test('same-version different name and multiple files at one version are distinguished', () => {
  const files=[v1+'_one.sql',v1+'_two.sql',v2+'_three.sql'];
  const result=inspect(files,[row(v1,'one'),row(v2,'other')]);
  assert.deepEqual(result.ambiguousLocalVersions,[v1]);
  assert.deepEqual(result.sameVersionDifferentName,[v2]);
  assert.equal(result.appendOnlyShape,false);
});
test('duplicate ledger name cannot masquerade as matched history', () => {
  const result=inspect([v1+'_base.sql',v2+'_base.sql'],[row(v1,'base'),row(v2,'base')]);
  assert.deepEqual(result.ambiguousRemoteNames,['base']);
  assert.deepEqual(result.ambiguousLocalNames,['base']);
  assert.equal(result.appendOnlyShape,false);
});
test('empty, malformed and duplicate ledger versions fail closed', () => {
  for (const invalid of [[],[row(v1,'base'),row(v1,'base')],[row(20260101000000,'base')],[row(v1,null)]])
    assert.throws(()=>inspect([v1+'_base.sql'],invalid), /required|invalid/i);
});

const sha = s => createHash('sha256').update(s).digest('hex');
const snapshot = rows => ({format:'powerhub-staging-ledger-content-v1',read_only:true,snapshot_at:'2026-12-26T12:35:00Z',record_count:rows.length,rows});
test('same-name aliases require exact recorded content, not SQL similarity', () => {
  const got=inspectContent(new Map([['0001_exact.sql',' SELECT 1;\r\n'],['0002_changed.sql','SELECT 2;'],['0003_unknown.sql','SELECT 3;']]),
    snapshot([[v1,'exact',sha('SELECT 1;')],[v2,'changed',sha('SELECT  2;')],[v3,'unknown',null]]));
  assert.deepEqual(got.aliases.map(r=>r.disposition),['EXACT_RECORDED_CONTENT_MATCH','NO_EXACT_RECORDED_CONTENT_MATCH','RECORDED_CONTENT_UNAVAILABLE']);
  assert.equal(got.schemaEquivalenceVerified,false);
  assert.equal(got.ledgerRepairAuthorized,false);
  assert.equal(got.installationAuthorized,false);
});
test('ambiguous aliases and partial or malformed digests do not imply equivalence', () => {
  const local=new Map([['0001_same.sql','SELECT 1;'],['0002_same.sql','SELECT 1;']]);
  const valid=snapshot([[v1,'same',sha('SELECT 1;')]]);
  const got=inspectContent(local,valid);
  assert.equal(got.aliases[0].disposition,'AMBIGUOUS_ALIAS');
  assert.equal(got.aliases[0].exactContentMatches.length,2);
  assert.throws(()=>inspectContent(local,{...valid,record_count:2}));
  assert.throws(()=>inspectContent(local,snapshot([[v1,'same','<not a digest>']])));
});

test('exact pairs resolve label collisions only when unique across both corpora', () => {
  const local = new Map([['0001_same.sql','SELECT 1;'],['0002_same.sql','SELECT 2;'],['0003_label.sql','SELECT 3;']]);
  const got=inspectContent(local,snapshot([[v1,'same',sha('SELECT 1;')],[v2,'same',sha('SELECT 2;')],[v3,'renamed',sha('SELECT 3;')]]));
  assert.deepEqual(got.aliases.map(a=>a.uniqueRecordedContentFile),['0001_same.sql','0002_same.sql']);
  assert.deepEqual(got.uniqueContentPairs.map(r=>r.identity),['SAME_NAME_OTHER_VERSION','SAME_NAME_OTHER_VERSION','OTHER_NAME_AND_VERSION']);
  assert.equal(got.ledgerRepairAuthorized,false);
});
test('repeated content at another name or registered version is not paired', () => {
  const local = new Map([['0001_same.sql','SELECT 1;'],['0002_other.sql','SELECT 2;'],['0003_copy.sql','SELECT 2;']]);
  const got=inspectContent(local,snapshot([['0001','same',sha('SELECT 1;')],[v1,'same',sha('SELECT 1;')],[v2,'other',sha('SELECT 2;')]]));
  assert.equal(got.uniqueContentPairs.length,0);
  assert.ok(got.aliases.every(a=>a.uniqueRecordedContentFile===null));
});
