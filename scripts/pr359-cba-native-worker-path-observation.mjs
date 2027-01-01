// Read-only snapshot witness for the same guarded native disposable app stack.
// Does not authorize worker activation, hosted install, or scheduler execution.
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
const temp=process.env.RUNNER_TEMP||"",revision=process.env.GITHUB_SHA||"";
const receipt=name=>JSON.parse(fs.readFileSync(path.join(temp,name),"utf8"));
const expected={
 localDatabase:true,parked:true,extensionCount:0,cronNamespaceAbsent:true,
 cronJobAbsent:true,cronRunDetailsAbsent:true,netRequestQueueAbsent:true,netResponseAbsent:true,
};
const query=`SELECT jsonb_build_object(
 'localDatabase',current_database()='postgres' AND current_user='postgres' AND session_user='postgres' AND inet_server_addr() IS NULL AND NOT pg_is_in_recovery(),
 'parked',current_setting('cron.launch_active_jobs',true)='off' AND current_setting('cron.database_name',true)='pr359_cba_cron_idle' AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle',
 'extensionCount',(SELECT count(*) FROM pg_extension WHERE extname IN ('pg_cron','pg_net')),
 'cronNamespaceAbsent',to_regnamespace('cron') IS NULL,
 'cronJobAbsent',to_regclass('cron.job') IS NULL,
 'cronRunDetailsAbsent',to_regclass('cron.job_run_details') IS NULL,
 'netRequestQueueAbsent',to_regclass('net.http_request_queue') IS NULL,
 'netResponseAbsent',to_regclass('net._http_response') IS NULL
 )::text;`;
export function observeNativeWorkerPaths(binding){
 assert.equal(process.env.GITHUB_ACTIONS,"true");
 assert.equal(process.env.GITHUB_REF,"refs/heads/test/cba-runtime-integration-20261207");
 assert.equal(process.env.POWERHUB_CBA_NATIVE_WORKER_OBSERVATION,"1");
 assert.equal(process.env.POWERHUB_CBA_NATIVE_SUBSCRIBER_LIFECYCLE,"1");
 assert.equal(process.env.POWERHUB_CBA_NATIVE_TENANT_OWNER_FIXTURE,"1");
 assert.equal(process.env.POWERHUB_CBA_NATIVE_STAFF_FIXTURE,"1");
 assert.equal(process.env.POWERHUB_CBA_NATIVE_REST_PROOF,"1");
 assert.equal(process.env.POWERHUB_CBA_NATIVE_AUTH_LINKAGE_PROOF,"1");
 for(const flag of ["POWERHUB_CBA_NATIVE_STAFF_BROWSER","POWERHUB_CBA_NATIVE_STAFF_RECOVERY",
   "POWERHUB_CBA_NATIVE_PAYMENT_RECEIPT_FIXTURE","POWERHUB_CBA_NATIVE_MESSAGE_CONFIG",
   "POWERHUB_CBA_NATIVE_MAINTENANCE_FIXTURE","POWERHUB_CBA_NATIVE_FUEL_FIXTURE"])assert.ok(!process.env[flag]);
 assert.equal(process.env.POWERHUB_CBA_NATIVE_FIRST_OWNER_FIXTURE,"1");
 assert.equal(process.env.POWERHUB_CBA_NATIVE_REFERENCE_APP_PROOF,"1");
 assert.equal(process.env.POWERHUB_CBA_REPAIRED_STORAGE_PREP,"1");
 assert.ok(!process.env.VERCEL&&!process.env.VERCEL_ENV);
 assert.match(revision,/^[a-f0-9]{40}$/);
 assert.ok(path.isAbsolute(temp)&&binding.temp===temp&&binding.revision===revision);
 assert.equal(binding.localProject,path.join(temp,"pr359-cba-independent-restore"));
 assert.equal(fs.realpathSync(binding.localProject),binding.localProject);
 assert.ok(!fs.lstatSync(path.join(binding.localProject,"supabase/.temp/project-ref"),{throwIfNoEntry:false}));
 const ref=receipt("cba-native-local-reference-app-evidence.json");
 const joined=receipt("cba-parked-schema-join/parked-schema-join-receipt.json");
 assert.equal(ref.revision,revision);assert.equal(joined.revision,revision);
 assert.equal(ref.referenceSeedVerified,true);assert.equal(ref.mountedCatalogVerified,true);
 assert.equal(ref.hosted,false);assert.equal(ref.releaseAuthorized,false);
 const observed=JSON.parse(binding.sql(query));
 // Compare only known existence metadata. No queue contents, URLs or payloads
 // are queried or logged; unexpectedly present worker paths fail closed.
 assert.deepEqual(observed,expected);
 return observed;
}
export function writeNativeWorkerPathObservation(binding,before){
 assert.ok(process.exitCode===undefined||process.exitCode===0);
 const after=observeNativeWorkerPaths(binding);
 const successful=(name,format,fields)=>{
  const value=receipt(name);
  assert.equal(value.format,format);assert.equal(value.revision,revision);
  assert.equal(value.syntheticOnly,true);assert.equal(value.hosted,false);
  assert.equal(value.releaseAuthorized,false);assert.equal(Object.hasOwn(value,"stage"),false);
  for(const [key,expectedValue] of Object.entries(fields))assert.equal(value[key],expectedValue);
 };
 successful("cba-native-local-first-owner-fixture-evidence.json","powerhub-cba-native-local-first-owner-fixture-v1",
  {nativeAuthVerified:true,oneTimeFixtureCommitted:true,normalOwnerLogin:true,ownerAccessVerified:true,productionInitializer:false,realOwnerAuthorized:false});
 successful("cba-native-local-tenant-owner-fixture-evidence.json","powerhub-cba-native-local-tenant-owner-fixture-v1",
  {companyCreated:true,sameOperationReplay:true,ownerPasswordHandoff:true,ownerBranchVerified:true});
 successful("cba-native-local-staff-fixture-evidence.json","powerhub-cba-native-local-staff-fixture-v1",
  {staffCreationVerified:true,defaultRightsVerified:true,customRightsVerified:true,exactPersistedAssignments:true});
 successful("cba-native-local-subscriber-lifecycle-evidence.json","powerhub-cba-native-local-subscriber-lifecycle-v1",
  {ordinarySubscriberLifecycle:true,exactReplay:true,quotaUsage:true,ledgerUnchanged:true,purgeStarted:false,providerStarted:0,catalogUnchanged:true});
 assert.deepEqual(before,expected);
 assert.deepEqual(after,before);
 fs.writeFileSync(path.join(temp,"cba-native-local-worker-path-observation.json"),
  JSON.stringify({revision,syntheticOnly:true,before,after,ordinaryFixtureCompleted:true,
   scope:"parked-native-disposable-boundary-snapshots",continuousNonUseVerified:false,
   schedulerIntegrationVerified:false,semanticWorkerSafetyAcceptance:false,physicalWorkerGatePassed:false,
   hosted:false,releaseAuthorized:false})+"\n",{flag:"wx",mode:0o600});
 console.log("PR359_CBA_NATIVE_LOCAL_WORKER_PATH_OBSERVATION_PASS parked=true native_boundary_snapshots=true continuous_nonuse_verified=false scheduler_integration_verified=false physical_worker_gate_passed=false hosted=false release_authorized=false");
}
