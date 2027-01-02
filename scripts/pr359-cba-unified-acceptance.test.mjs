import {readFileSync} from "node:fs";
import {reviewWhatsAppOutboundReadiness} from "./pr359-cba-whatsapp-outbound-readiness.mjs";
import assert from "node:assert/strict";
import test from "node:test";
import {bindUnparkedSchemaProof,bindLocalMobileReplacementForA5,evaluateUnifiedCandidate,requiredRuns,verifyUnifiedA5Review} from "./pr359-cba-unified-acceptance.mjs";
import {approvedSeedContentDigests} from "./pr359-cba-reference-seed-contract.mjs";
const revision="a".repeat(40);
function fixture(){
 const runs=requiredRuns.map((r,i)=>({id:i+1,name:r.name,workflow_id:r.workflowId,head_sha:revision,head_branch:"test/cba-runtime-integration-20261207",event:"push",status:"completed",conclusion:"success",jobs:r.jobs.map((name,j)=>({id:100*i+j+1,name,run_id:i+1,head_sha:revision,status:"completed",conclusion:"success"}))}));
 const manifest=new Map([["commit",revision],
 ...["independent_restore_passed","independent_payment_visibility_passed","independent_committed_payment_queue_passed","independent_a2_committed_source_crosswalk_passed","independent_a2_late_and_backlog_passed","independent_finance_fk_parent_replay_passed","independent_a2_legacy_scope_and_custody_passed","candidate_only"].map(k=>[k,"true"]),
 ...["release_authorized","ownership_approved","historical_replay_accepted","seed_data_accepted","identity_transfer_accepted"].map(k=>[k,"false"])]);
 const acceptance={revision,format:"powerhub-cba-clean-build-acceptance-v1",scope:"independently restored new empty candidate only",cleanCandidateCompositionAccepted:true,
 financialCorrections:{signupDepositMountedRetryVerified:true,technicalMappingAcceptance:{technicalTestsPassed:true},accountingDocumentClosure:{documentMismatches:0,orphanJournalEntries:0,liabilityDifference:0},quickDepositReceipt:{separatePostingVerified:true,automaticGL:false},operationalCutoverApproved:false},
 messaging:{committedSourceCrosswalkPassed:true,committedPaymentQueuePassed:true,independentLateDiscoveryAndBacklogPassed:true,localV2Preflight:{legacyOrActiveRunBlockers:0,unfencedMessages:0,cutoverAuthorized:false},hostedCutoverApproved:false},
 browser:{revision,verificationOnlyReconnectVerified:true,sameCycleRecoveryEvidence:{realAuthenticatedHttp:true,syntheticHistoricalGrant:true,freshCommittedGrant:true,expiredAloneDenied:true,foreignDeviceDenied:true,exactReplay:true,changedPayloadDenied:true,pendingReviewRows:1,invoiceRows:0,crossCycleApproved:false},mountedFieldQueueEvidence:{financialOrMessagingQueries:0},ownMountedFieldColdCapture:{elapsed48Hours:false},ownMountedFieldReplay:{unconfirmedCommitRetainedDraft:true,exactAuthenticatedReplay:true,acknowledgedAfterReload:true,pendingReviewRows:1,invoiceRows:0,issuanceDisabled:true},hostedBrowserApproved:false,offlineBusinessWorkflowApproved:false},
 restoredLockCohort:{scope:"restored catalog fingerprints only",relations:14,routines:10,routineDigest:"c".repeat(64),triggerDefinitions:39,foreignKeys:82,localFkDetailDigest:"e".repeat(64),localFkWithReferentialWrites:2,incomingExternalForeignKeys:32,incomingFkDetailDigest:"d".repeat(64),incomingFkWithReferentialWrites:4,hostedCompatibilityApproved:false,globalOrderApproved:false},
 collectorLockBoundary:{revision,closeWaitObservedInAllCases:true,notificationsQueued:0,scopedLockChecks:{interSiteGlAccountOrderAndReplay:true,interSiteTransferAndGlBothStartOrders:true,interSiteGlExpenseBothStartOrders:true,interSiteGlAgainstActualMonthClose:true,interSiteTransferCalendarBeforeSettlement:true,interSiteSettlementLowerScopeFirstAndExactReplay:true,interSiteGlBothCloseKeysBeforeGlSites:true,currentCloseWaitsOnInterSiteTransferThenRejects:true,accountBeforeSiteLinkAndRollback:true,payrollRunBeforeAllocationAndCash:true,stockCorrectionBeforeHistoricalCloseAndExactReplay:true,historicalCloseWaitsOnCorrectionAndBothRollBack:true},globalLockOrderApproved:false},
 ownershipBoundary:{catalogCoverageVerified:true,unresolvedFrontierCount:346,dependencyClosureApproved:false},
 applicationSourceCohort:{scope:"exact source and dump provenance only",catalogRoots:1,rows:[{}],counts:{newCandidate:1,definitionOnly:0,structureOnly:0},ownershipApproved:false,dependencyClosureApproved:false,retirementApproved:false},
 disposableRuntimeBoundary:{scope:"current disposable candidate runtime restriction inventory",databaseRoutines:Array.from({length:12},(_,i)=>({signature:"fixture-"+i,disposableDatabaseOnly:true})),triggerAttachments:[{}],localServerRoutes:{depositCorrections:{localDevelopmentOnly:true},offlineReadings:{localDevelopmentOnly:true}},hostedCompatibilityApproved:false,guardRemovalAuthorized:false,releaseAuthorized:false},
 incomingCatalogReview:{ownershipFrontierUnchanged:346},sequenceAclReview:{ownerUnchanged:true,removedBrowserRoleGrants:["anon","authenticated"]},
 protectedArchiveFingerprintReview:{identities:Array.from({length:10},(_,i)=>"identity-"+i),functionDefinitionAclOwnerAndModeMatched:true,relationAclOwnerAndApplicableRlsMatched:true,relationStructureVerified:true,relationStructureCount:6,fullExecutableDdlVerified:false,ownershipApproved:false,retirementApproved:false},
 approvedSeedContent:{exactOwnerReviewedContent:true,operationalInstallAuthorized:false},
 evidenceHashes:{...approvedSeedContentDigests,...Object.fromEntries(["verified-import.sql","repaired-package-disposable-receipt.json","verified-candidate-manifest.txt","independent-parity-report.json","local-accounting-document-closure.json","local-v2-preflight.json","local-browser-evidence.json","local-collector-race.json","local-mobile-suspension-evidence.json","a5-disposition.json","candidate-catalog.json","candidate-identity-comparison.json","historical-live-source-archive.json","reference-seed-committed-counts.json","target-readiness-probe.sql","restored-target-catalog-readiness.json","lock-cohort-probe.sql","restored-lock-cohort.txt","application-schema.sql","source-inventory.json"].map(name=>[name,"c".repeat(64)]))},
 exposedRelationBoundary:{tables:177,rlsEnabled:177,dangerousBrowserGrants:0},
 referenceSeed:{localRestorePassed:true,rows:150,releaseSeedAccepted:false},
 knowledgeSeed:{localBootstrapPassed:true,articles:27,identityTransferApproved:false},
 historicalReplayAccepted:false,ownershipApproved:false,globalCallerClosureApproved:false,globalLockOrderApproved:false,hostedDeletionAuthorized:false,releaseAuthorized:false,cbAFinalAccepted:false,destructiveAllowlist:[]};
 return [revision,runs,acceptance,manifest];
}
test("aggregates four successful same-revision workflows without claiming final acceptance",()=>{
 const r=evaluateUnifiedCandidate(...fixture());
 assert.equal(r.technicalCandidatePassed,true);assert.equal(r.cbAFinalAccepted,false);
 assert.equal(r.runs.reduce((sum,x)=>sum+x.jobCount,0),26);
 assert.equal(requiredRuns.at(-1).jobs.includes("disposable-provider-build-probe"),true);
 assert.equal(r.unresolvedGates.length,7);
 assert.equal(r.unresolvedGates.includes("HISTORICAL_REPLAY_ACCEPTANCE"),false);
 assert.equal(r.unresolvedGates.includes("FULL_RUNTIME_BROWSER_ACCEPTANCE"),true);
 assert.deepEqual(r.cleanStartBaseline,{status:"CLEAN_START_ROUTE_OWNER_APPROVED",
  originalHistoricalReplay:{status:"ARCHIVED_NOT_ACCEPTED",historicalReplayAccepted:false,blocksCleanStart:false}});
 assert.equal(r.batches.A5.exactOwnerReviewedSeedContent,true);
 assert.equal(r.batches.A3_A4.historicalStockCorrectionAgainstRealCloseBothStartOrders,true);
 assert.equal(r.batches.A3_A4.financeReplayWithLockedParents,true);
 assert.equal(r.batches.A3_A4.interSiteGlAgainstActualMonthClose,true);
 assert.equal(r.batches.A3_A4.interSiteTransferCalendarBeforeSettlement,true);
 assert.equal(r.batches.A3_A4.interSiteGlBothCloseKeysBeforeGlSites,true);
 assert.equal(r.batches.A3_A4.currentCloseWaitsOnInterSiteTransferThenRejects,true);
 assert.equal(r.batches.A3_A4.accountBeforeSiteLinkAndRollback,true);
 assert.equal(r.batches.A3_A4.payrollRunBeforeAllocationAndCash,true);
 assert.equal(r.batches.A1_A2.isolatedLegacyCoverageAndCustodyVerified,true);
 assert.equal(r.batches.A1_A2.hostedCutoverApproved,false);
 assert.equal(r.launchMessagingCapability.outboundWhatsAppVerified,false);
 assert.equal(r.launchMessagingCapability.hostedProviderCustodyVerified,false);
 assert.equal(r.batches.A3_A4.mountedFieldExactReplay,true);
 assert.equal(r.batches.A3_A4.elapsed48HoursVerified,false);
 assert.deepEqual(r.matchedEnvironmentOperationalVerification,{status:"OWNER_DEFERRED_NOT_RUN",blocksCurrentBatch:false,verified:false});
 assert.equal(r.releaseAuthorized,false);
});
test("records only the optional repaired Storage job as non-authorizing supplemental metadata",()=>{
 const original=evaluateUnifiedCandidate(...fixture());
 assert.equal(original.supplementalEvidence.repairedStoragePreparation.observed,false);
 assert.equal(original.supplementalEvidence.repairedStoragePreparation.actualStorageApiAccepted,false);
 for(const [status,conclusion] of [["completed","success"],["completed","failure"],["completed","skipped"],["completed","cancelled"],["in_progress",null],["queued",null],["pending",null]]){
  const args=fixture(),historical=args[1].at(-1);
  historical.jobs.push({id:999,name:"repaired-storage-preparation",run_id:historical.id,head_sha:revision,status,conclusion});
  const observed=evaluateUnifiedCandidate(...args);
  assert.deepEqual(observed.runs,original.runs,"optional job must not count toward required evidence");
  assert.equal(observed.technicalCandidatePassed,true);
  assert.deepEqual(observed.supplementalEvidence.repairedStoragePreparation,{
   status:"SEPARATE_REPAIRED_STORAGE_JOB_NOT_ACCEPTANCE",
   actualStorageApiAccepted:false,storageReceiptVerified:false,hosted:false,releaseAuthorized:false,
   observed:true,jobId:999,runId:historical.id,jobStatus:status,jobConclusion:conclusion,
  });
  assert.equal(observed.cbAFinalAccepted,false);assert.equal(observed.releaseAuthorized,false);
  assert.deepEqual(observed.unresolvedGates,original.unresolvedGates);
 }
});
test("optional repaired Storage job cannot replace or weaken a required job, or widen the reviewed workflow",()=>{
 function withOptional(){
  const args=fixture(),historical=args[1].at(-1);
  historical.jobs.push({id:999,name:"repaired-storage-preparation",run_id:historical.id,head_sha:revision,status:"completed",conclusion:"success"});
  return args;
 }
 for(const mutate of [
  x=>x[1].at(-1).jobs.shift(),
  x=>x[1].at(-1).jobs[0].conclusion="failure",
  x=>x[1].at(-1).jobs[0].status="in_progress",
  x=>x[1].at(-1).jobs.at(-1).name="unreviewed-optional",
  x=>x[1].at(-1).jobs.push({...x[1].at(-1).jobs.at(-1),id:1000}),
  x=>x[1].at(-1).jobs.at(-1).id=x[1][0].jobs[0].id,
  x=>x[1].at(-1).jobs.at(-1).head_sha="b".repeat(40),
  x=>x[1].at(-1).jobs.at(-1).run_id=x[1][0].id,
  x=>{const job=x[1].at(-1).jobs.pop();x[1][0].jobs.push({...job,run_id:x[1][0].id});},
  x=>x[1].at(-1).jobs.at(-1).status="unknown",
  x=>x[1].at(-1).jobs.at(-1).conclusion=null,
  x=>x[1].at(-1).jobs.at(-1).status="queued",
  x=>x[1].at(-1).jobs.at(-1).conclusion="unreviewed",
  x=>x[1].at(-1).conclusion="failure",
 ]){
  const args=withOptional();mutate(args);assert.throws(()=>evaluateUnifiedCandidate(...args));
 }
});
test("rejects stale, incomplete, failed, duplicated or widened evidence",()=>{
 for(const mutate of [
  x=>x[1][0].head_sha="b".repeat(40),x=>x[1][0].jobs[0].head_sha="b".repeat(40),
  x=>x[2].browser.sameCycleRecoveryEvidence=undefined,x=>x[2].browser.sameCycleRecoveryEvidence.pendingReviewRows=2,
  x=>delete x[2].browser.ownMountedFieldReplay,x=>x[2].browser.ownMountedFieldReplay.invoiceRows=1,
  x=>x[2].browser.ownMountedFieldColdCapture.elapsed48Hours=true,x=>x[2].browser.hostedBrowserApproved=true,
  x=>x[1][0].jobs.pop(),x=>x[1][0].jobs[1].id=x[1][0].jobs[0].id,x=>x[1][0].conclusion="failure",
  x=>x[1][0].jobs[0].conclusion="skipped",x=>x[1][1].name=x[1][0].name,
  x=>x[1][0].jobs[0].name="replacement-success",x=>x[1][0].workflow_id=x[1][1].workflow_id,
  x=>x[1][1].jobs[0].id=x[1][0].jobs[0].id,
  x=>delete x[2].evidenceHashes["verified-import.sql"],
  x=>delete x[2].evidenceHashes["repaired-package-disposable-receipt.json"],
  x=>delete x[2].evidenceHashes["historical-live-source-archive.json"],
  x=>delete x[2].evidenceHashes["local-mobile-suspension-evidence.json"],
  x=>delete x[2].evidenceHashes["candidate-catalog.json"],
  x=>delete x[2].evidenceHashes["candidate-identity-comparison.json"],
  x=>delete x[2].evidenceHashes["target-readiness-probe.sql"],
  x=>delete x[2].evidenceHashes["restored-lock-cohort.txt"],
  x=>delete x[2].restoredLockCohort,
  x=>x[2].restoredLockCohort.routines=9,
 x=>x[2].restoredLockCohort.incomingFkWithReferentialWrites=33,
 x=>delete x[2].restoredLockCohort.localFkDetailDigest,
 x=>x[2].restoredLockCohort.localFkWithReferentialWrites=83,
 x=>delete x[2].restoredLockCohort.incomingFkDetailDigest,
  x=>x[2].restoredLockCohort.globalOrderApproved=true,
  x=>delete x[2].evidenceHashes["restored-target-catalog-readiness.json"],
  x=>delete x[2].evidenceHashes["reference-seed-projection.sql"],
  x=>x[2].evidenceHashes["knowledge-seed-candidate.sql"]="e".repeat(64),
  x=>x[2].approvedSeedContent.operationalInstallAuthorized=true,
  x=>x[2].protectedArchiveFingerprintReview.identities[0]=x[2].protectedArchiveFingerprintReview.identities[1],
  x=>x[2].protectedArchiveFingerprintReview.retirementApproved=true,
  x=>x[2].protectedArchiveFingerprintReview.relationStructureCount=5,
  x=>x[2].protectedArchiveFingerprintReview.relationStructureVerified=false,
  x=>x[2].protectedArchiveFingerprintReview.fullExecutableDdlVerified=true,
  x=>x[2].financialCorrections.accountingDocumentClosure.liabilityDifference=1,
  x=>delete x[2].financialCorrections.signupDepositMountedRetryVerified,
  x=>x[2].financialCorrections.signupDepositMountedRetryVerified=false,
  x=>x[2].messaging.localV2Preflight.unfencedMessages=1,x=>x[2].browser.verificationOnlyReconnectVerified=false,
  x=>delete x[2].collectorLockBoundary.scopedLockChecks.accountBeforeSiteLinkAndRollback,
  x=>delete x[2].collectorLockBoundary.scopedLockChecks.interSiteGlAccountOrderAndReplay,
  x=>x[2].collectorLockBoundary.scopedLockChecks.interSiteTransferAndGlBothStartOrders=false,
  x=>x[2].collectorLockBoundary.scopedLockChecks.interSiteGlExpenseBothStartOrders=false,
  x=>delete x[2].collectorLockBoundary.scopedLockChecks.interSiteGlExpenseBothStartOrders,
  x=>x[2].collectorLockBoundary.scopedLockChecks.interSiteGlAgainstActualMonthClose=false,
  x=>delete x[2].collectorLockBoundary.scopedLockChecks.interSiteGlAgainstActualMonthClose,
  x=>x[2].collectorLockBoundary.scopedLockChecks.interSiteTransferCalendarBeforeSettlement=false,
  x=>delete x[2].collectorLockBoundary.scopedLockChecks.interSiteTransferCalendarBeforeSettlement,
  x=>x[2].collectorLockBoundary.scopedLockChecks.interSiteGlBothCloseKeysBeforeGlSites=false,
  x=>delete x[2].collectorLockBoundary.scopedLockChecks.interSiteGlBothCloseKeysBeforeGlSites,
  x=>x[2].collectorLockBoundary.scopedLockChecks.currentCloseWaitsOnInterSiteTransferThenRejects=false,
  x=>delete x[2].collectorLockBoundary.scopedLockChecks.currentCloseWaitsOnInterSiteTransferThenRejects,
  x=>x[2].collectorLockBoundary.scopedLockChecks.payrollRunBeforeAllocationAndCash=false,
  x=>delete x[2].collectorLockBoundary.scopedLockChecks.stockCorrectionBeforeHistoricalCloseAndExactReplay,
  x=>x[2].collectorLockBoundary.scopedLockChecks.stockCorrectionBeforeHistoricalCloseAndExactReplay=false,
  x=>delete x[2].collectorLockBoundary.scopedLockChecks.historicalCloseWaitsOnCorrectionAndBothRollBack,
  x=>x[2].collectorLockBoundary.revision="b".repeat(40),x=>x[2].sequenceAclReview.ownerUnchanged=false,
  x=>x[2].applicationSourceCohort.ownershipApproved=true,
  x=>x[2].applicationSourceCohort.catalogRoots=2,
  x=>delete x[2].disposableRuntimeBoundary,
  x=>x[2].disposableRuntimeBoundary.databaseRoutines.pop(),
  x=>x[2].disposableRuntimeBoundary.hostedCompatibilityApproved=true,
  x=>x[2].disposableRuntimeBoundary.guardRemovalAuthorized=true,
  x=>x[2].disposableRuntimeBoundary.localServerRoutes.offlineReadings.localDevelopmentOnly=false,
  x=>x[2].ownershipBoundary.dependencyClosureApproved=true,x=>x[2].cbAFinalAccepted=true,
  x=>x[3].delete("independent_a2_legacy_scope_and_custody_passed"),
  x=>x[3].set("independent_a2_legacy_scope_and_custody_passed","false"),
  x=>x[3].delete("independent_finance_fk_parent_replay_passed"),
  x=>x[3].set("independent_finance_fk_parent_replay_passed","false"),
  x=>x[2].destructiveAllowlist.push("public.example"),x=>x[3].set("commit","b".repeat(40))
 ]){
  const args=fixture();mutate(args);assert.throws(()=>evaluateUnifiedCandidate(...args));
 }
});

