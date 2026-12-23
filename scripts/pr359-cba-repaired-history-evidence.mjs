// Keep the repaired disposable run distinct from immutable historical acceptance.
import assert from "node:assert/strict";
import {createHash} from "node:crypto";

const sha256=/^[a-f0-9]{64}$/;
const dated=/^supabase\/migrations\/([0-9]{8,}_[A-Za-z0-9_.-]+\.sql)$/;
const digest=bytes=>createHash("sha256").update(bytes).digest("hex");

export function verifyRepairedHistory(revision, inventory, summary, ledger) {
  assert.match(revision,/^[a-f0-9]{40}$/);
  assert.equal(inventory.revision,revision);
  assert.equal(inventory.candidateOnly,true);
  assert.equal(summary.revision,revision);
  assert.equal(summary.format,"powerhub-cba-repaired-history-execution-v2");
  assert.equal(summary.scope,"disposable repaired candidate only");
  assert.deepEqual(summary.rawFailure,{migration:"0005_restrict_rls_event_trigger.sql",sqlstate:"42883"});
  assert.equal(summary.localPrefixVerifiedThrough,"0089");
  assert.equal(summary.datedExecutionOrder,"manifest lexical order, not original historical provenance");
  assert.equal(summary.repairedCandidateExecuted,true);
  assert.equal(summary.originalHistoryAccepted,false);
  assert.equal(summary.releaseAuthorized,false);
  assert.equal(summary.datedLedgerSha256,digest(ledger));
  for(const count of [summary.deferredSeedFiles,summary.deferredIdentityFiles])
    assert.ok(Number.isSafeInteger(count) && count>=0 && count<=624);

  const rows=ledger.toString("utf8").split("\n");
  assert.equal(rows.pop(),"","ledger must end in a newline");
  assert.equal(rows.length,624);
  assert.equal(summary.datedFilesExecuted,624);
  assert.equal(inventory.counts.datedMigrationFiles,624);
  const expected=inventory.migrations.filter(x=>dated.test(x.path));
  assert.equal(expected.length,624);
  assert.equal(new Set(expected.map(x=>x.path)).size,624);
  assert.deepEqual(expected.map(x=>x.path),expected.map(x=>x.path).sort(),"dated source order differs");

  let transformedEmissions=0;
  const deferredSeedMigrations=[], deferredIdentityMigrations=[];
  for(const [i,row] of rows.entries()) {
    const [ordinal, file, source, executed, seedDeferred, identityDeferred, ...extra]=row.split("\t");
    const pinned=expected[i];
    assert.equal(extra.length,0);
    assert.equal(ordinal,String(i+1),"unexpected execution ordinal");
    assert.equal(file,dated.exec(pinned.path)[1],"dated execution order differs");
    assert.match(source,sha256);
    assert.equal(source,pinned.sha256,"dated source bytes differ: "+file);
    assert.match(executed,sha256);
    assert.match(seedDeferred,/^[01]$/);
    assert.match(identityDeferred,/^[01]$/);
    if(seedDeferred==="1") deferredSeedMigrations.push(file);
    if(identityDeferred==="1") deferredIdentityMigrations.push(file);
    if(source!==executed) transformedEmissions++;
  }
  assert.equal(deferredSeedMigrations.length,summary.deferredSeedFiles,"deferred seed count differs");
  assert.equal(deferredIdentityMigrations.length,summary.deferredIdentityFiles,"deferred identity count differs");
  return {deferredSeedMigrations,deferredIdentityMigrations,datedFilesExecuted:624,sourceBytesAndOrderVerified:true,transformedEmissions,
    ledgerSha256:summary.datedLedgerSha256,originalHistoryAccepted:false,releaseAuthorized:false};
}
