import {verifyRepairedPackageReceipt} from "./pr359-cba-verify-repaired-peer.mjs";
import {verifyUnparkedSchemaJoin} from "./pr359-cba-join-unparked-schema.mjs";
import {inspectHostedImport} from "./pr359-cba-audit-hosted-import.mjs";
import {verifyLocalCompanyEvidence} from "./pr359-cba-local-company-evidence.mjs";
import {reviewWhatsAppOutboundReadiness} from "./pr359-cba-whatsapp-outbound-readiness.mjs";
import {buildValidatedCollectorLockOrder} from "./pr359-cba-partial-lock-order.mjs";
import {verifyRepairedHistory} from "./pr359-cba-repaired-history-evidence.mjs";
// Same-revision candidate acceptance aggregator. Never authorizes hosted
// actions, retirement or a production release from disposable evidence.
import assert from "node:assert/strict";
import {readFileSync,writeFileSync} from "node:fs";
import {join} from "node:path";
import {createHash} from "node:crypto";
import {pathToFileURL} from "node:url";
import {verifyLocalBrowserEvidence,verifyLocalCollectorRaceEvidence,verifyLocalMobileSuspensionEvidence,verifySameCycleRecoveryEvidence} from "./pr359-cba-local-browser-evidence.mjs";

import {bindDepositGlDependencies,bindObservedPayrollPayout,bindObservedWarehouseForeignKeys,bindStockParentUnionAtDelta,readProbe,verifyRestoredLockCohort} from "./pr359-cba-compare-lock-cohort.mjs";
import {reportDisposableRuntimeBoundary} from "./pr359-cba-disposable-runtime-boundary.mjs";
import {verifyApplicationSourceCohort,verifyManagedSourceSections,verifyOwnershipBoundary,reconcileIncomingReview,reviewCanonicalLegacyContracts,verifyProtectedArchiveFingerprints,verifyApplicationOwnershipMetadata,verifyNewApplicationRisk} from "./pr359-cba-a5-ownership-boundary.mjs";
import {verifyRestoredTargetReadiness} from "./pr359-cba-compare-target-readiness.mjs";
import {sequenceIdentity,verifySmsSequenceAclChange} from "./pr359-cba-a5-sequence-acl.mjs";
import {approvedSeedContentDigests,verifyLocalSeedEngineering} from "./pr359-cba-reference-seed-contract.mjs";

export const requiredRuns = [
 {name:"CB-A integration candidate isolated checks",workflowId:444410360,jobs:[
  "compose-protocol-check","source-package","caller-check","sql-fixture-check","native-browser-integration",
  ...["account-delta","account-movement","inventory-receipt","maintenance-fuel","hr-delta","invoice-delta","payment-delta","expense-delta","supplier-refund","supplier-correction","source-cash-gl"].map(domain=>`operational (${domain})`)]},
 {name:"CB-A integration broader caller regressions (non-authorizing)",workflowId:444421780,jobs:[
  "accrual-lock-boundary","caller-inventory",
  ...["shared","server","pages","client-libs","components"].map(area=>`regression (${area})`)]},
 {name:"CB-A local historical schema replay and draft composition",workflowId:444438027,jobs:[
  "historical-schema","independent-schema-restore","disposable-provider-build-probe"]},
];
const requiredEvidence=["verified-import.sql","repaired-package-disposable-receipt.json","verified-candidate-manifest.txt","independent-parity-report.json",
 "local-accounting-document-closure.json","local-v2-preflight.json","local-browser-evidence.json",
 "local-collector-race.json","local-mobile-suspension-evidence.json","a5-disposition.json","candidate-catalog.json","candidate-identity-comparison.json","historical-live-source-archive.json",
 "reference-seed-committed-counts.json","target-readiness-probe.sql","restored-target-catalog-readiness.json","lock-cohort-probe.sql","restored-lock-cohort.txt","application-schema.sql","source-inventory.json"];
