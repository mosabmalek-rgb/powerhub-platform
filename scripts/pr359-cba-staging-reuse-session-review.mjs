import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const counters = [
 "trial_tenants","application_users","auth_users","retained_auth_sessions",
 "auth_sessions_without_elapsed_not_after","refresh_records_not_marked_revoked",
 "mobile_sessions_without_revocation_or_elapsed_expiry","web_device_locks_without_elapsed_expiry",
 "platform_invitations_not_closed_or_elapsed","tenant_invitations_not_closed_or_elapsed",
 "cron_jobs","cron_jobs_not_marked_inactive",
];
const flags = ["legacy_credentials_retired","target_pairing_verified","release_authorized"];
const expected = new Set(["format","snapshot_at","read_only",...counters,...flags]);

// These counts establish a lower bound on remaining retained state, not on
// valid legacy credentials. Even an empty result never releases the target.
export function reviewReuseSessionInventory(inventory) {
 if (inventory?.format !== "powerhub-staging-reuse-session-inventory-v2" ||
     inventory.read_only !== true ||
     typeof inventory.snapshot_at !== "string" || !Number.isFinite(Date.parse(inventory.snapshot_at)) ||
     Object.keys(inventory).some(k => !expected.has(k)) ||
     flags.some(k => inventory[k] !== false) ||
     counters.some(k => !Number.isSafeInteger(inventory[k]) || inventory[k] < 0) ||
     inventory.auth_sessions_without_elapsed_not_after > inventory.retained_auth_sessions ||
     inventory.cron_jobs_not_marked_inactive > inventory.cron_jobs) {
  throw new Error("Invalid or incomplete read-only reuse inventory");
 }
 const blockingCounts = Object.fromEntries(counters.filter(k=>k!=="cron_jobs" && inventory[k]>0)
  .map(k=>[k,inventory[k]]));
 return {
  format:"powerhub-staging-reuse-session-review-v2",snapshotAt:inventory.snapshot_at,blockingCounts,
  disposition:Object.keys(blockingCounts).length>0?"RETAINED_STATE_REQUIRES_DISPOSITION":"NO_RETAINED_STATE_OBSERVED",
  legacyCredentialsRetired:false,targetPairingVerified:false,releaseAuthorized:false,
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
