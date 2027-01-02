import {verifyRepairedPackageReceipt} from "./pr359-cba-verify-repaired-peer.mjs";
import {inspectHostedImport} from "./pr359-cba-audit-hosted-import.mjs";
import {verifyLocalCompanyEvidence} from "./pr359-cba-local-company-evidence.mjs";
// Finalize the *new empty candidate composition* only after independent restore.
// This is not historical replay acceptance, global caller closure, or release authorization.
import assert from "node:assert/strict";
import {readFileSync,writeFileSync} from "node:fs";
import {join} from "node:path";
import {createHash} from "node:crypto";
import {execFileSync} from "node:child_process";
import {verifyLocalBrowserEvidence,verifyLocalFinancialEvidence,verifyLocalMobileSuspensionEvidence,verifyLocalCollectorRaceEvidence} from "./pr359-cba-local-browser-evidence.mjs";
import {verifyLocalProviderRestore,compareHostedProviderObservation} from "./pr359-cba-provider-fingerprint.mjs";
import {compareProviderComponents} from "./pr359-cba-provider-components.mjs";
import {verifyReferenceSeedContract,verifyApprovedSeedContent,approvedSeedContentDigests} from "./pr359-cba-reference-seed-contract.mjs";
import {verifyRestoredLockCohort} from "./pr359-cba-compare-lock-cohort.mjs";
import {reportDisposableRuntimeBoundary} from "./pr359-cba-disposable-runtime-boundary.mjs";
import {verifyOwnershipBoundary,reconcileIncomingReview,verifyProtectedArchiveFingerprints,verifyApplicationSourceCohort,verifyApplicationOwnershipMetadata,verifyNewApplicationRisk} from "./pr359-cba-a5-ownership-boundary.mjs";
import {sequenceIdentity,verifySmsSequenceAclChange} from "./pr359-cba-a5-sequence-acl.mjs";
const [dir]=process.argv.slice(2);
assert.ok(dir&&process.argv.length===3);
const read=name=>readFileSync(join(dir,name));
const json=name=>JSON.parse(read(name));
const digest=bytes=>createHash("sha256").update(bytes).digest("hex");
const manifest=new Map();
for(const line of read("verified-candidate-manifest.txt").toString("utf8").trimEnd().split("\n")){
 const i=line.indexOf("=");assert.ok(i>0);
 const key=line.slice(0,i);assert.ok(!manifest.has(key));manifest.set(key,line.slice(i+1));
}
const revision=execFileSync("git",["rev-parse","HEAD"],{encoding:"utf8"}).trim();
assert.equal(manifest.get("commit"),revision);
const provisioningFile="disposable-provisioning-overlay.sql", provisioningEvidence="local-provisioning-overlay-evidence.json";
const provisioning=json(provisioningEvidence);
assert.deepEqual(read(provisioningFile),readFileSync("scripts/pr359-cba-provisioning-package-repair-rehearsal.sql"));
assert.deepEqual(provisioning,{
 format:"powerhub-cba-local-provisioning-overlay-v1",revision,
 originalImportSha256:digest(read("verified-import.sql")),overlaySha256:digest(read(provisioningFile)),
 changes:provisioning.changes,committedDisposablePeer:true,metadataUnchanged:true,otherCatalogUnchanged:true,
 overlayIncludedInOriginalImport:false,hostedInstallAuthorized:false,releaseAuthorized:false,
});
assert.equal(provisioning.changes.length,2);
assert.equal(new Set(provisioning.changes.map(x=>x.id)).size,2);
assert.deepEqual(provisioning.changes.map(x=>x.id.split(",").length).sort((a,b)=>a-b),[20,21]);
for(const {id,before,after,...rest} of provisioning.changes){
 assert.deepEqual(rest,{});
 assert.match(id,/^(?:public[.])?powerhub_admin_complete_generator_owner_provisioning[(].+[)]$/);
 assert.match(before,/^[a-f0-9]{64}$/);assert.match(after,/^[a-f0-9]{64}$/);
 assert.notEqual(before,after);
}
const supportRepairFile="support-inbox-repair-candidate.sql";
 const originalImportState=inspectHostedImport(read("verified-import.sql").toString("utf8")).supportInbox;
 assert.equal(originalImportState.result,"SUPPORT_INBOX_REPAIR_REQUIRED");
assert.deepEqual(read(supportRepairFile),readFileSync("scripts/pr359-cba-support-inbox-repair.sql"));
assert.equal(manifest.get("support_inbox_repair_evidence"),"rollback_only; original_import_does_not_include_overlay");
assert.ok(!read("verified-import.sql").includes(Buffer.from("FROM private.chat_support_user_ids() AS support_user(id)")),
 "support inbox overlay must not be included in the independently restored original import");
const supportInboxRepair={rollbackRehearsalPassed:true,overlayIncludedInOriginalImport:false,originalImportState,
 hostedInstallAuthorized:false,operatorCoverageVerified:false};