// Bind the reported scope decision to the exact reviewed repository record.
function classifyCleanStartDecision(){
 const bytes=readFileSync(new URL("../docs/security/powerhub-cba-clean-start-owner-decision-20261224.md",import.meta.url));
 const identity=createHash("sha1").update("blob "+bytes.length+"\0").update(bytes).digest("hex");
 assert.equal(identity,"c1f6aa717482195d603ed3638b4bbd9b0ad31a60","clean-start decision differs from reviewed Git blob");
 return {status:"CLEAN_START_ROUTE_OWNER_APPROVED",
  originalHistoricalReplay:{status:"ARCHIVED_NOT_ACCEPTED",historicalReplayAccepted:false,blocksCleanStart:false}};
}
const repairedStorageJobName="repaired-storage-preparation";
const repairedStorageWorkflowId=444438027;
const supplementalStorageBoundary=Object.freeze({
 status:"SEPARATE_REPAIRED_STORAGE_JOB_NOT_ACCEPTANCE",
 actualStorageApiAccepted:false,storageReceiptVerified:false,hosted:false,releaseAuthorized:false,
});
// This optional job has continue-on-error and its own non-authorizing receipt.
// Even a successful job is not proof of repaired Storage API acceptance.
function observeRepairedStorageJob(job){
 const completedConclusions=["success","failure","skipped","cancelled","neutral","timed_out","action_required","stale","startup_failure"];
 const pendingStatuses=["queued","in_progress","waiting","requested","pending"];
 assert.ok(job.status==="completed"
   ? completedConclusions.includes(job.conclusion)
   : pendingStatuses.includes(job.status)&&job.conclusion===null,
   "unknown or inconsistent optional repaired Storage job state");
 return { ...supplementalStorageBoundary,observed:true,jobId:job.id,runId:job.run_id,jobStatus:job.status,jobConclusion:job.conclusion };
}
export function evaluateUnifiedCandidate(revision,runs,acceptance,manifest){
 assert.match(revision,/^[a-f0-9]{40}$/);
 assert.equal(runs.length,requiredRuns.length);
 const runIds=new Set(), byName=new Map(), jobIds=new Set();
 let repairedStoragePreparation={...supplementalStorageBoundary,observed:false,jobId:null,runId:null,jobStatus:null,jobConclusion:null};
 for(const run of runs){
  assert.ok(Number.isSafeInteger(run.id)&&run.id>0&&!runIds.has(run.id));
  assert.ok(!byName.has(run.name));
  assert.equal(run.head_sha,revision);
  assert.equal(run.head_branch,"test/cba-runtime-integration-20261207");
  assert.equal(run.event,"push");assert.equal(run.status,"completed");assert.equal(run.conclusion,"success");
  const expected=requiredRuns.find(x=>x.name===run.name);assert.ok(expected);
  assert.equal(run.workflow_id,expected.workflowId,run.name);
  const allowsOptional=run.workflow_id===repairedStorageWorkflowId;
  assert.ok(run.jobs.length===expected.jobs.length ||
    (allowsOptional && run.jobs.length===expected.jobs.length+1),run.name);
  const jobNames=new Set(),requiredJobNames=new Set();
  for(const job of run.jobs){
   assert.ok(Number.isSafeInteger(job.id)&&job.id>0&&!jobIds.has(job.id));
   assert.equal(job.head_sha,revision);assert.equal(job.run_id,run.id);
   assert.ok(typeof job.name==="string"&&job.name.length&&!jobNames.has(job.name));
   jobNames.add(job.name);jobIds.add(job.id);
   if(allowsOptional && job.name===repairedStorageJobName){
    assert.equal(repairedStoragePreparation.observed,false,"duplicate optional repaired Storage job");
    repairedStoragePreparation=observeRepairedStorageJob(job);
   }else{
    assert.ok(expected.jobs.includes(job.name),"unknown required workflow job: "+job.name);
    assert.equal(job.status,"completed");assert.equal(job.conclusion,"success");
    requiredJobNames.add(job.name);
   }
  }
  assert.deepEqual([...requiredJobNames].sort(),[...expected.jobs].sort(),run.name);
  runIds.add(run.id);byName.set(run.name,{id:run.id,jobCount:requiredJobNames.size});
 }
 assert.equal(acceptance.revision,revision);
 assert.equal(acceptance.format,"powerhub-cba-clean-build-acceptance-v1");
 assert.equal(acceptance.scope,"independently restored new empty candidate only");
 assert.equal(acceptance.cleanCandidateCompositionAccepted,true);
 assert.equal(manifest.get("commit"),revision);
 for(const k of ["independent_restore_passed","independent_payment_visibility_passed","independent_committed_payment_queue_passed","independent_a2_committed_source_crosswalk_passed","independent_a2_late_and_backlog_passed","independent_finance_fk_parent_replay_passed","independent_a2_legacy_scope_and_custody_passed","candidate_only"])assert.equal(manifest.get(k),"true",k);
 for(const k of ["release_authorized","ownership_approved","historical_replay_accepted","seed_data_accepted","identity_transfer_accepted"])assert.equal(manifest.get(k),"false",k);
 const {financialCorrections:f,messaging:m,browser:b,collectorLockBoundary:l,ownershipBoundary:o,referenceSeed:s,knowledgeSeed:k}=acceptance;
 assert.equal(f.technicalMappingAcceptance.technicalTestsPassed,true);
 assert.equal(f.accountingDocumentClosure.documentMismatches,0);
 assert.equal(f.accountingDocumentClosure.orphanJournalEntries,0);
 assert.equal(f.accountingDocumentClosure.liabilityDifference,0);
 assert.equal(f.quickDepositReceipt.separatePostingVerified,true);
 assert.equal(f.quickDepositReceipt.automaticGL,false);
 assert.equal(f.signupDepositMountedRetryVerified,true);
 assert.equal(m.committedSourceCrosswalkPassed,true);assert.equal(m.committedPaymentQueuePassed,true);
 assert.equal(m.independentLateDiscoveryAndBacklogPassed,true);
 assert.equal(m.localV2Preflight.legacyOrActiveRunBlockers,0);
 assert.equal(m.localV2Preflight.unfencedMessages,0);
 assert.equal(m.localV2Preflight.cutoverAuthorized,false);
 assert.equal(b.revision,revision);assert.equal(b.verificationOnlyReconnectVerified,true);
 verifySameCycleRecoveryEvidence(b.sameCycleRecoveryEvidence);
 assert.deepEqual(b.ownMountedFieldReplay,{unconfirmedCommitRetainedDraft:true,exactAuthenticatedReplay:true,
  acknowledgedAfterReload:true,pendingReviewRows:1,invoiceRows:0,issuanceDisabled:true});
 assert.equal(b.ownMountedFieldColdCapture?.elapsed48Hours,false);
 assert.equal(b.mountedFieldQueueEvidence.financialOrMessagingQueries,0);
 const catalog=acceptance.restoredLockCohort;
 assert.equal(catalog.scope,"restored catalog fingerprints only");
 assert.equal(catalog.relations,14);
 assert.ok(Number.isSafeInteger(catalog.routines)&&catalog.routines>=10);
 for(const field of ["triggerDefinitions","foreignKeys","incomingExternalForeignKeys"])assert.ok(Number.isSafeInteger(catalog[field])&&catalog[field]>0);
 assert.match(catalog.routineDigest,/^[a-f0-9]{64}$/);
 assert.match(catalog.localFkDetailDigest,/^[a-f0-9]{64}$/);
 assert.ok(Number.isSafeInteger(catalog.localFkWithReferentialWrites)&&catalog.localFkWithReferentialWrites>=0
   &&catalog.localFkWithReferentialWrites<=catalog.foreignKeys);
 assert.match(catalog.incomingFkDetailDigest,/^[a-f0-9]{64}$/);
 assert.ok(Number.isSafeInteger(catalog.incomingFkWithReferentialWrites)&&catalog.incomingFkWithReferentialWrites>=0
   &&catalog.incomingFkWithReferentialWrites<=catalog.incomingExternalForeignKeys);
 assert.equal(catalog.hostedCompatibilityApproved,false);
 assert.equal(catalog.globalOrderApproved,false);
 assert.equal(l.revision,revision);assert.equal(l.closeWaitObservedInAllCases,true);
 assert.equal(l.notificationsQueued,0);
 assert.equal(l.scopedLockChecks?.accountBeforeSiteLinkAndRollback,true);
 assert.equal(l.scopedLockChecks?.payrollRunBeforeAllocationAndCash,true);
 assert.equal(l.scopedLockChecks?.interSiteGlAccountOrderAndReplay,true);
 assert.equal(l.scopedLockChecks?.interSiteTransferAndGlBothStartOrders,true);
 assert.equal(l.scopedLockChecks?.interSiteGlExpenseBothStartOrders,true);
 assert.equal(l.scopedLockChecks?.interSiteGlAgainstActualMonthClose,true,"missing actual inter-site GL against committed and rolled-back month close");
 assert.equal(l.scopedLockChecks?.interSiteTransferCalendarBeforeSettlement,true,"missing both site/month keys before inter-site transfer settlement");
 assert.equal(l.scopedLockChecks?.interSiteGlBothCloseKeysBeforeGlSites,true,"missing both site/month keys before inter-site GL site locks");
 assert.equal(l.scopedLockChecks?.currentCloseWaitsOnInterSiteTransferThenRejects,true,"missing current close waiting on transfer then rejecting");
 assert.equal(l.scopedLockChecks?.stockCorrectionBeforeHistoricalCloseAndExactReplay,true);
 assert.equal(l.scopedLockChecks?.historicalCloseWaitsOnCorrectionAndBothRollBack,true);
 assert.equal(o.catalogCoverageVerified,true);
 assert.ok(Number.isSafeInteger(o.unresolvedFrontierCount)&&o.unresolvedFrontierCount>=0);
 assert.equal(acceptance.incomingCatalogReview.ownershipFrontierUnchanged,o.unresolvedFrontierCount);
 const cohort=acceptance.applicationSourceCohort;
 assert.equal(cohort.scope,"exact source and dump provenance only");
 assert.ok(Number.isSafeInteger(cohort.catalogRoots)&&cohort.catalogRoots>0);
 assert.equal(cohort.catalogRoots,cohort.rows.length);
 assert.equal(cohort.catalogRoots,Object.values(cohort.counts).reduce((a,b)=>a+b,0));
 assert.ok(cohort.catalogRoots<=o.unresolvedFrontierCount);
 for(const flag of ["ownershipApproved","dependencyClosureApproved","retirementApproved"])assert.equal(cohort[flag],false);

 const restrictions=acceptance.disposableRuntimeBoundary;
 assert.equal(restrictions.scope,"current disposable candidate runtime restriction inventory");
 assert.equal(restrictions.databaseRoutines.length,12);
 assert.equal(new Set(restrictions.databaseRoutines.map(r=>r.signature)).size,12);
 assert.ok(restrictions.databaseRoutines.every(r=>r.disposableDatabaseOnly===true));
 assert.equal(restrictions.triggerAttachments.length,1);
 assert.deepEqual(Object.keys(restrictions.localServerRoutes).sort(),["depositCorrections","offlineReadings"]);
 assert.ok(Object.values(restrictions.localServerRoutes).every(r=>r.localDevelopmentOnly===true));
 for(const flag of ["hostedCompatibilityApproved","guardRemovalAuthorized","releaseAuthorized"])assert.equal(restrictions[flag],false,flag);
 assert.equal(acceptance.sequenceAclReview.ownerUnchanged,true);
 assert.deepEqual(acceptance.sequenceAclReview.removedBrowserRoleGrants,["anon","authenticated"]);
 const archive=acceptance.protectedArchiveFingerprintReview;
 assert.equal(archive.identities.length,10);
 assert.equal(new Set(archive.identities).size,10);
 assert.equal(archive.functionDefinitionAclOwnerAndModeMatched,true);
 assert.equal(archive.relationAclOwnerAndApplicableRlsMatched,true);
 assert.equal(archive.relationStructureVerified,true);
 assert.equal(archive.relationStructureCount,6);
 for(const flag of ["fullExecutableDdlVerified","ownershipApproved","retirementApproved"])assert.equal(archive[flag],false,flag);
 for(const name of requiredEvidence)assert.match(acceptance.evidenceHashes[name]??"",/^[a-f0-9]{64}$/,name);
 assert.equal(acceptance.exposedRelationBoundary.tables,acceptance.exposedRelationBoundary.rlsEnabled);
 assert.equal(acceptance.exposedRelationBoundary.dangerousBrowserGrants,0);
 assert.deepEqual(acceptance.approvedSeedContent,{exactOwnerReviewedContent:true,operationalInstallAuthorized:false});
 for(const [name,expected] of Object.entries(approvedSeedContentDigests))assert.equal(acceptance.evidenceHashes[name],expected,name);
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
  supplementalEvidence:{repairedStoragePreparation},
  technicalCandidatePassed:true,
  launchMessagingCapability:reviewWhatsAppOutboundReadiness(),
  cleanStartBaseline:classifyCleanStartDecision(),
  // Owner decision, 22 Dec 2026 (Gaza): a scope deferral, not evidence or release approval.
  matchedEnvironmentOperationalVerification:{status:"OWNER_DEFERRED_NOT_RUN",blocksCurrentBatch:false,verified:false},
  batches:{
   A5:{localSchemaRestore:true,ownershipInventory:true,sequenceAclRevalidated:true,protectedRelationFingerprints:6,referenceSeedRows:150,knowledgeArticles:27,exactOwnerReviewedSeedContent:true,ownershipFrontier:o.unresolvedFrontierCount},
   A3_A4:{scopedLockEvidence:true,accountBeforeSiteLinkAndRollback:true,payrollRunBeforeAllocationAndCash:true,financeReplayWithLockedParents:true,historicalStockCorrectionAgainstRealCloseBothStartOrders:true,interSiteGlAccountOrderAndReplay:true,interSiteTransferAndGlBothStartOrders:true,interSiteGlExpenseBothStartOrders:true,interSiteGlAgainstActualMonthClose:true,interSiteTransferCalendarBeforeSettlement:true,interSiteGlBothCloseKeysBeforeGlSites:true,currentCloseWaitsOnInterSiteTransferThenRejects:true,authenticatedBrowserProof:true,verificationOnlyReconnect:true,mountedFieldExactReplay:true,elapsed48HoursVerified:false,globalLockOrderApproved:false},
   A1_A2:{isolatedLegacyCoverageAndCustodyVerified:true,accountingDocumentMismatches:0,liabilityDifference:0,localV2Blockers:0,hostedCutoverApproved:false}
  },
  unresolvedGates:["FULL_SCHEMA_ACCEPTANCE","FULL_CALLER_CLOSURE_APPROVED","GLOBAL_LOCK_ORDER_APPROVED","FULL_RUNTIME_BROWSER_ACCEPTANCE","APP_OWNERSHIP_APPROVED","PAYMENT_VISIBILITY_ACCEPTANCE","SEED_DATA_ACCEPTANCE"],
  cbAFinalAccepted:false,releaseAuthorized:false,hostedDeletionAuthorized:false};
}
// The A5 catalog report is prepared before runtime verification. Bind the
// positive witness separately, without turning local evidence into retirement.
export function bindLocalMobileReplacementForA5(revision, summary, evidence){
 const restored=verifyLocalMobileSuspensionEvidence(evidence,revision);
 assert.deepEqual(summary?.mobileSuspension,restored,"mobile summary differs from linked restored evidence");
 assert.equal(summary.runtimeReplacementTested,true);
 assert.equal(summary.sqlConcurrencyPassed,true);
 for(const flag of ["externalCallerClosureApproved","historicalRetirementAuthorized","fullAuthBrowserAndroidApproved"])
  assert.equal(summary[flag],false,flag);
 return {revision,scope:"same-revision disposable restore only",
  localConcurrentHttpSingleDeviceVerified:restored.sessionReplacement.concurrentHttpTouchVsRecoverySingleDevice,
  localSqlConcurrencyVerified:true,externalCallerClosureApproved:false,
  historicalRetirementAuthorized:false,hostedAndroidApproved:false};
}

