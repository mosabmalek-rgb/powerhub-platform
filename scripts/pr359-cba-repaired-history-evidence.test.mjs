import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import test from "node:test";
import {verifyRepairedHistory} from "./pr359-cba-repaired-history-evidence.mjs";

const rev="a".repeat(40), source="a".repeat(64), emission="b".repeat(64);
function fixture() {
  const filenames=Array.from({length:624},(_,i)=>`${10000000+i}_example.sql`);
  const inventory={revision:rev,candidateOnly:true,counts:{datedMigrationFiles:624},
    migrations:filenames.map(file=>({path:"supabase/migrations/"+file,sha256:source}))};
  const summary={revision:rev,format:"powerhub-cba-repaired-history-execution-v2",
    scope:"disposable repaired candidate only",rawFailure:{migration:"0005_restrict_rls_event_trigger.sql",sqlstate:"42883"},
    localPrefixVerifiedThrough:"0089",datedExecutionOrder:"manifest lexical order, not original historical provenance",
    repairedCandidateExecuted:true,originalHistoryAccepted:false,releaseAuthorized:false,
    datedFilesExecuted:624,deferredSeedFiles:3,deferredIdentityFiles:1};
  const rows=filenames.map((file,i)=>[String(i+1),file,source,i===0?emission:source,i<3?"1":"0",i===3?"1":"0"].join("\t"));
  return {inventory,summary,rows};
}
function verify({inventory,summary,rows}, rehash=true) {
  const ledger=Buffer.from(rows.join("\n")+"\n");
  if(rehash)summary.datedLedgerSha256=createHash("sha256").update(ledger).digest("hex");
  return verifyRepairedHistory(rev, inventory, summary, ledger);
}
test("joins all 624 exact ordered source entries without accepting original history",()=>{
  const result=verify(fixture());
  assert.equal(result.datedFilesExecuted,624);
  assert.equal(result.transformedEmissions,1);
  assert.equal(result.originalHistoryAccepted,false);
  assert.equal(result.releaseAuthorized,false);
});
test("rejects an altered or stale proof",()=>{
  const f=fixture();
  verify(f);
  f.rows[0]=f.rows[0].replace(emission,"d".repeat(64));
  assert.throws(()=>verify(f,false));
  f.summary.revision="f".repeat(40);
  assert.throws(()=>verify(f));
});
test("rejects self-consistent but missing, reordered, or substituted rows",()=>{
  const truncated=fixture();
  truncated.rows.pop();
  assert.throws(()=>verify(truncated));
  const reordered=fixture();
  const [one,two]=reordered.rows;
  reordered.rows.splice(0,2,two.replace(/^2/,"1"),one.replace(/^1/,"2"));
  assert.throws(()=>verify(reordered),/execution order/);
  const wrongSource=fixture();
  wrongSource.rows[0]=wrongSource.rows[0].replace(source,"d".repeat(64));
  assert.throws(()=>verify(wrongSource),/source bytes differ/);
});
test("rejects laundering a scoped repair into original or release acceptance",()=>{
  for(const flag of ["originalHistoryAccepted","releaseAuthorized"]){
    const f=fixture();
    f.summary[flag]=true;
    assert.throws(()=>verify(f));
  }
});

test("names deferred migrations and rejects ledger/summary count disagreement",()=>{
  const f=fixture();
  const result=verify(f);
  assert.deepEqual(result.deferredSeedMigrations,["10000000_example.sql","10000001_example.sql","10000002_example.sql"]);
  assert.deepEqual(result.deferredIdentityMigrations,["10000003_example.sql"]);
  f.summary.deferredSeedFiles=0;
  assert.throws(()=>verify(f),/deferred seed count differs/);
  f.summary.deferredSeedFiles=3;
  f.summary.deferredIdentityFiles=0;
  assert.throws(()=>verify(f),/deferred identity count differs/);
});