test("A5 aggregation rejects substitute archive bytes before trusting summaries",()=>{
 const reviewed=Buffer.from('{"scope":"reviewed"}');
 const substitute=Buffer.from('{"scope":"replacement"}');
 assert.throws(()=>verifyUnifiedA5Review(revision,fixture()[2],{},{},{},{},{},substitute,reviewed),
  /protected archive differs from reviewed source/);
});

test("a callback or a changed worker never proves outbound WhatsApp readiness",()=>{
 const current=reviewWhatsAppOutboundReadiness();
 assert.equal(current.reviewedSourcesExact,true);
 assert.deepEqual(current.automaticDispatchChannels,["sms"]);
 assert.equal(current.whatsappPaymentReceiptRouteAvailable,false);
 for(const source of ["server/launch-messaging-admission.ts","server/_core/index.ts","server/invoice-due-supabase-reader.ts"]){
  const guardDrift=reviewWhatsAppOutboundReadiness(path=>path===source
   ? Buffer.from("changed launch ingress") : readFileSync(new URL("../"+path,import.meta.url)));
  assert.equal(guardDrift.status,"SOURCE_CHANGED_REVIEW_REQUIRED");
  assert.equal(guardDrift.legacyProducerSourcesExact,true);
  assert.equal(guardDrift.connectionCheckAndStatusCallbackImplemented,null);
  assert.equal(guardDrift.outboundWhatsAppVerified,false);
  assert.equal(guardDrift.releaseAuthorized,false);
 }
 const unreviewed=reviewWhatsAppOutboundReadiness(()=>Buffer.from("synthetic changed source"));
 assert.equal(unreviewed.status,"SOURCE_CHANGED_REVIEW_REQUIRED");
 assert.equal(unreviewed.automaticDispatchChannels,null);
 assert.equal(unreviewed.outboundWhatsAppVerified,false);
 assert.equal(unreviewed.releaseAuthorized,false);
});

