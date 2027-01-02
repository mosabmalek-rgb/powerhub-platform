import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const counters = [
 "trial_tenants","application_users","auth_users","retained_auth_sessions",
 "auth_sessions_without_elapsed_not_after","refresh_records_not_marked_revoked",
 "mobile_sessions_without_revocation_or_elapsed_expiry","web_device_locks_without_elapsed_expiry",
 "platform_invitations_not_closed_or_elapsed","tenant_invitations_not_closed_or_elapsed",
 "cron_jobs","cron_jobs_not_marked_inactive","pending_net_requests","retained_net_responses",
];
const flags = ["legacy_credentials_retired","target_pairing_verified","external_workers_drained","release_authorized"];
const expected = new Set(["format","snapshot_at","read_only",...counters,...flags,"cron_launch_active_jobs","cron_execution_workers_observed"]);

// These counts establish a lower bound on remaining retained state, not on
// valid legacy credentials. Even an empty result never releases the target.
export function reviewReuseSessionInventory(inventory) {
 if (inventory?.format !== "powerhub-staging-reuse-session-inventory-v3" ||
     inventory.read_only !== true ||
     typeof inventory.snapshot_at !== "string" || !Number.isFinite(Date.parse(inventory.snapshot_at)) ||
     Object.keys(inventory).some(k => !expected.has(k)) ||
     ![true,false,null].includes(inventory.cron_launch_active_jobs) ||
     (inventory.cron_execution_workers_observed !== null &&
      (!Number.isSafeInteger(inventory.cron_execution_workers_observed) || inventory.cron_execution_workers_observed < 0)) ||
     flags.some(k => inventory[k] !== false) ||
     counters.some(k => !Number.isSafeInteger(inventory[k]) || inventory[k] < 0) ||
     inventory.auth_sessions_without_elapsed_not_after > inventory.retained_auth_sessions ||
     inventory.cron_jobs_not_marked_inactive > inventory.cron_jobs) {
  throw new Error("Invalid or incomplete read-only reuse inventory");
 }
 const blockingCounts = Object.fromEntries(counters.filter(k=>k!=="cron_jobs" && inventory[k]>0)
  .map(k=>[k,inventory[k]]));
 const schedulerBlockers = [
  ...(inventory.cron_launch_active_jobs === true ? ["CRON_LAUNCH_ENABLED"] :
      inventory.cron_launch_active_jobs === null ? ["CRON_LAUNCH_UNVERIFIED"] : []),
  ...(inventory.cron_execution_workers_observed === null ? ["CRON_WORKERS_UNVERIFIED"] :
      inventory.cron_execution_workers_observed > 0 ? ["CRON_EXECUTION_WORKERS_OBSERVED"] : []),
 ];
 return {
  format:"powerhub-staging-reuse-session-review-v3",snapshotAt:inventory.snapshot_at,blockingCounts,schedulerBlockers,
  disposition:Object.keys(blockingCounts).length>0?"RETAINED_STATE_REQUIRES_DISPOSITION":
    schedulerBlockers.length>0?"SCHEDULER_REQUIRES_DISPOSITION":"NO_RETAINED_STATE_OBSERVED",
  legacyCredentialsRetired:false,targetPairingVerified:false,externalWorkersDrained:false,releaseAuthorized:false,
 };
}
if (process.argv[1] && import.meta.url===pathToFileURL(process.argv[1]).href) {
 try {
  if (process.argv.length!==3) throw new Error();
  console.log(JSON.stringify(reviewReuseSessionInventory(JSON.parse(readFileSync(process.argv[2],"utf8"))),null,2));
 } catch {
  console.error("Invalid or incomplete read-only reuse inventory");
  process.exitCode=2;
 }
}
