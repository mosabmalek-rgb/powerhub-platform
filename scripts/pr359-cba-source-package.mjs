// Immutable source inventory for CB-A candidate construction, not release SQL.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";

const [out] = process.argv.slice(2);
assert.ok(out && process.argv.length === 3, "output path required");
const git = (...args) => execFileSync("git", args, {encoding:"utf8"}).trim();
const revision = git("rev-parse","HEAD");
assert.match(revision,/^[a-f0-9]{40}$/);
const tracked = execFileSync("git",["ls-files","-z","--","supabase/migrations"],{encoding:"utf8"}).split("\0").filter(Boolean)
  .filter(name => /^supabase\/migrations\/[^/]+\.sql$/.test(name)).sort();
assert.equal(new Set(tracked).size,tracked.length);
function entry(path) {
  const bytes=readFileSync(path);
  const blob=createHash("sha1").update("blob "+bytes.length+"\0").update(bytes).digest("hex");
  assert.equal(blob,git("rev-parse","HEAD:"+path),"worktree differs from revision: "+path);
  return {path,blob,sha256:createHash("sha256").update(bytes).digest("hex"),bytes:bytes.length};
}
const migrations=tracked.map(entry);
const dated=migrations.filter(e => /^supabase\/migrations\/\d{8,}_/.test(e.path));
const manifest=readFileSync("scripts/pr359-cba-dated-migrations.manifest","utf8").trimEnd().split("\n").map(line=>{
  const match=/^([a-f0-9]{40})\s+([0-9]{8,}_[A-Za-z0-9_.-]+\.sql)$/.exec(line);
  assert.ok(match,"invalid dated manifest entry");
  return {path:"supabase/migrations/"+match[2],blob:match[1]};
});
assert.equal(dated.length,624);
assert.deepEqual(dated.map(({path,blob})=>({path,blob})),manifest);
const byVersion=new Map();
for(const e of migrations){
  const version=e.path.split("/").at(-1).split("_")[0];
  byVersion.set(version,[...(byVersion.get(version)??[]),e.path]);
}
const duplicateVersions=[...byVersion].filter(([,paths])=>paths.length>1).map(([version,paths])=>({version,paths}));
assert.deepEqual(duplicateVersions.filter(x=>x.version.length>=8).map(x=>x.version),["20260916190000","20260922123000","20260926123000","20261013170000"]);
const candidateRoots=[
  "scripts/pr359-cba-dated-migrations.manifest",
  "scripts/pr359-cba-rls-history-probe.sh",
  "scripts/pr359-cba-compose-local.sh",
  "docs/security/pr359-cb-a-runtime-integration-draft-20261207.sql",
  "supabase/tests/fixtures/pr359_cba_composed_intent_candidate_20261209.sql",
  "supabase/tests/fixtures/pr359_cba_deposit_reconciliation_candidate_20261210.sql",
  "supabase/tests/fixtures/pr359_cba_deposit_posting_candidate_20261210.sql",
  "supabase/tests/fixtures/pr359_cba_legacy_automation_cutover_candidate_20261213.sql",
  "supabase/tests/fixtures/pr359_cba_sms_receipt_claim_candidate_20261216.sql",
  "supabase/tests/fixtures/pr359_cba_historical_acl_hardening_candidate_20261217.sql",
  "supabase/tests/pr359_cba_historical_acl_boundary.sql",
  "server/powerhub.ts",
  "shared/supplier-correction-replay.ts",
  "client/src/components/finance/FinancialSupplierPaymentCorrectionWorkspace.tsx",
  "client/src/components/BulkSubscriberImport.tsx",
  "client/src/lib/subscriber-import.ts",
  "client/src/lib/subscriber-import.test.ts",
  "supabase/tests/pr359_cba_sms_receipt_claim_boundary.sql",
  "supabase/tests/fixtures/pr359_cba_field_reader_order_candidate_20261210.sql",
  "supabase/tests/fixtures/pr359_cba_mobile_reading_intent_candidate_20261216.sql",
  "supabase/tests/field_reading_distribution.sql",
  "supabase/migrations/20261102150000_powerhub_membership_expiry_mobile_atomicity.sql",
  "supabase/tests/fixtures/pr359_cba_owner_main_site_attachment_candidate_20261210.sql",
  "docs/security/pr359-cb-a-definer-trigger-live-evidence-20261123.json",
  "docs/security/pr359-r0-staging-policies-triggers-20261119.json",
  "docs/security/pr359-cb-a-knowledge-seed-candidate-20261209.sql",
  "docs/security/pr359-cba-owner-baseline-direction-20261219.md",
  "supabase/tests/pr359_cba_clean_start_boundary.sql",
  "supabase/tests/pr359_cba_first_company_package_rollback.sql",
  "scripts/pr359-cba-whatsapp-status-trigger-probe.sql",
  "scripts/pr359-cba-knowledge-source-check.mjs",
  "scripts/pr359-cba-source-package.mjs",
  "scripts/pr359-cba-reference-seed-payload.sql",
  "scripts/pr359-cba-reference-seed-contract.mjs",
  "scripts/pr359-cba-reference-seed-contract.test.mjs",
  "supabase/tests/pr359_cba_reference_seed_restore.sql",
  "scripts/pr359-cba-a5-disposition.mjs",
  "scripts/pr359-cba-a5-sequence-acl.mjs",
  "client/src/lib/offline-field-review-store-candidate.ts",
  "client/src/lib/offline-reading-grant-candidate.ts",
  "client/src/lib/offline-reading-runtime-store.ts",
  "client/src/pages/OfflineFieldReadingsPage.tsx",
  "client/src/pages/OfflineFieldReadingsPage.ui.test.tsx",
  "server/offline-reading-runtime-router.ts",
  "server/offline-reading-runtime-router.test.ts",
  "scripts/pr359-canonical/offline-reading-browser-proof.ts",
  "docs/security/pr359-r4-staging-root-dependency-digests-20261123.json",
  "docs/security/pr359-cba-staging-incoming-symbolic-20261217.json",
  "docs/security/pr359-cba-staging-toast-identities-20261217.json",
  "scripts/pr359-cba-a5-ownership-boundary.mjs",
  "scripts/pr359-cba-a5-ownership-boundary.test.mjs",
  "scripts/pr359-cba-disposable-runtime-boundary.mjs",
  "scripts/pr359-cba-disposable-runtime-boundary.test.mjs",
  "scripts/pr359-cba-compare-lock-cohort.mjs",
  "scripts/pr359-cba-compare-lock-cohort.test.mjs",
  "scripts/pr359-cba-target-lock-cohort.sql",
  "server/financial-deposit-correction-candidate-router.ts",
  "docs/security/pr359-cba-historical-live-source-archive-20261216.json",
  "scripts/pr359-cba-candidate-catalog.sql",
  "scripts/pr359-cba-candidate-catalog.mjs",
  "scripts/pr359-cba-compare-catalog-fingerprints.mjs",
  "scripts/pr359-cba-compare-catalog-fingerprints.test.mjs",
  "scripts/pr359-cba-restore-parity.mjs",
  "scripts/pr359-cba-restore-parity.test.mjs",
  "scripts/pr359-cba-delta-source-review.mjs",
  "scripts/pr359-cba-delta-source-review.test.mjs",
  "docs/security/pr359-r4-staging-live-ownership-fingerprints-20261123.json",
  "scripts/pr359-r4/staging-live-ownership-fingerprints.sql",
  "scripts/pr359-cba-compare-schema-packages.mjs",
  "scripts/pr359-cba-compare-schema-packages.test.mjs",
  "scripts/pr359-cba-prepare-local-project.sh",
  "scripts/pr359-cba-independent-restore.sh",
  "scripts/pr359-cba-park-cron-launcher.sh",
  "scripts/pr359-cba-park-cron-launcher.test.sh",
  "scripts/pr359-cba-mobile-session-race.sh",
  "scripts/pr359-cba-settlement-source-race.sh",
  "supabase/tests/fixtures/pr359_cba_settlement_guard_lock_candidate_20261218.sql",
  "supabase/tests/fixtures/pr359_cba_reading_cycle_lock_candidate_20261220.sql",
 "supabase/tests/fixtures/pr359_cba_exceptional_payment_candidate_20261220.sql",
  "supabase/tests/fixtures/pr359_cba_inventory_rank_candidate_20261220.sql",
  "supabase/tests/fixtures/pr359_cba_collector_lock_candidate_20261218.sql",
  "supabase/tests/pr359_cba_collector_lock_boundary.sql",
  "scripts/pr359-cba-collector-lock-race.sh",
  "scripts/pr359-cba-staff-capacity-race.sh",
  "scripts/pr359-cba-mobile-http.ts",
  "scripts/pr359-canonical/check-android-routes.mjs",
  "scripts/pr359-canonical/check-android-routes.test.mjs",
  "scripts/pr359-canonical/fixtures/android-field-reading-api.kt",
  "server/mobile-api.routes.test.ts",
  "supabase/tests/pr359_cba_mobile_http_fixture.sql",
  "scripts/pr359-cba-finalize-clean-build.mjs",
  "supabase/tests/pr359_cba_a2_legacy_payment_window.sql",
  "scripts/pr359-cba-a2-legacy-payment-window.sql",
  "scripts/pr359-cba-unified-acceptance.mjs",
  "scripts/pr359-cba-repaired-history-evidence.mjs",
  "scripts/pr359-cba-repaired-history-evidence.test.mjs",
  "scripts/pr359-cba-unified-acceptance.test.mjs",
  "scripts/pr359-cba-provider-fingerprint.sql",
  "scripts/pr359-cba-provider-components.sql",
  "supabase/tests/pr359_cba_provider_realtime_rollback.sql",
 "client/src/lib/chatReceipts.ts","client/src/lib/chat-realtime-event.ts","client/src/lib/chat-realtime-event.test.ts",
  "scripts/pr359-cba-provider-components.mjs",
  "docs/security/pr359-cba-staging-provider-components-20261217.json",
  "scripts/pr359-cba-provider-fingerprint.mjs",
  "scripts/pr359-cba-provider-fingerprint.test.mjs",
  "scripts/pr359-cba-local-browser-evidence.mjs",
  "scripts/pr359-cba-local-browser-evidence.test.mjs",
  "scripts/pr359-canonical/run-built-browser-gate.mjs",
  "client/src/lib/offline-auth.expiry.test.ts",
  "shared/offline-reading-grant.ts",
  "server/offline-reading-grant.ts",
  "server/offline-reading-grant.test.ts",
  "server/offline-reading-issuer-candidate.ts",
  "server/offline-reading-issuer-candidate.test.ts",
  "server/powerhub-supabase.ts",
  "server/powerhub-supabase-capability-access.test.ts",
  "server/b520-auth-site-snapshot.contract.test.ts",
  "supabase/tests/pr359_cba_offline_issuer_fence.sql",
  "scripts/pr359-cba-offline-issuer-race.sh",
  "supabase/tests/pr359_cba_offline_issuer_live_device.sql",
  "docs/security/pr359-cba-offline-reading-grant-20261218.md",
  "server/supabase-project-config.ts", "server/supabase-admin.ts","server/_core/supabase-auth.ts",
 "server/mobile-api.ts",
  "server/mobile-delta-service.ts",
  "server/mobile-delta-protocol.ts",
  "scripts/pr359-cba-correction-trpc-http.ts",
  "server/offline-field-review-reconnect-candidate.ts",
  "server/offline-field-review-reconnect-candidate.test.ts",
  "shared/offline-reading-roster.ts",
  "supabase/tests/pr359_cba_accounting_document_closure.sql",
  "docs/security/pr359-cba-refundable-deposit-accounting-mapping-20261218.md",
  "supabase/tests/pr359_cba_trpc_fresh_correction_sources.sql",
  "supabase/tests/fixtures/pr359_cba_invoice_share_idempotency_candidate_20261216.sql",
  "scripts/pr359-cba-prepare-independent-restore.mjs",
  "scripts/pr359-cba-prepare-independent-restore.test.mjs",
  "docs/security/pr359-r4-staging-object-register-20261120.json",
  ".github/workflows/pr359-cba-local-schema-replay.yml",
  ".github/workflows/pr359-cba-integration-isolated.yml",
  ".github/workflows/pr359-cba-unified-acceptance.yml",
  "scripts/pr359-cba-compose-local.test.sh",
  "scripts/pr359-runtime-a2-isolated-check.sh",
  "scripts/pr359-cba-a2-draft-concurrency-check.sh",
  "scripts/pr359-cba-lifecycle-fixture-check.mjs",
  "scripts/pr359-cba-writer-signature-check.mjs",
  "scripts/pr359-quota-v2-local-check.mjs",
];
// Explicitly reviewed local build and fixture inputs. Do not claim dynamic closure.
const candidatePaths=new Set([...candidateRoots, ...[
  "supabase/tests/fixtures/pr359_cba_staging_dr_legacy_helper_catalog_20261208.sql",
  "supabase/tests/fixtures/pr359_cba_staging_payment_documentation_ledger_20261208.sql",
  "scripts/pr359-cba-dated-lookahead.mjs",
  "supabase/tests/pr359_cba_writer_catalog_preflight.sql",
  "supabase/tests/pr359_cba_composed_writer_acl.sql",
  "supabase/tests/pr359_cba_composed_catalog_assert.sql",
  "supabase/tests/pr359_cba_composed_runtime_role.sql",
  "supabase/tests/pr359_cba_composed_a2_positive_run.sql",
  "supabase/tests/pr359_cba_public_url_bootstrap_local.sql",
  "supabase/tests/pr359_cba_identity_knowledge_bootstrap_local.sql",
  "supabase/tests/financial_d11_supplier_refund_subledger_cash.sql",
  "supabase/tests/financial_d12_supplier_correction_subledger.sql",
  "supabase/tests/financial_d28_source_cash_gl_chain.sql",
 "supabase/tests/fixtures/pr359_cba_knowledge_author_gate_local.sql",
  "supabase/tests/fixtures/pr359_cba_knowledge_seed_candidate_20261209.sql",
  "scripts/pr359-cba-composed-payment-visibility.sh",
  "scripts/pr359-cba-composed-correction-race.sh",
  "supabase/tests/pr359_cba_composed_correction_race_fixture.sql",
 "scripts/pr359-cba-observed-transaction.sh",
  "scripts/pr359-cba-composed-quota-race.sh",
  "supabase/tests/pr359_cba_composed_late_payment_fixture.sql",
  "supabase/tests/pr359_cba_composed_late_payment.sql",
  "supabase/tests/pr359_cba_a2_committed_source_crosswalk.sql",
  "docs/security/pr359-cba-owner-deposit-policy-decision-20261218.json",
  "scripts/pr359-cba-composed-queue-race.sh",
  "supabase/tests/pr359_cba_composed_payment_visibility_fixture.sql",
  "supabase/tests/pr359_cba_committed_queue_dispatch_boundary.sql",
  "scripts/pr359-cba-a2-handoff-snapshot.sh","scripts/pr359-cba-a2-handoff-catalog-gate.sql",
 "scripts/pr359-cba-a2-cutover-preflight.sql",
  "scripts/pr359-cba-a2-hosted-legacy-preflight.sql",
  "docs/security/pr359-cba-staging-legacy-preflight-20261217.json",
  "docs/security/pr359-cba-staging-provider-fingerprint-20261217.json",
  "supabase/tests/pr359_cba_composed_quota_race_fixture.sql",
  "supabase/tests/pr359_cba_composed_queue_race_fixture.sql",
  "supabase/tests/unified_invoice_issued_automation.sql",
  "supabase/tests/pr359_runtime_a2_isolated_setup.sql",
  "supabase/tests/pr359_runtime_a2_isolated_assert.sql",
  "supabase/tests/pr359_cba_a2_database_replay_fence.sql",
  "supabase/tests/pr359_cba_a2_service_role_fixture.sql",
  "supabase/tests/pr359_cba_lifecycle_recovery_fixture.sql",
  "scripts/pr359-canonical/run-browser-repair.mjs"
]]);
const candidateInputs=[...candidatePaths].sort().map(entry);
const report={
  format:"powerhub-cba-source-inventory-v2",revision,
  candidateOnly:true,releaseAuthorized:false,
  counts:{allMigrationFiles:migrations.length,datedMigrationFiles:dated.length,otherMigrationFiles:migrations.length-dated.length,candidateInputs:candidateInputs.length},
  migrationOrder:"lexical inventory only; not accepted execution order",
  migrations,duplicateVersions,candidateInputs,
  candidateInputScope:"explicit build and fixture inventory; dynamic dependencies not certified",
  unresolved:["original historical replay","environment identity bootstrap","database metadata acceptance","ownership and dependency closure","runtime acceptance","final CB-A approval"],
};
writeFileSync(out,JSON.stringify(report,null,2)+"\n",{flag:"wx"});
console.log("PR359_CBA_SOURCE_PACKAGE_PASS "+JSON.stringify(report.counts)+"; no execution or release approval");