test("legacy queued WhatsApp is not outbound evidence or authorization to replay",()=>{
 const current=reviewWhatsAppOutboundReadiness();
 assert.equal(current.legacyProducerSourcesExact,true);
 assert.deepEqual(current.legacyQueueHandoff,{
  status:"LEGACY_WHATSAPP_QUEUE_REQUIRES_RECONCILIATION",
  mobileInvoiceCanFallBackToOrdinaryPhone:true,
  tariffAlertCanQueueWithoutActiveChannel:true,
  historicalQueueReplayAuthorized:false,
  hostedProducerDrainVerified:false,
 });
 for(const name of ["20260926190000","20261020123000","20261025101753"]){
  const drift=reviewWhatsAppOutboundReadiness(path=>path.includes(name)
   ? Buffer.from("changed producer") : readFileSync(new URL("../"+path,import.meta.url)));
  assert.equal(drift.reviewedSourcesExact,true);
  assert.equal(drift.legacyProducerSourcesExact,false);
  assert.equal(drift.legacyQueueHandoff.status,"LEGACY_PRODUCER_SOURCE_REVIEW_REQUIRED");
  assert.equal(drift.legacyQueueHandoff.mobileInvoiceCanFallBackToOrdinaryPhone,null);
  assert.equal(drift.legacyQueueHandoff.tariffAlertCanQueueWithoutActiveChannel,null);
  assert.equal(drift.legacyQueueHandoff.historicalQueueReplayAuthorized,false);
  assert.equal(drift.outboundWhatsAppVerified,false);
  assert.equal(drift.releaseAuthorized,false);
 }
});