const browser=verifyLocalBrowserEvidence(json("local-browser-evidence.json"),revision);
const localCompany=verifyLocalCompanyEvidence(json("local-company-evidence.json"),revision);
const provider=verifyLocalProviderRestore(json("provider-restore-evidence.json"),revision);
assert.deepEqual(read("provider-fingerprint.sql"),readFileSync("scripts/pr359-cba-provider-fingerprint.sql"));
assert.deepEqual(read("target-readiness-probe.sql"),readFileSync("scripts/pr359-cba-target-catalog-readiness.sql"));
assert.deepEqual(read("lock-cohort-probe.sql"),readFileSync("scripts/pr359-cba-target-lock-cohort.sql"));
const restoredLockCohort=verifyRestoredLockCohort(read("restored-lock-cohort.txt").toString("utf8"));
const finance=verifyLocalFinancialEvidence(json("local-financial-evidence.json"),revision);
const accountingDocumentClosure=json("local-accounting-document-closure.json");
assert.deepEqual(accountingDocumentClosure,{format:"powerhub-cba-accounting-document-closure-v1",scope:"independent disposable restore only",receiptCorrections:3,refundRecoveries:3,applicationReversals:3,distinctOriginalJournals:9,distinctOutcomeJournals:9,makerCheckerAuditMatches:9,matchedDocuments:27,documentMismatches:0,orphanJournalEntries:0,liabilityDifference:0,chartClassAndNormalSideVerified:true,subscriberPeriodCutoffsVerified:2,subscriberLiabilityMismatches:0,unboundLiabilityLines:0,receiptLotsMatchLedgerAndGL:true,allPostedSourceFingerprintsVerified:true,currentLiability:223,applicationTableWrites:0,sourceLockTransactionRolledBack:true,accountingCertification:"NOT_CERTIFIED",accountingMappingApproved:false,releaseAuthorized:false});
const mobileSuspension=verifyLocalMobileSuspensionEvidence(json("local-mobile-suspension-evidence.json"),revision);
const ownerPolicyDecisionPath="docs/security/pr359-cba-owner-deposit-policy-decision-20261218.json";
const ownerPolicyDecision=JSON.parse(readFileSync(ownerPolicyDecisionPath,"utf8"));
assert.equal(ownerPolicyDecision.decision,"APPROVED");
assert.equal(ownerPolicyDecision.policyPath,"docs/security/pr359-cba-refundable-deposit-accounting-mapping-20261218.md");
assert.equal(ownerPolicyDecision.policySha256,digest(readFileSync(ownerPolicyDecision.policyPath)));
assert.equal(ownerPolicyDecision.bulkImportedDepositAmounts,"STATISTICS_ONLY_NO_FINANCIAL_POSTING");
for(const guard of ["realOpeningBalancesApproved","professionalCertification","hostedCutoverAuthorized","releaseAuthorized"])
 assert.equal(ownerPolicyDecision[guard],false);
const legacyRefundProof="local-a2-legacy-refund-proof.txt";
assert.equal(read(legacyRefundProof).toString("utf8"),
 "PR359_CBA_LEGACY_REFUND_RECEIPT_ANOMALY_PASS refund_not_missing_event=true pending_legacy_row_detected=true json_only_claim_detected=true unrelated_key_ignored=true isolated_rollback=true no_provider_call=true cutover_authorized=false\n");
const localV2Preflight=json("local-v2-preflight.json");
assert.ok(Number.isSafeInteger(localV2Preflight.observedAutomationRows)&&localV2Preflight.observedAutomationRows>0);
assert.deepEqual(localV2Preflight,{format:"powerhub-cba-local-v2-preflight-v1",observedAutomationRows:localV2Preflight.observedAutomationRows,fencedMessages:3,legacyOrActiveRunBlockers:0,unfencedMessages:0,cutoverAuthorized:false});
const localCollectorRace=verifyLocalCollectorRaceEvidence(json("local-collector-race.json"),revision);
const localStaffCapacityRace=json("local-staff-capacity-race.json");
assert.deepEqual(localStaffCapacityRace,{format:"powerhub-cba-local-staff-capacity-race-v3",distinctSites:true,assignmentProbeRolledBack:true,competingAssignmentDenied:true,sharedAssignmentLockObserved:true,successfulRestorations:1,capacityDenied:1,exactReplay:true,activeSubaccounts:1,restoreAudits:1,globalLockOrderApproved:false});
const localOfflineIssuerRace=json("local-offline-issuer-race.json");
assert.deepEqual(localOfflineIssuerRace,{format:"powerhub-cba-local-offline-issuer-race-v4",persistentCandidateStorage:true,persistentSameDeviceNonShortening:true,persistentHandoverDenied:true,expiredPersistentHolderTakeoverPassed:true,formerDeviceDenied:true,liveDeviceLockObserved:true,committedDeviceChangeDeniedPriorDevice:true,rolledBackDeviceChangeAllowedPriorDevice:true,liveRaceUserRemoved:true,matchedFreshDevice:true,rejectedAbsentStaleExpiredAndWrongDevice:true,onlineHandoverPreservedOfflineHold:true,liveDeviceFixtureRolledBack:true,blockedOnFirstHolder:true,commitDeniedSecond:true,rollbackAllowedSecond:true,fixtureRemoved:true,runtimeIssuanceEnabled:false});
const localOfflineIssuerFence=json("local-offline-issuer-fence.json");
assert.deepEqual(localOfflineIssuerFence,{format:"powerhub-cba-local-offline-issuer-fence-v1",sameDeviceNonShortening:true,secondDeviceDeniedBeforeExpiry:true,takeoverAtExactExpiry:true,independentUsers:true,invalidWindowsDenied:true,rolledBack:true,concurrentSessionsTested:false,runtimeIssuanceEnabled:false});
const localRealtimeRollback=json("local-realtime-rollback.json");
assert.deepEqual(localRealtimeRollback,{format:"powerhub-cba-local-realtime-rollback-v2",generatedPayloadIdMatched:true,suppliedPayloadIdPreserved:true,privateBroadcastRowsObserved:2,nestedChatBroadcastRowsObserved:4,committedProbeRows:0,committedChatFixtureExists:false,hostedInvoked:false});
for(const key of ["independent_restore_passed","independent_initialized_runtime_passed","independent_payment_visibility_passed","independent_committed_payment_queue_passed","independent_a2_committed_source_crosswalk_passed","independent_a2_late_and_backlog_passed","independent_correction_race_passed","independent_correction_trpc_fresh_lifecycle_passed","local_mixed_correction_concurrency_passed","local_invoice_share_8arg_trial_passed","local_mobile_session_sql_concurrency_passed","local_mobile_http_refresh_reading_delta_passed","local_mobile_password_login_single_device_passed","local_cash_wallet_report_passed","local_sms_receipt_claim_boundary_passed","independent_committed_queue_dispatch_boundary_passed","independent_settlement_source_race_passed","local_identity_knowledge_bootstrap_passed","candidate_only"])
 assert.equal(manifest.get(key),"true",key);
