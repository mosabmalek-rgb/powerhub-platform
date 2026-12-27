import assert from "node:assert/strict";
import test from "node:test";
import { reviewReuseSessionInventory as review } from "./pr359-cba-staging-reuse-session-review.mjs";
const base=()=>({
 format:"powerhub-staging-reuse-session-inventory-v3",snapshot_at:"2026-12-25T20:23:00Z",read_only:true,
 legacy_credentials_retired:false,target_pairing_verified:false,external_workers_drained:false,release_authorized:false,
 trial_tenants:0,application_users:0,auth_users:0,retained_auth_sessions:0,auth_sessions_without_elapsed_not_after:0,
 refresh_records_not_marked_revoked:0,mobile_sessions_without_revocation_or_elapsed_expiry:0,
 web_device_locks_without_elapsed_expiry:0,platform_invitations_not_closed_or_elapsed:0,
 tenant_invitations_not_closed_or_elapsed:0,cron_jobs:2,cron_jobs_not_marked_inactive:0,cron_launch_active_jobs:false,
 cron_execution_workers_observed:0,pending_net_requests:0,retained_net_responses:0,
});
test("zero session records and paused jobs are not credential retirement or permission to reuse",()=>{
 const r=review(base());
 assert.equal(r.disposition,"NO_RETAINED_STATE_OBSERVED");
 assert.deepEqual(r.blockingCounts,{});
 assert.equal(r.legacyCredentialsRetired,false);
 assert.equal(r.targetPairingVerified,false);
 assert.equal(r.releaseAuthorized,false);
});
test("old browser credentials remain visible even with zero Android sessions and stopped jobs",()=>{
 const r=review({...base(),retained_auth_sessions:33,auth_sessions_without_elapsed_not_after:33,refresh_records_not_marked_revoked:33});
 assert.deepEqual(r.blockingCounts,{retained_auth_sessions:33,auth_sessions_without_elapsed_not_after:33,refresh_records_not_marked_revoked:33});
 assert.equal(r.disposition,"RETAINED_STATE_REQUIRES_DISPOSITION");
});
test("rejects filtered, malformed, inconsistent, overstated, and sensitive inputs",()=>{
 for(const changes of [{read_only:false},{retained_auth_sessions:null},{cron_jobs_not_marked_inactive:3},
  {auth_sessions_without_elapsed_not_after:1},{auth_users:-1},{release_authorized:true},{legacy_credentials_retired:true},
  {unexpected:"never echo excess data"},{snapshot_at:"not-a-date"}])
  assert.throws(()=>review({...base(),...changes}),/Invalid or incomplete/);
});

test("retained invitations stop an otherwise empty reuse inventory",()=>{
 const counts={platform_invitations_not_closed_or_elapsed:1,tenant_invitations_not_closed_or_elapsed:2};
 const result=review({...base(),...counts});
 assert.deepEqual(result.blockingCounts,counts);
 assert.equal(result.disposition,"RETAINED_STATE_REQUIRES_DISPOSITION");
 assert.equal(result.releaseAuthorized,false);
 assert.throws(()=>review({...base(),format:"powerhub-staging-reuse-session-inventory-v1"}),/incomplete/);
 assert.throws(()=>review({...base(),tenant_invitations_not_closed_or_elapsed:undefined}),/incomplete/);
});

test("a launcher enabled with paused jobs is not quiescent", () => {
 const r=review({...base(),cron_launch_active_jobs:true});
 assert.equal(r.disposition,"SCHEDULER_REQUIRES_DISPOSITION");
 assert.deepEqual(r.schedulerBlockers,["CRON_LAUNCH_ENABLED"]);
});
test("unavailable settings or statistics are not zero", () => {
 const r=review({...base(),cron_launch_active_jobs:null,cron_execution_workers_observed:null});
 assert.deepEqual(r.schedulerBlockers,["CRON_LAUNCH_UNVERIFIED","CRON_WORKERS_UNVERIFIED"]);
 assert.equal(r.disposition,"SCHEDULER_REQUIRES_DISPOSITION");
});
test("active cron workers and retained HTTP state are separate findings", () => {
 const r=review({...base(),cron_execution_workers_observed:1,pending_net_requests:2,retained_net_responses:6});
 assert.deepEqual(r.schedulerBlockers,["CRON_EXECUTION_WORKERS_OBSERVED"]);
 assert.deepEqual(r.blockingCounts,{pending_net_requests:2,retained_net_responses:6});
 assert.equal(r.externalWorkersDrained,false);
});
test("missing worker fields and unsolicited drain attestations fail closed", () => {
 for(const changes of [{cron_launch_active_jobs:undefined},{cron_execution_workers_observed:undefined},
  {pending_net_requests:undefined},{external_workers_drained:true}]) {
  assert.throws(()=>review({...base(),...changes}),/Invalid or incomplete/);
 }
});