test("restored onboarding and add-on evidence cannot certify a hosted launch",async()=>{
 const {verifyLocalCompanyEvidence}=await import("./pr359-cba-local-company-evidence.mjs");
 const evidence={
  format:"powerhub-cba-local-company-evidence-v2",revision,scope:"independent disposable restore only",
  onboarding:{mountedAdminRoute:true,realLocalAuth:true,packageMatches:true,exactReplay:true},
  handoff:{temporaryPasswordGate:true,oldPasswordDenied:true,ownBranchOnly:true},
  offer:{paymentDocumentation:true,subscriberPortalLogo:true,scopedAddons:true,independentEnableDisable:true,foreignLogoDenied:true,
   otherTenantDenied:true,capabilityGate:true,catalogRestored:true,smsCredits:0,providerSends:0},
  realOfferSelected:false,hostedOwnerVerified:false,hostedDeploymentVerified:false,releaseAuthorized:false,
 };
 assert.deepEqual(verifyLocalCompanyEvidence(evidence,revision),evidence);
 for(const altered of [{...evidence,revision:"b".repeat(40)},{...evidence,realOfferSelected:true},
  {...evidence,hostedOwnerVerified:true},{...evidence,releaseAuthorized:true},
  {...evidence,offer:{...evidence.offer,capabilityGate:false}},
  {...evidence,offer:{...evidence.offer,independentEnableDisable:false}},
  {...evidence,offer:{...evidence.offer,foreignLogoDenied:false}},
  {...evidence,offer:{...evidence.offer,providerSends:1}}])
  assert.throws(()=>verifyLocalCompanyEvidence(altered,revision));
});