for(const key of ["release_authorized","ownership_approved","historical_replay_accepted","seed_data_accepted","identity_transfer_accepted"])
 assert.equal(manifest.get(key),"false",key);
const disposition=json("a5-disposition.json"),inventory=json("source-inventory.json"),parity=json("independent-parity-report.json");
assert.equal(disposition.revision,revision);
assert.equal(inventory.revision,revision);
assert.equal(disposition.releaseAuthorized,false);
assert.equal(disposition.ownershipApproved,false);
assert.deepEqual(disposition.destructiveAllowlist,[]);
assert.equal(parity.metadataEqual,true);
assert.equal(parity.dumpEqual,true);
assert.equal(parity.managedRootDependencyParity.equal,true);
assert.equal(parity.managedChildDependencyParity.equal,true);
assert.equal(parity.releaseAuthorized,false);
const build=disposition.cleanCandidateBuildDecision;
assert.equal(build.scope,"new empty candidate composition only");
assert.equal(build.hostedDeletionAuthorized,false);
assert.equal(build.invoiceShare.compatibilityTrialInstalled,false);
assert.equal(build.invoiceShare.externalCallerClosureApproved,false);
const normalize=id=>id.replace(/,\s+/g,",").replace(/\btimestamptz\b/g,"timestamp with time zone");
const archived=[...build.excludedIdentities,build.invoiceShare.archivedCompatibilityContract,build.mobileSession.historicalContract].map(normalize).sort();
assert.equal(archived.length,10);
assert.equal(new Set(archived).size,10);
const rows=disposition.rows.filter(r=>r.classification==="HISTORICAL_PROTECTED");
assert.deepEqual(rows.map(r=>normalize(r.id)).sort(),archived);
assert.ok(rows.every(r=>r.stagingSourceArchived===true&&r.retirementApproved===false));
const catalog=json("candidate-catalog.json");
const ownershipBoundary=verifyOwnershipBoundary(catalog,json("candidate-identity-comparison.json"),disposition,revision);
const incomingCatalogReview=reconcileIncomingReview(catalog,disposition,
 JSON.parse(readFileSync("docs/security/pr359-r4-staging-root-dependency-digests-20261123.json","utf8")));
assert.equal(incomingCatalogReview.ownershipFrontierUnchanged,ownershipBoundary.unresolvedFrontierCount);
const historicalFingerprintsPath="docs/security/pr359-r4-staging-live-ownership-fingerprints-20261123.json";
const historicalAdjacencyPath="docs/security/pr359-r4-staging-root-dependency-digests-20261123.json";
const historicalFingerprints=JSON.parse(readFileSync(historicalFingerprintsPath,"utf8"));
const applicationSourceCohort=verifyApplicationSourceCohort(catalog,disposition,historicalFingerprints,json("source-inventory.json"),read("application-schema.sql").toString("utf8"),readFileSync);
const applicationOwnershipMetadata=verifyApplicationOwnershipMetadata(catalog,disposition,historicalFingerprints);
const newApplicationRisk=verifyNewApplicationRisk(catalog,disposition,historicalFingerprints);
const disposableRuntimeBoundary=reportDisposableRuntimeBoundary(read("application-schema.sql").toString("utf8"),readFileSync("server/financial-deposit-correction-candidate-router.ts","utf8"),readFileSync("server/offline-reading-runtime-router.ts","utf8"));
const historicalArchivePath="docs/security/pr359-cba-historical-live-source-archive-20261216.json";
const historicalArchiveBytes=read("historical-live-source-archive.json");
assert.deepEqual(historicalArchiveBytes,readFileSync(historicalArchivePath),"candidate archive must preserve reviewed repository bytes");
const protectedArchiveFingerprintReview=verifyProtectedArchiveFingerprints(
 JSON.parse(historicalArchiveBytes),historicalFingerprints,archived);

