import test from "node:test";
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {mapProviderDDL} from "./pr359-cba-managed-ddl-hooks.mjs";
const h=JSON.parse(readFileSync(new URL("./pr359-cba-managed-ddl-hooks-reviewed.json",import.meta.url)));
const sample=()=>({format:"powerhub-cba-managed-ddl-hooks-v1",version:170012,targetAppAbsent:true,hooks:structuredClone(h),
 workers:{cronJobsRelation:false,networkQueueRelation:false,extensions:[],targetWorkerCount:2}});
const archive={format:"powerhub-cba-inert-import-static-evidence-v1",source_sha256:"a".repeat(64),
 total_top_level_statements:6001,counts:{alter_table_restore_dropped_slot:2,create_trigger:5998,disposable_dump_search_path:1},
 worker_or_provider_runtime_verified:false,hosted_import_authorized:false,release_authorized:false};
test("maps intentional internal cache notification without treating preloaded workers as isolated",()=>{
 const r=mapProviderDDL(sample(),archive);
 assert.equal(r.exactReviewedHooks,6);
 assert.equal(r.observedPreloadedWorkers,2);
 assert.equal(r.internalPostgrestSchemaReloadExpected,true);
 assert.equal(r.workerIsolationApproved,false);
 assert.equal(r.releaseAuthorized,false);
});
test("rejects same-count handler drift, unexpected event hooks and connected worker data paths",()=>{
 for(const change of [s=>s.hooks[0].sha256="a".repeat(64),s=>s.hooks[0].evttags.push("CREATE TABLE"),
  s=>s.hooks.push({...s.hooks[0],evtname:"unknown"}),s=>s.workers.networkQueueRelation=true,
  s=>s.workers.extensions.push("pg_cron"),s=>s.targetAppAbsent=false,s=>s.version++]) {
  const m=sample();change(m);
  assert.throws(()=>mapProviderDDL(m,archive));
 }
});