test("binds the restored mobile race without authorizing retirement",()=>{
 const mobile={format:"powerhub-cba-local-mobile-suspension-v4",revision,scope:"independent disposable restore only",activeDeviceDenied:true,storedCursorDenied:true,newAndReplayedWritesDenied:true,validPasswordDeniedDuringSuspension:true,storedRowsBefore:1,storedRowsAfterClear:1,exactReplayRestored:true,staleCursorRejectedAfterClear:true,rebootstrapRestored:true,resumedOutboxCommits:1,resumedOutboxExactReplays:1,resumedReadingDeltaProjected:true,logoutRevokedOldCredentials:true,sessionReplacement:{concurrentHttpTouchVsRecoverySingleDevice:true,orderedTouchRefreshedActivity:true,concurrentRecoveryWinners:1,concurrentRecoveryRefusals:1,recoveryBeforeTouchDeniedOldDevice:true,revokedActivityUnchanged:true,revokedRefreshDenied:true,winningDeviceUsable:true},pinnedAndroidResponse:{head:"a54f299c55a0424a84ff7e4e852e69aad8bcc18b",blob:"8a4da94bfabe14839f1cce9aec60cf06879479d6",operations:["login","refresh","profile","reading-cycle","bootstrap","delta","reading"]},physicalDeviceTested:false};
 const summary={mobileSuspension:structuredClone(mobile),runtimeReplacementTested:true,sqlConcurrencyPassed:true,
  externalCallerClosureApproved:false,historicalRetirementAuthorized:false,fullAuthBrowserAndroidApproved:false};
 assert.deepEqual(bindLocalMobileReplacementForA5(revision,summary,mobile),{
  revision,scope:"same-revision disposable restore only",localConcurrentHttpSingleDeviceVerified:true,
  localSqlConcurrencyVerified:true,externalCallerClosureApproved:false,historicalRetirementAuthorized:false,hostedAndroidApproved:false});
 for(const changed of [undefined,{...mobile,revision:"b".repeat(40)},{
    ...mobile,sessionReplacement:{...mobile.sessionReplacement,concurrentHttpTouchVsRecoverySingleDevice:false}}])
  assert.throws(()=>bindLocalMobileReplacementForA5(revision,summary,changed));
 for(const claim of ["externalCallerClosureApproved","historicalRetirementAuthorized","fullAuthBrowserAndroidApproved"])
  assert.throws(()=>bindLocalMobileReplacementForA5(revision,{...summary,[claim]:true},mobile));
 assert.throws(()=>bindLocalMobileReplacementForA5(revision,{...summary,mobileSuspension:{}},mobile));
});