const historicalAdjacency=JSON.parse(readFileSync(historicalAdjacencyPath,"utf8"));
const exactSequence=(rows,field)=>{
 const matches=rows.filter(row=>row[field]===sequenceIdentity);
 assert.equal(matches.length,1,"missing or ambiguous SMS sequence evidence: "+field);
 return matches[0];
};
const sequenceAclReview=verifySmsSequenceAclChange(
 exactSequence(historicalFingerprints.objects,"id"),exactSequence(catalog.objects,"id"),
 exactSequence(historicalAdjacency.entries,"identity"),exactSequence(catalog.archivedAlgorithmRootDependencies,"identity"));
assert.deepEqual(sequenceAclReview,disposition.counts.sequenceAclReview,"sequence ACL review drift");
const sequenceDisposition=exactSequence(disposition.rows,"id");
assert.equal(sequenceDisposition.reviewerLane,"privilege_or_owner_change");
assert.equal(sequenceDisposition.ownershipApproved,false);
assert.equal(sequenceDisposition.retirementApproved,false);
const exposedRelations=catalog.objects.filter(r=>r.schema==="public"&&r.kind==="relation"&&["r","p"].includes(r.relkind));
assert.ok(exposedRelations.length>0);
for(const root of exposedRelations){
 assert.equal(root.rls,true,"public table lacks RLS: "+root.id);
 assert.ok(!root.acl_grants.some(g=>["PUBLIC","anon","authenticated"].includes(g[1])&&["TRUNCATE","TRIGGER","REFERENCES","MAINTAIN"].includes(g[2])),"dangerous public table ACL: "+root.id);
}
const exposedRelationBoundary={tables:exposedRelations.length,rlsEnabled:exposedRelations.length,dangerousBrowserGrants:0,releaseAuthorized:false};
const currentIds=new Set(catalog.objects.map(r=>normalize(r.id)));
const persistentFence=catalog.objects.find(r=>r.id==="powerhub_private.cba_offline_reading_device_fences#r");
assert.ok(persistentFence&&persistentFence.rls===true&&persistentFence.acl_is_null===true,
 "private fence must retain the canonical owner-only table ACL across restore");