// Recompute A5 review evidence at aggregation time, not just the booleans
// in the producer summary. This verifies custody; it does not approve ownership.
export function verifyUnifiedA5Review(revision, acceptance, catalog, comparison, disposition, historical, adjacency, archiveBytes, reviewedArchiveBytes){
 assert.deepEqual(archiveBytes,reviewedArchiveBytes,"protected archive differs from reviewed source");
 assert.deepEqual(acceptance.ownershipBoundary,
  verifyOwnershipBoundary(catalog,comparison,disposition,revision),"ownership frontier differs from exact inputs");
 assert.deepEqual(acceptance.incomingCatalogReview,
  reconcileIncomingReview(catalog,disposition,adjacency),"incoming dependency review differs from exact inputs");
 const protectedIds=comparison.historicalOnly.map(row=>row.id.replace(/,\s+/g,",").replace(/\btimestamptz\b/g,"timestamp with time zone"));
 assert.equal(protectedIds.length,10,"unexpected protected archive scope");
 assert.deepEqual(acceptance.protectedArchiveFingerprintReview,
  verifyProtectedArchiveFingerprints(JSON.parse(archiveBytes),historical,protectedIds),"protected archive summary differs from exact inputs");
 const exact=(rows,field)=>{
  const matches=rows.filter(row=>row[field]===sequenceIdentity);
  assert.equal(matches.length,1,"missing or ambiguous SMS sequence evidence: "+field);
  return matches[0];
 };
 const acl=verifySmsSequenceAclChange(exact(historical.objects,"id"),exact(catalog.objects,"id"),
  exact(adjacency.entries,"identity"),exact(catalog.archivedAlgorithmRootDependencies,"identity"));
 assert.deepEqual(acl,disposition.counts.sequenceAclReview,"sequence ACL disposition differs from exact inputs");
 assert.deepEqual(acceptance.sequenceAclReview,acl,"sequence ACL summary differs from exact inputs");
}
// An optional separate rehearsal never substitutes for the parked run.
// Only exact same-revision, byte-bound evidence can record local success.
export function bindUnparkedSchemaProof(revision,outcome,proof,repairedPackage,applicationSha,joined){
 assert.ok(["success","failure","skipped","cancelled"].includes(outcome),"unknown unparked probe outcome");
 const closed={workerIsolationApproved:false,parkedGateWaived:false,runtimeCloneSafe:false,hostedInstallAuthorized:false,releaseAuthorized:false};
 if(outcome!=="success")return {status:"SEPARATE_SCHEMA_ONLY_PROBE_NOT_PROVEN",outcome,...closed};
 assert.equal(proof.format,"powerhub-cba-unparked-schema-observation-v1");
 assert.equal(proof.revision,revision);
 assert.equal(proof.imageId,"sha256:407e2a430da86b95e9bd135dc2fab113265a6074d9c64b20e4f098829c98f626");
 assert.equal(proof.archive_sha256,repairedPackage.archivedImportSha256);
 assert.equal(proof.draft_sha256,repairedPackage.repairedDraftSha256);
 assert.equal(proof.sourceApplicationSha256,applicationSha);
 assert.equal(proof.expectedDefinitionDeltaCount,repairedPackage.repairCount);
 assert.equal(proof.independentCatalogParityVerified,false);
 assert.equal(proof.emptyTables,repairedPackage.emptyTables);
 assert.equal(proof.observedPreloadedWorkers,2);
 assert.equal(proof.localNetHookBodySha256,"6643547db9e172d225b347cc5473776165a91c2ae6d346c51bf90be143250c19");
 assert.equal(proof.localNetHookDefinitionSha256,"159e0cf1781d6487641862d1b91ba1cf9e83fb7a3ca888c7fabf5de783c4c68e");
 assert.ok(Number.isSafeInteger(proof.total_top_level_statements)&&proof.total_top_level_statements>0);
 for(const flag of ["ordered_classes_equal","workerVisibleQueueAndJobsAbsent","networkInterfacesOnlyLoopback","providerHooksUnchanged","disposableClientsDrained","independentArchiveJoinStillRequired"])assert.equal(proof[flag],true);
 for(const flag of ["hosted","hosted_import_authorized","release_authorized",...Object.keys(closed)])assert.equal(proof[flag],false);
 assert.deepEqual(Object.keys(proof.workerDefaults).sort(),["pg_cron","pg_net"]);
 assert.equal(proof.workerDefaults.pg_net,"0.20.4");assert.match(proof.workerDefaults.pg_cron,/^[0-9]+\.[0-9]+(\.[0-9]+)?$/);
 for(const d of Object.values(proof.hookDependencies))assert.match(d,/^[a-f0-9]{64}$/);
 assert.deepEqual(Object.keys(proof.hookDependencies).sort(),["delegateSha256","dependencySha256"]);
 assert.equal(joined.format,"powerhub-cba-unparked-schema-joined-proof-v1");
 assert.equal(joined.revision,revision);assert.equal(joined.archiveSha256,repairedPackage.archivedImportSha256);
 assert.equal(joined.draftSha256,repairedPackage.repairedDraftSha256);assert.equal(joined.parkedCatalogParityVerified,true);
 assert.equal(joined.emptyTables,repairedPackage.emptyTables);assert.equal(joined.definitionDeltas,repairedPackage.repairCount);
 assert.equal(joined.repairedDumpComparisonSha256,proof.repairedDumpComparisonSha256);
 assert.equal(joined.rollbackRehearsalVerified,true);assert.equal(proof.rollbackRehearsal.scope,"disposable-only");
 assert.equal(proof.rollbackRehearsal.committed,false);assert.equal(proof.rollbackRehearsal.hosted,false);
 assert.equal(joined.rollbackBaselineSha256,proof.rollbackRehearsal.baselineBeforeSha256);
 assert.equal(joined.rollbackBaselineSha256,proof.rollbackRehearsal.baselineAfterSha256);assert.match(joined.rollbackBaselineSha256,/^[a-f0-9]{64}$/);
 for(const flag of ["hosted",...Object.keys(closed)])assert.equal(joined[flag],false);
 return {status:"DISPOSABLE_SCHEMA_ONLY_SEMANTIC_PROOF_JOINED",outcome,observedPreloadedWorkers:2,emptyTables:proof.emptyTables,
  byteExactSameRevision:true,rollbackRehearsalVerified:true,workerVisibleQueueAndJobsAbsent:true,networkInterfacesOnlyLoopback:true,...closed};
}
function main(){
 const [revision,runsPath,dir,ledgerDir,output,providerProbeDir,parkedJoinDir]=process.argv.slice(2);
 assert.ok(output&&[7,9].includes(process.argv.length));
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
 assert.deepEqual(read("target-readiness-probe.sql"),readFileSync(new URL("./pr359-cba-target-catalog-readiness.sql",import.meta.url)),"restored readiness probe differs from source");
 verifyRestoredTargetReadiness(JSON.parse(read("restored-target-catalog-readiness.json")));
 assert.deepEqual(read("lock-cohort-probe.sql"),readFileSync(new URL("./pr359-cba-target-lock-cohort.sql",import.meta.url)),"restored lock probe differs from source");
 assert.deepEqual(acceptance.restoredLockCohort,verifyRestoredLockCohort(read("restored-lock-cohort.txt").toString("utf8")),"restored lock cohort differs from exact inputs");

 const j=name=>JSON.parse(read(name));
 const historical=JSON.parse(readFileSync(new URL("../docs/security/pr359-r4-staging-live-ownership-fingerprints-20261123.json",import.meta.url)));
 const catalog=j("candidate-catalog.json"),disposition=j("a5-disposition.json");
 const repairedPackage=verifyRepairedPackageReceipt(revision,read("verified-import.sql"),catalog,j("repaired-package-disposable-receipt.json"));
 assert.deepEqual(acceptance.repairedPackage,repairedPackage,"repaired package summary differs from exact peer receipt");
 const adjacency=JSON.parse(readFileSync(new URL("../docs/security/pr359-r4-staging-root-dependency-digests-20261123.json",import.meta.url)));
 verifyUnifiedA5Review(revision,acceptance,catalog,j("candidate-identity-comparison.json"),disposition,historical,adjacency,
  read("historical-live-source-archive.json"),
  readFileSync(new URL("../docs/security/pr359-cba-historical-live-source-archive-20261216.json",import.meta.url)));
 assert.deepEqual(acceptance.applicationSourceCohort,
  verifyApplicationSourceCohort(catalog,disposition,historical,j("source-inventory.json"),read("application-schema.sql").toString("utf8"),readFileSync),
  "application cohort provenance differs from exact inputs");
 assert.deepEqual(acceptance.applicationOwnershipMetadata,verifyApplicationOwnershipMetadata(catalog,disposition,historical),"application ownership metadata differs from exact inputs");
 assert.deepEqual(acceptance.newApplicationRisk,verifyNewApplicationRisk(catalog,disposition,historical),"new root risk summary differs from exact inputs");

 assert.deepEqual(acceptance.disposableRuntimeBoundary,
  reportDisposableRuntimeBoundary(read("application-schema.sql").toString("utf8"),
   readFileSync(new URL("../server/financial-deposit-correction-candidate-router.ts",import.meta.url),"utf8"),
   readFileSync(new URL("../server/offline-reading-runtime-router.ts",import.meta.url),"utf8")),
  "disposable runtime restriction inventory differs from exact inputs");
 const restoredBrowser=verifyLocalBrowserEvidence(j("local-browser-evidence.json"),revision);
 assert.deepEqual(acceptance.browser,{...restoredBrowser,offlineBusinessWorkflowApproved:false,hostedBrowserApproved:false},
  "browser summary differs from linked restored evidence");
 const restoredCollector=verifyLocalCollectorRaceEvidence(JSON.parse(read("local-collector-race.json")),revision);
 assert.deepEqual(acceptance.collectorLockBoundary,restoredCollector,"collector summary differs from linked restored evidence");
 const {definitions,localForeignKeys,incomingForeignKeys,adjacentRelationTriggers}=readProbe(read("restored-lock-cohort.txt").toString("utf8"));
 const warehouseFkEvidence=bindObservedWarehouseForeignKeys(restoredCollector.warehouseForeignKeyObservedEdges,localForeignKeys);
 const result=evaluateUnifiedCandidate(revision,JSON.parse(readFileSync(runsPath,"utf8")),acceptance,manifest);
 assert.ok(acceptance.evidenceHashes["local-company-evidence.json"],"missing exact company evidence digest");
 const supportRepairFile="support-inbox-repair-candidate.sql";
 const originalImportState=inspectHostedImport(read("verified-import.sql").toString("utf8")).supportInbox;
 assert.equal(originalImportState.result,"SUPPORT_INBOX_REPAIR_REQUIRED");
 assert.ok(acceptance.evidenceHashes[supportRepairFile],"missing exact support inbox repair digest");
 assert.deepEqual(read(supportRepairFile),readFileSync(new URL("./pr359-cba-support-inbox-repair.sql",import.meta.url)));
 assert.deepEqual(acceptance.supportInboxRepair,{rollbackRehearsalPassed:true,overlayIncludedInOriginalImport:false,originalImportState,
  hostedInstallAuthorized:false,operatorCoverageVerified:false});
 result.supportInboxRepair=acceptance.supportInboxRepair;
 result.localCompany=verifyLocalCompanyEvidence(j("local-company-evidence.json"),revision);
 assert.deepEqual(acceptance.localCompany,result.localCompany,"company summary differs from exact restored evidence");
 result.warehouseFkEvidence=warehouseFkEvidence;
 result.depositGlDependencyEvidence=bindDepositGlDependencies(incomingForeignKeys);
 result.observedPartialLockOrder=buildValidatedCollectorLockOrder(restoredCollector);
 result.batches.A3_A4.immediateReceiptExpenseBothOrders={
  registeredAndWalkin:restoredCollector.scopedLockChecks.immediateReceiptExpenseBothStartOrders,
  sharedAccountWaitObserved:true,scope:"disposable restore only; no universal lock rank",
  globalOrderApproved:false};
 result.batches.A3_A4.receiptTransferBothOrders={
  fourPaymentAndDateModes:restoredCollector.scopedLockChecks.receiptModesTransferBothStartOrders,
  sharedStockKeyObserved:true,scope:"disposable restore only; no universal lock rank",
  globalOrderApproved:false};
 // Negative contention is not a lock-rank edge. These two D6 fixtures held
 // the exact calendar key and completed with an empty or linked-expense
 // snapshot while the observed site account row was locked independently.
 result.scopedD6AccountNonWait={cases:restoredCollector.d6AccountIndependenceCases,
  scope:"empty and linked-expense historical close in disposable restore",globalOrderApproved:false};
 result.stockParentUnionAtDelta=bindStockParentUnionAtDelta(restoredCollector.stockParentsHeldAtDelta,
  warehouseFkEvidence,adjacentRelationTriggers);
 result.batches.A5.repairedPackage=repairedPackage;
 result.batches.A5.applicationOwnershipMetadata=acceptance.applicationOwnershipMetadata;
 result.batches.A5.newApplicationRisk=acceptance.newApplicationRisk;
 result.batches.A5.seedEngineering=verifyLocalSeedEngineering(acceptance,read,manifest,readFileSync(new URL("../docs/security/pr359-cba-owner-baseline-direction-20261219.md",import.meta.url)));
 if(providerProbeDir){
  const outcome=readFileSync(join(providerProbeDir,"unparked-schema-proof-outcome.txt"),"utf8").trim();
  const appSha=createHash("sha256").update(read("application-schema.sql")).digest("hex");
  if(outcome==="success"){
   try{
    const readProbe=name=>readFileSync(join(providerProbeDir,name));
    const proof=JSON.parse(readProbe("unparked-schema-proof.json"));
    const joined=verifyUnparkedSchemaJoin(revision,read,name=>readFileSync(join(parkedJoinDir,name)),readProbe);
    result.batches.A5.unparkedSchemaProof=bindUnparkedSchemaProof(revision,outcome,proof,repairedPackage,appSha,joined);
   }catch(error){
    // The optional feasibility observation cannot override the strict parked
    // workflow. Report its failure explicitly instead of promoting a join.
    console.error("PR359_CBA_UNPARKED_SCHEMA_JOIN_MISMATCH "+String(error.message).split("\n")[0].slice(0,250));
    result.batches.A5.unparkedSchemaProof={...bindUnparkedSchemaProof(revision,"failure",null,repairedPackage,appSha),outcome:"join_mismatch"};
   }
  }else result.batches.A5.unparkedSchemaProof=bindUnparkedSchemaProof(revision,outcome,null,repairedPackage,appSha);
  console.log("PR359_CBA_UNPARKED_SCHEMA_PROBE_JOIN "+JSON.stringify(result.batches.A5.unparkedSchemaProof));
 }

 result.batches.A5.managedSourceBinding=verifyManagedSourceSections(catalog,disposition,read("application-schema.sql").toString("utf8"));
 result.batches.A5.historicalDispositionReview=acceptance.ownershipBoundary.historicalDispositionReview;
 result.batches.A5.canonicalLegacyContractReview=reviewCanonicalLegacyContracts(catalog,
  j("historical-live-source-archive.json"),result.batches.A5.historicalDispositionReview);
 result.batches.A5.mobileSessionReplacementEvidence=bindLocalMobileReplacementForA5(revision,
  acceptance.mobileSession,j("local-mobile-suspension-evidence.json"));
 result.payrollPayoutEvidence=bindObservedPayrollPayout(restoredCollector.scopedLockChecks,definitions);
 result.batches.A5.repairedHistoricalExecution=verifyRepairedHistory(revision,j("source-inventory.json"),
  JSON.parse(readFileSync(join(ledgerDir,"cba-repaired-historical-execution.json"),"utf8")),
  readFileSync(join(ledgerDir,"cba-repaired-dated-execution.tsv")));
 writeFileSync(output,JSON.stringify(result,null,2)+"\n",{flag:"wx"});
 console.log("PR359_CBA_A5_APPLICATION_OWNERSHIP_METADATA_PASS "+JSON.stringify(acceptance.applicationOwnershipMetadata.counts)+" hosted_ownership=false");
 console.log("PR359_CBA_A5_NEW_APPLICATION_RISK_PASS "+JSON.stringify(acceptance.newApplicationRisk.counts)+" ownership=false dependency_closure=false");
 console.log("PR359_CBA_OWNER_APPROVED_LOCAL_SEED_ENGINEERING_PASS reference_rows=150 relations=11 articles=27 synthetic_author=true hosted=false");
 console.log("PR359_CBA_UNIFIED_TECHNICAL_ACCEPTANCE_PASS revision="+revision+"; CB_A_FINAL_ACCEPTANCE=FALSE");
}
if(process.argv[1]&&import.meta.url===pathToFileURL(process.argv[1]).href)main();