test("joins optional unparked schema proof only to exact independent bytes and retains parked gate",()=>{
 const repairedPackage={archivedImportSha256:"b".repeat(64),repairedDraftSha256:"c".repeat(64),repairCount:16,emptyTables:188};
 const applicationSha="d".repeat(64);
 const proof={format:"powerhub-cba-unparked-schema-observation-v1",revision,
  imageId:"sha256:407e2a430da86b95e9bd135dc2fab113265a6074d9c64b20e4f098829c98f626",archive_sha256:repairedPackage.archivedImportSha256,
  draft_sha256:repairedPackage.repairedDraftSha256,sourceApplicationSha256:applicationSha,expectedDefinitionDeltaCount:16,independentCatalogParityVerified:false,repairedDumpComparisonSha256:"a".repeat(64),emptyTables:188,
  observedPreloadedWorkers:2,total_top_level_statements:5923,ordered_classes_equal:true,workerVisibleQueueAndJobsAbsent:true,networkInterfacesOnlyLoopback:true,
  providerHooksUnchanged:true,disposableClientsDrained:true,localNetHookBodySha256:"6643547db9e172d225b347cc5473776165a91c2ae6d346c51bf90be143250c19",localNetHookDefinitionSha256:"159e0cf1781d6487641862d1b91ba1cf9e83fb7a3ca888c7fabf5de783c4c68e",independentArchiveJoinStillRequired:true,workerDefaults:{pg_cron:"1.6",pg_net:"0.20.4"},
  rollbackRehearsal:{scope:"disposable-only",baselineBeforeSha256:"e".repeat(64),baselineAfterSha256:"e".repeat(64),committed:false,hosted:false},
  hookDependencies:{delegateSha256:"e".repeat(64),dependencySha256:"f".repeat(64)},hosted:false,workerIsolationApproved:false,parkedGateWaived:false,
  runtimeCloneSafe:false,hostedInstallAuthorized:false,releaseAuthorized:false,hosted_import_authorized:false,release_authorized:false};
 const joined={format:"powerhub-cba-unparked-schema-joined-proof-v1",revision,archiveSha256:repairedPackage.archivedImportSha256,
  draftSha256:repairedPackage.repairedDraftSha256,parkedCatalogParityVerified:true,rollbackRehearsalVerified:true,rollbackBaselineSha256:"e".repeat(64),emptyTables:188,definitionDeltas:16,
  repairedDumpComparisonSha256:proof.repairedDumpComparisonSha256,hosted:false,workerIsolationApproved:false,parkedGateWaived:false,
  runtimeCloneSafe:false,hostedInstallAuthorized:false,releaseAuthorized:false};
 const pass=bindUnparkedSchemaProof(revision,"success",proof,repairedPackage,applicationSha,joined);
 assert.throws(()=>bindUnparkedSchemaProof(revision,"success",proof,repairedPackage,applicationSha,{...joined,parkedCatalogParityVerified:false}));
 assert.throws(()=>bindUnparkedSchemaProof(revision,"success",proof,repairedPackage,applicationSha,{...joined,rollbackRehearsalVerified:false}));
 assert.throws(()=>bindUnparkedSchemaProof(revision,"success",{...proof,rollbackRehearsal:{...proof.rollbackRehearsal,committed:true}},repairedPackage,applicationSha,joined));
 assert.throws(()=>bindUnparkedSchemaProof(revision,"success",{...proof,rollbackRehearsal:{...proof.rollbackRehearsal,baselineAfterSha256:"f".repeat(64)}},repairedPackage,applicationSha,joined));
 assert.equal(pass.byteExactSameRevision,true);assert.equal(pass.parkedGateWaived,false);assert.equal(pass.hostedInstallAuthorized,false);
 assert.equal(bindUnparkedSchemaProof(revision,"failure",null,repairedPackage,applicationSha).status,"SEPARATE_SCHEMA_ONLY_PROBE_NOT_PROVEN");
 for(const patch of [{revision:"b".repeat(40)},{archive_sha256:"c".repeat(64)},{draft_sha256:"e".repeat(64)},{sourceApplicationSha256:"f".repeat(64)},{parkedGateWaived:true},{runtimeCloneSafe:true},{networkInterfacesOnlyLoopback:false}])
  assert.throws(()=>bindUnparkedSchemaProof(revision,"success",{...proof,...patch},repairedPackage,applicationSha,joined));
});
