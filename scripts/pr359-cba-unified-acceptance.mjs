// Same-revision candidate acceptance aggregator. Never authorizes hosted
// actions, retirement or a production release from disposable evidence.
import assert from "node:assert/strict";
import {readFileSync,writeFileSync} from "node:fs";
import {join} from "node:path";
import {createHash} from "node:crypto";
import {pathToFileURL} from "node:url";

export const requiredRuns = [
 {name:"CB-A integration candidate isolated checks",jobs:16},
 {name:"CB-A integration broader caller regressions (non-authorizing)",jobs:7},
 {name:"CB-A local historical schema replay and draft composition",jobs:2},
];
export function evaluateUnifiedCandidate(revision,runs,acceptance,manifest){
 assert.match(revision,/^[a-f0-9]{40}$/);
 assert.equal(runs.length,requiredRuns.length);
 const runIds=new Set(), byName=new Map();
 for(const run of runs){
  assert.ok(Number.isSafeInteger(run.id)&&run.id>0&&!runIds.has(run.id));
  assert.ok(!byName.has(run.name));
  assert.equal(run.head_sha,revision);
  assert.equal(run.head_branch,"test/cba-runtime-integration-20261207");
  assert.equal(run.event,"push");assert.equal(run.status,"completed");assert.equal(run.conclusion,"success");
  const expected=requiredRuns.find(x=>x.name===run.name);assert.ok(expected);
  assert.equal(run.jobs.length,expected.jobs);
  const jobNames=new Set(),jobIds=new Set();
  for(const job of run.jobs){
   assert.ok(Number.isSafeInteger(job.id)&&job.id>0&&!jobIds.has(job.id));
   assert.equal(job.head_sha,revision);assert.equal(job.run_id,run.id);
   assert.equal(job.status,"completed");assert.equal(job.conclusion,"success");
   assert.ok(typeof job.name==="string"&&job.name.length&&!jobNames.has(job.name));
   jobNames.add(job.name);jobIds.add(job.id);
  }
  runIds.add(run.id);byName.set(run.name,{id:run.id,jobCount:jobNames.size});
 }
 assert.equal(acceptance.revision,revision);
 assert.equal(acceptance.format,"powerhub-cba-clean-build-acceptance-v1");
 assert.equal(acceptance.scope,"independently restored new empty candidate only");
 assert.equal(acceptance.cleanCandidateCompositionAccepted,true);
 assert.equal(manifest.get("commit"),revision);
 for(const k of ["independent_restore_passed","independent_payment_visibility_passed","independent_committed_payment_queue_passed","independent_a2_committed_source_crosswalk_passed","independent_a2_late_and_backlog_passed","candidate_only"])assert.equal(manifest.get(k),"true",k);
 for(const k of ["release_authorized","ownership_approved","historical_replay_accepted","seed_data_accepted","identity_transfer_accepted"])assert.equal(manifest.get(k),"false",k);
 const {financialCorrections:f,messaging:m,browser:b,collectorLockBoundary:l,ownershipBoundary:o,referenceSeed:s,knowledgeSeed:k}=acceptance;
 assert.equal(f.technicalMappingAcceptance.technicalTestsPassed,true);
 assert.equal(f.accountingDocumentClosure.documentMismatches,0);
 assert.equal(f.accountingDocumentClosure.orphanJournalEntries,0);
 assert.equal(f.accountingDocumentClosure.liabilityDifference,0);
 assert.equal(f.quickDepositReceipt.separatePostingVerified,true);
 assert.equal(f.quickDepositReceipt.automaticGL,false);
 assert.equal(m.committedSourceCrosswalkPassed,true);assert.equal(m.committedPaymentQueuePassed,true);
 assert.equal(m.independentLateDiscoveryAndBacklogPassed,true);
 assert.equal(m.localV2Preflight.legacyOrActiveRunBlockers,0);
 assert.equal(m.localV2Preflight.unfencedMessages,0);
 assert.equal(m.localV2Preflight.cutoverAuthorized,false);
 assert.equal(b.revision,revision);assert.equal(b.verificationOnlyReconnectVerified,true);
 assert.equal(b.mountedFieldQueueEvidence.financialOrMessagingQueries,0);
 assert.equal(l.revision,revision);assert.equal(l.closeWaitObservedInAllCases,true);
 assert.equal(l.notificationsQueued,0);
 assert.equal(o.catalogCoverageVerified,true);
 assert.ok(Number.isSafeInteger(o.unresolvedFrontierCount)&&o.unresolvedFrontierCount>=0);
 assert.equal(acceptance.incomingCatalogReview.ownershipFrontierUnchanged,o.unresolvedFrontierCount);
 assert.equal(acceptance.sequenceAclReview.ownerUnchanged,true);
 assert.deepEqual(acceptance.sequenceAclReview.removedBrowserRoleGrants,["anon","authenticated"]);
 assert.equal(acceptance.exposedRelationBoundary.tables,acceptance.exposedRelationBoundary.rlsEnabled);
 assert.equal(acceptance.exposedRelationBoundary.dangerousBrowserGrants,0);
 assert.equal(s.localRestorePassed,true);assert.equal(s.rows,150);
 assert.equal(k.localBootstrapPassed,true);assert.equal(k.articles,27);
 // Explicitly preserve all gates that were not proven by this test.
 for(const flag of ["historicalReplayAccepted","ownershipApproved","globalCallerClosureApproved","globalLockOrderApproved","hostedDeletionAuthorized","releaseAuthorized","cbAFinalAccepted"])
  assert.equal(acceptance[flag],false,flag);
 for(const flag of [b.hostedBrowserApproved,b.offlineBusinessWorkflowApproved,m.hostedCutoverApproved,f.operationalCutoverApproved,s.releaseSeedAccepted,k.identityTransferApproved,o.dependencyClosureApproved,l.globalLockOrderApproved])
  assert.equal(flag,false);
 assert.deepEqual(acceptance.destructiveAllowlist,[]);
 return {format:"powerhub-cba-unified-candidate-acceptance-v1",revision,
  scope:"same-revision disposable technical evidence only",
  runs:requiredRuns.map(x=>({name:x.name,...byName.get(x.name)})),
  technicalCandidatePassed:true,
  batches:{
   A5:{localSchemaRestore:true,ownershipInventory:true,sequenceAclRevalidated:true,referenceSeedRows:150,knowledgeArticles:27,ownershipFrontier:o.unresolvedFrontierCount},
   A3_A4:{scopedLockEvidence:true,authenticatedBrowserProof:true,verificationOnlyReconnect:true,globalLockOrderApproved:false},
   A1_A2:{accountingDocumentMismatches:0,liabilityDifference:0,localV2Blockers:0,hostedCutoverApproved:false}
  },
  unresolvedGates:["HISTORICAL_REPLAY_ACCEPTANCE","FULL_SCHEMA_ACCEPTANCE","FULL_CALLER_CLOSURE_APPROVED","GLOBAL_LOCK_ORDER_APPROVED","FULL_RUNTIME_BROWSER_ACCEPTANCE","APP_OWNERSHIP_APPROVED","PAYMENT_VISIBILITY_ACCEPTANCE","SEED_DATA_ACCEPTANCE"],
  cbAFinalAccepted:false,releaseAuthorized:false,hostedDeletionAuthorized:false};
}
function main(){
 const [revision,runsPath,dir,output]=process.argv.slice(2);
 assert.ok(output&&process.argv.length===6);
 const read=name=>readFileSync(join(dir,name));
 const acceptance=JSON.parse(read("clean-build-acceptance.json"));
 const manifest=new Map();
 for(const line of read("verified-candidate-manifest.txt").toString("utf8").trimEnd().split("\n")){
  const i=line.indexOf("=");assert.ok(i>0);const key=line.slice(0,i);
  assert.ok(!manifest.has(key));manifest.set(key,line.slice(i+1));
 }
 for(const [name,sha] of Object.entries(acceptance.evidenceHashes)){
  assert.match(name,/^[a-z0-9][a-z0-9.-]+$/);assert.match(sha,/^[a-f0-9]{64}$/);
  assert.equal(createHash("sha256").update(read(name)).digest("hex"),sha,name);
 }
 const result=evaluateUnifiedCandidate(revision,JSON.parse(readFileSync(runsPath,"utf8")),acceptance,manifest);
 writeFileSync(output,JSON.stringify(result,null,2)+"\n",{flag:"wx"});
 console.log("PR359_CBA_UNIFIED_TECHNICAL_ACCEPTANCE_PASS revision="+revision+"; CB_A_FINAL_ACCEPTANCE=FALSE");
}
if(process.argv[1]&&import.meta.url===pathToFileURL(process.argv[1]).href)main();