assert.ok(persistentFence.acl_grants.every(g=>g[1]==="postgres"),"offline fence must be inaccessible to application roles");
const persistentFenceRpc=catalog.objects.find(r=>normalize(r.id)===normalize("powerhub_cba_reserve_offline_reading_device(uuid,uuid,timestamp with time zone,timestamp with time zone)"));
assert.ok(persistentFenceRpc&&!persistentFenceRpc.anon_execute&&!persistentFenceRpc.authenticated_execute&&persistentFenceRpc.security_definer);
assert.ok(persistentFenceRpc.acl_grants.some(g=>g[1]==="service_role"&&g[2]==="EXECUTE"&&g[3]===false));
assert.ok(persistentFenceRpc.acl_grants.every(g=>["postgres","service_role"].includes(g[1])));
const fenceProviderBoundary=disposition.rows.find(row=>row.schema==="public"&&row.kind==="function"&&row.id===persistentFenceRpc.id);
assert.ok(fenceProviderBoundary,"offline reservation RPC missing from the A5 disposition");
assert.equal(fenceProviderBoundary.classification,"SHARED_DEPENDENCY_CANDIDATE");
assert.equal(fenceProviderBoundary.frontier,"candidate_only");
assert.equal(fenceProviderBoundary.reviewerLane,"managed_dependencies");
assert.deepEqual(fenceProviderBoundary.managedSourceSections.flatMap(section=>section.managedSchemas),["cron"]);
assert.equal(fenceProviderBoundary.dependencyClosureApproved,false);
for(const id of archived)assert.ok(!currentIds.has(id),"archived identity present: "+id);
assert.ok(currentIds.has(normalize(build.invoiceShare.selectedContract)));
for(const id of [
 "powerhub_mobile_create_single_device_session(bigint,bigint,text,text,timestamp with time zone,timestamp with time zone)",
 "powerhub_mobile_rotate_refresh_session(text,text,timestamp with time zone)"
])assert.ok(currentIds.has(id),"mobile replacement missing: "+id);
const required=[
 "server/supabase-project-config.ts", "server/supabase-admin.ts","server/_core/supabase-auth.ts",
 "server/mobile-api.ts","server/mobile-delta-service.ts","server/mobile-delta-protocol.ts",
 "scripts/pr359-cba-mobile-session-race.sh","scripts/pr359-cba-mobile-http.ts",
 ownerPolicyDecisionPath,"supabase/tests/pr359_cba_a2_committed_source_crosswalk.sql","supabase/tests/pr359_cba_composed_late_payment.sql",
 "supabase/tests/pr359_cba_mobile_http_fixture.sql","scripts/pr359-cba-correction-trpc-http.ts","scripts/pr359-cba-first-company-inventory-flow.ts","scripts/pr359-cba-first-company-billing-flow.ts","scripts/pr359-cba-first-company-expenses-flow.ts","scripts/pr359-cba-first-company-hr-flow.ts","scripts/pr359-cba-payment-documentation-http.mjs","scripts/pr359-cba-first-company-payment-documentation-flow.mjs","scripts/pr359-cba-whatsapp-template-preview.mjs","scripts/pr359-cba-quick-deposit-status-local.sql","server/quick-security-deposit-status-service.ts","server/quick-security-deposit-status-bound-candidate.ts","server/quick-security-deposit-status-bound-candidate.test.ts",
 "server/quick-security-deposit-status-pinned-candidate.ts","server/quick-security-deposit-status-pinned-candidate.test.ts","server/_core/candidate-auth-project-binding.ts","server/_core/candidate-auth-project-binding.test.ts","server/supabase-profile.ts","server/powerhub-supabase.ts","supabase/tests/pr359_cba_accounting_document_closure.sql","docs/security/pr359-cba-refundable-deposit-accounting-mapping-20261218.md",
 "supabase/tests/fixtures/pr359_cba_mobile_reading_intent_candidate_20261216.sql",
 "supabase/tests/fixtures/pr359_cba_sms_receipt_claim_candidate_20261216.sql","supabase/tests/pr359_cba_sms_receipt_claim_boundary.sql",
 "client/src/pages/SupportCenterPage.tsx",
 "client/src/pages/SupportChatPage.tsx",
 "scripts/pr359-cba-verify-repaired-peer.test.mjs",
 "scripts/pr359-cba-verify-repaired-peer.mjs",
 "scripts/pr359-cba-restore-repaired-peer.sh",
  "scripts/pr359-cba-combined-lane-real-race.sh","scripts/pr359-cba-prepared-lane-inventory.sql","supabase/tests/pr359_cba_repaired_peer_prepare_kernel.sql","supabase/tests/pr359_cba_repaired_peer_combined_admission.sql","supabase/tests/pr359_cba_repaired_peer_finance_approval_sample.sql","scripts/pr359-cba-unparked-schema-proof.sh","scripts/pr359-cba-join-unparked-schema.mjs","docs/security/pr359-cba-unparked-local-net-hook-review-20261231.json",
  "scripts/pr359-cba-audit-inert-import.py","scripts/pr359-cba-audit-inert-import.test.py","scripts/pr359-cba-launch-candidate-manifest.mjs","scripts/pr359-cba-launch-candidate-manifest.test.mjs","scripts/pr359-cba-clean-launch-origin-check.mjs","scripts/pr359-cba-supabase-origins.mjs",
  "supabase/tests/pr359_cba_launch_registry_closed.sql","server/cba-launch-runtime-observer-candidate.ts","server/cba-launch-runtime-observer-candidate.test.ts",
  "server/financial-deposit-correction-pinned-candidate.ts","server/financial-deposit-correction-pinned-candidate.test.ts","server/offline-reading-pinned-transport-candidate.test.ts",
  "docs/security/pr359-cba-managed-storage-rls-owner-design-20261231.json","scripts/pr359-cba-managed-feature-source.mjs","scripts/pr359-cba-managed-feature-source.test.mjs","supabase/tests/pr359_cba_managed_feature_rollback_before.sql","supabase/tests/pr359_cba_managed_feature_rollback_after.sql",
  "scripts/pr359-cba-app-worker-footprint.mjs","scripts/pr359-cba-app-worker-footprint.test.mjs","scripts/pr359-cba-managed-feature-access-compose.mjs","scripts/pr359-cba-managed-feature-access-compose.test.mjs","supabase/tests/pr359_cba_managed_feature_access_local.sql","supabase/tests/pr359_cba_managed_feature_rls_alternative_after.sql","supabase/tests/pr359_cba_managed_feature_rls_alternative_access_local.sql",
  "server/subscriber-retention.ts","server/subscriber-retention-candidate.ts","server/subscriber-retention-candidate.test.ts","server/storage-image-retention.ts","server/launch-retention-admission.test.ts",
  "server/_core/index.ts","server/scheduled-routes.test.ts","server/auth-device-claim.ts","server/auth-device-claim.test.ts",
  "server/_core/supabase-auth-project-cache.test.ts","server/invoice-scheduler-budget-candidate.ts","server/invoice-scheduler-budget-candidate.test.ts",
  "docs/security/pr359-cba-external-scheduler-owner-design-20261231.json","server/invoice-due-query.ts","server/invoice-schedule-inspector-candidate.ts","server/invoice-due-query.test.ts","server/unified-messaging-runtime.test.ts","server/external-schedule-custody-candidate.ts","server/external-schedule-custody-candidate.test.ts","scripts/pr359-cba-external-checkpoint-fixture.sh","scripts/pr359-canonical/cb-a-runtime-caller-inventory.mjs",
  "server/_core/trpc.ts","server/_core/request-security-transport.ts","server/_core/request-security-transport.test.ts","server/subscription-gate.integration.test.ts","scripts/pr359-cba-storage-api-local.mjs","server/storage.ts","scripts/pr359-cba-prepare-repaired-storage-local.sh","scripts/pr359-cba-local-storage-binding.mjs","scripts/pr359-cba-repaired-storage-api-local.mjs","scripts/pr359-cba-native-rest-local.mjs","supabase/tests/pr359_cba_repaired_storage_api_fixture.sql","supabase/tests/pr359_cba_repaired_storage_api_attachment.sql",
 "scripts/pr359-cba-compose-package-repairs.test.mjs",
 "scripts/pr359-cba-compose-package-repairs.mjs",
 "supabase/tests/pr359_cba_repaired_peer_chat_privacy.sql",
 "supabase/tests/fixtures/pr359_cba_sms_provider_config_lease_candidate.sql",
 "supabase/tests/pr359_cba_sms_provider_config_lease_boundary.sql",
 "supabase/tests/pr359_cba_sms_started_config_custody_boundary.sql",
 "supabase/tests/fixtures/pr359_cba_sms_started_config_custody_candidate.sql",
 "scripts/pr359-cba-sms-custody-race.sh",
 "scripts/pr359-cba-payment-number-race.sh","supabase/tests/fixtures/pr359_cba_payment_number_rank_candidate.sql","supabase/tests/pr359_cba_retention_cross_entity_journal.sql",
 "supabase/tests/pr359_cba_mobile_chronology_boundary.sql",
 "supabase/tests/fixtures/pr359_cba_mobile_chronology_candidate.sql",
 "supabase/tests/pr359_cba_mobile_approval_chronology_boundary.sql",
 "supabase/tests/fixtures/pr359_cba_mobile_approval_chronology_candidate.sql",
 "server/powerhub-mobile-approval-supabase.ts","server/powerhub-mobile-approval-supabase.test.ts","server/powerhub.core-lists-supabase.test.ts",
 "supabase/tests/pr359_cba_sms_unresolved_claim_boundary.sql",
 "supabase/tests/fixtures/pr359_cba_sms_unresolved_claim_candidate.sql",
 "supabase/tests/pr359_cba_sms_automation_provenance_boundary.sql",
 "supabase/tests/fixtures/pr359_cba_sms_automation_provenance_candidate.sql",
 "server/notification-worker.ts",
 "server/notification-worker.supabase.test.ts","server/invoice-issued-message-workflow.test.ts","server/unified-messaging-manual-campaign.test.ts",
 "server/powerhub-unified-messaging.ts","server/unified-messaging-producer-outcomes.test.ts",
 "scripts/pr359-cba-independent-restore.sh","scripts/pr359-cba-finalize-clean-build.mjs","scripts/pr359-cba-reference-seed-contract.mjs","scripts/pr359-cba-reference-seed-contract.test.mjs",
 "docs/security/pr359-cba-owner-baseline-direction-20261219.md","docs/security/pr359-cb-a-knowledge-seed-candidate-20261209.sql","scripts/pr359-cba-reference-seed-payload.sql",
 "supabase/tests/fixtures/pr359_cba_knowledge_author_gate_local.sql",
 "scripts/pr359-cba-observed-transaction.sh",
 "scripts/pr359-cba-composed-correction-race.sh","supabase/tests/pr359_cba_composed_correction_race_fixture.sql",
 "supabase/tests/fixtures/pr359_cba_settlement_guard_lock_candidate_20261218.sql",
 "supabase/tests/fixtures/pr359_cba_reading_cycle_lock_candidate_20261220.sql",
 "supabase/tests/fixtures/pr359_cba_exceptional_payment_candidate_20261220.sql",
 "supabase/tests/fixtures/pr359_cba_inventory_rank_candidate_20261220.sql",
 "supabase/tests/fixtures/pr359_cba_collector_lock_candidate_20261218.sql",
 "supabase/tests/pr359_cba_collector_lock_boundary.sql",
 "scripts/pr359-cba-collector-lock-race.sh",
 "scripts/pr359-cba-settlement-source-race.sh","scripts/pr359-cba-staff-capacity-race.sh","supabase/tests/pr359_cba_committed_queue_dispatch_boundary.sql",
 "supabase/tests/fixtures/pr359_cba_historical_acl_hardening_candidate_20261217.sql","supabase/tests/pr359_cba_historical_acl_boundary.sql",
 "supabase/tests/fixtures/pr359_cba_field_reader_order_candidate_20261210.sql","supabase/tests/field_reading_distribution.sql",
 "scripts/pr359-cba-a2-handoff-snapshot.sh","scripts/pr359-cba-a2-handoff-catalog-gate.sql",
 "scripts/pr359-cba-a2-cutover-preflight.sql","scripts/pr359-cba-a2-hosted-legacy-preflight.sql",
 "scripts/pr359-cba-a2-legacy-payment-window.sql","supabase/tests/pr359_cba_a2_legacy_payment_window.sql",
 "docs/security/pr359-cba-staging-legacy-preflight-20261217.json","docs/security/pr359-cba-staging-provider-fingerprint-20261217.json",
 "scripts/pr359-cba-a5-disposition.mjs","scripts/pr359-cba-a5-ownership-boundary.mjs","scripts/pr359-cba-disposable-runtime-boundary.mjs","scripts/pr359-cba-compare-lock-cohort.mjs","scripts/pr359-cba-target-lock-cohort.sql","server/financial-deposit-correction-candidate-router.ts","scripts/pr359-canonical/run-built-browser-gate.mjs",
 "scripts/pr359-cba-compare-catalog-fingerprints.mjs","scripts/pr359-cba-a5-ownership-boundary.test.mjs",
 "scripts/pr359-cba-a5-sequence-acl.mjs",historicalFingerprintsPath,historicalAdjacencyPath,historicalArchivePath,
 "scripts/pr359-cba-local-browser-evidence.mjs","scripts/pr359-cba-provider-fingerprint.sql",
 "client/src/lib/quick-receipt-journal.ts","client/src/lib/quick-receipt-recovery-candidate.ts","client/src/lib/quick-receipt-recovery-candidate.test.ts",
 "client/src/lib/offline-field-review-store-candidate.ts",
 "client/src/lib/offline-reading-grant-candidate.ts",
 "client/src/lib/offline-reading-runtime-store.ts",
 "client/src/lib/offline-reading-runtime-store.test.ts",
 "client/src/pages/OfflineFieldReadingsPage.tsx",
 "client/src/pages/OfflineFieldReadingsPage.ui.test.tsx",
 "server/offline-reading-runtime-router.ts",
 "server/offline-reading-runtime-router.test.ts",
 "scripts/pr359-canonical/offline-reading-browser-proof.ts",
 "scripts/pr359-cba-provider-fingerprint.mjs","scripts/pr359-cba-provider-components.sql","scripts/pr359-cba-provider-components.mjs","docs/security/pr359-cba-staging-provider-components-20261217.json","supabase/tests/pr359_cba_provider_realtime_rollback.sql",
 "client/src/lib/chatReceipts.ts","client/src/lib/chat-realtime-event.ts","client/src/lib/chat-realtime-event.test.ts","supabase/tests/pr359_cba_offline_issuer_fence.sql","scripts/pr359-cba-offline-issuer-race.sh","supabase/tests/pr359_cba_offline_issuer_live_device.sql"
];
const bindings=required.map(path=>{
 const row=inventory.candidateInputs.find(r=>r.path===path);
 assert.ok(row,"missing source binding: "+path);
 const bytes=readFileSync(path);
 assert.equal(row.bytes,bytes.length,path);
 assert.equal(row.sha256,digest(bytes),path);
 return {path,sha256:row.sha256};
});
const hostedProviderComparison=compareHostedProviderObservation(provider,revision,JSON.parse(readFileSync("docs/security/pr359-cba-staging-provider-fingerprint-20261217.json","utf8")));
const providerComponentComparison=compareProviderComponents(json("provider-components.json"),JSON.parse(readFileSync("docs/security/pr359-cba-staging-provider-components-20261217.json","utf8")));
assert.equal(disposition.counts.incomingFkCounts.exactHistoricalDigestReconstructed,3);
// The offline reservation RPC reads cron.launch_active_jobs; it is checked above, not counted as app-only.
assert.deepEqual(disposition.counts.newCandidateSecurity,{functions:76,relations:8,unprivilegedFunctionExecute:0,unprivilegedRelationGrants:0,relationsWithoutRls:0});
const legacyObservation=JSON.parse(readFileSync("docs/security/pr359-cba-staging-legacy-preflight-20261217.json","utf8"));
assert.equal(legacyObservation.environment,"powerhub-staging-dr");
assert.match(legacyObservation.observedDate,/^\d{4}-\d{2}-\d{2}$/);
assert.equal(legacyObservation.scope,"read-only point-in-time staging inventory; not a post-install V2 check");
assert.equal(legacyObservation.snapshot.format,"powerhub-cba-hosted-legacy-preflight-v1");
assert.equal(legacyObservation.snapshot.cutoverAuthorized,false);
for(const key of ["fencingColumnsPresent","automationRuns","processingRuns","expiredProcessingRuns","processingRunsMissingLease","notificationMessages","automationMessages","providerStartedMessages","legacySmsRows","scheduleRunRows","automations","enabledAutomations"]){
 assert.ok(Number.isSafeInteger(legacyObservation.snapshot[key])&&legacyObservation.snapshot[key]>=0,"invalid legacy observation: "+key);
}
const repairedPackage=verifyRepairedPackageReceipt(revision,read("verified-import.sql"),catalog,json("repaired-package-disposable-receipt.json"));
const referenceSeedContract=verifyReferenceSeedContract(json("reference-seed-candidate.json"));
const approvedSeedContent=verifyApprovedSeedContent(read);
const seeds=json("reference-seed-committed-counts.json");
assert.equal(Object.keys(seeds).length,11);
assert.equal(Object.values(seeds).reduce((a,b)=>a+b,0),150);
const result={
 format:"powerhub-cba-clean-build-acceptance-v1",revision,
 scope:"independently restored new empty candidate only",
 cleanCandidateCompositionAccepted:true,
 repairedPackage,
 localProvisioningOverlay:provisioning,
 archivedIdentities:archived,archivedIdentitiesCount:10,
 invoiceShare:{selected:build.invoiceShare.selectedContract,legacy:"ARCHIVE_ONLY_NEW_CANDIDATE",externalClosureApproved:false},
 mobileSession:{legacy:"ARCHIVE_ONLY_NEW_CANDIDATE",archivedContract:build.mobileSession.historicalContract,
  runtimeReplacementTested:mobileSuspension.sessionReplacement.winningDeviceUsable,
  externalCallerClosureApproved:false,historicalRetirementAuthorized:false,sqlConcurrencyPassed:true,refreshReadingDeltaLogoutPassed:true,realLocalPasswordLoginSingleDevicePassed:true,authProviderDatabaseSeparateFromRuntimeClone:true,fullAuthBrowserAndroidApproved:false,mobileSuspension},
 browser:{...browser,offlineBusinessWorkflowApproved:false,hostedBrowserApproved:false},
 collectorLockBoundary:localCollectorRace,
 restoredLockCohort,
 incomingCatalogReview,
 sequenceAclReview,
 financialCorrections:{...finance,accountingDocumentClosure,ownerPolicyDecision,technicalMappingAcceptance:{scope:"refundable subscriber deposits and source-backed corrections on independent disposable restore",chartVerified:true,documentCoverageVerified:true,subscriberPeriodReconciliationVerified:true,sourceFingerprintsVerified:true,zeroApplicationDmlVerified:true,sourceLockTransactionRolledBack:true,technicalTestsPassed:true,policySource:"docs/security/pr359-cba-refundable-deposit-accounting-mapping-20261218.md",policySourceSha256:bindings.find(b=>b.path==="docs/security/pr359-cba-refundable-deposit-accounting-mapping-20261218.md").sha256,professionalCertification:false,operationalCutoverApproved:false},mixedFamilyHttpConcurrencyPassed:true,crossPeriodCashCorrectionRacePassed:true,settlementSourceRacePassed:true,globalLockOrderApproved:false,operationalCutoverApproved:false},
 messaging:{committedPaymentQueuePassed:true,committedSourceCrosswalkPassed:true,independentLateDiscoveryAndBacklogPassed:true,validAndInvalidReceiptBoundaryPassed:true,legacyProducerCleanStartBoundaryPassed:true,localLegacyRefundReceiptClaimTestPassed:true,providerDeliveryTested:false,hostedCutoverApproved:false,legacyObservation,localV2Preflight,postInstallV2PreflightRequired:true},
 managedDependencies:{localRootParityPassed:true,localChildParityPassed:true,providerOwnershipApproved:false,providerSymbolsUnchanged:Object.keys(provider.before.symbols).length,
  postgresMajor:provider.before.postgresMajor,hostedCompatibilityApproved:false,offlineFence:{identity:fenceProviderBoundary.id,lexicalManagedSchemas:["cron"],dependencyClosureApproved:false},hostedProviderComparison,providerComponentComparison,localRealtimeRollback,newCandidateSecurity:disposition.counts.newCandidateSecurity,reviewedIncomingForeignKeys:disposition.counts.incomingFkCounts},
 approvedSeedContent,
 referenceSeed:{localRestorePassed:true,rows:150,relations:11,contract:referenceSeedContract,releaseSeedAccepted:false},
 knowledgeSeed:{localBootstrapPassed:true,articles:27,realAuthorApproved:false,identityTransferApproved:false},
 ownershipBoundary,
 applicationSourceCohort,
 applicationOwnershipMetadata,
 newApplicationRisk,
 disposableRuntimeBoundary,
 protectedArchiveFingerprintReview,
 exposedRelationBoundary,
 localStaffCapacityRace,
 sourceBindings:bindings,
 localCompany,
 supportInboxRepair,
 evidenceHashes:Object.fromEntries([...Object.keys(approvedSeedContentDigests),legacyRefundProof,provisioningFile,provisioningEvidence,supportRepairFile,"verified-import.sql","repaired-package-disposable-receipt.json","a5-disposition.json","candidate-catalog.json","candidate-identity-comparison.json","independent-parity-report.json","historical-live-source-archive.json","verified-candidate-manifest.txt","reference-seed-committed-counts.json","reference-seed-candidate.json","local-browser-evidence.json","local-company-evidence.json","local-financial-evidence.json","local-accounting-document-closure.json","provider-restore-evidence.json","provider-fingerprint.sql","provider-components.json","local-mobile-suspension-evidence.json","local-v2-preflight.json","local-realtime-rollback.json","local-staff-capacity-race.json","local-offline-issuer-fence.json","local-offline-issuer-race.json","local-collector-race.json","target-readiness-probe.sql","restored-target-catalog-readiness.json","lock-cohort-probe.sql","restored-lock-cohort.txt","application-schema.sql","source-inventory.json"].map(name=>[name,digest(read(name))])),
 historicalReplayAccepted:false,ownershipApproved:false,globalCallerClosureApproved:false,globalLockOrderApproved:false,
 hostedDeletionAuthorized:false,destructiveAllowlist:[],releaseAuthorized:false,cbAFinalAccepted:false
};
writeFileSync(join(dir,"clean-build-acceptance.json"),JSON.stringify(result,null,2)+"\n",{flag:"wx"});
console.log("PR359_CBA_CLEAN_BUILD_COMPOSITION_ACCEPTED identities=10; independent SQL and mobile HTTP proofs; no hosted retirement or release");
