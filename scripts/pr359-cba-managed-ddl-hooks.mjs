import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {pathToFileURL} from "node:url";
const exact=JSON.parse(readFileSync(new URL("./pr359-cba-managed-ddl-hooks-reviewed.json",import.meta.url),"utf8"));
const fields=["evtname","evtevent","evtenabled","evttags","prosecdef","owner","proconfig","routine","sha256"];
function shape(row){
 assert.deepEqual(Object.keys(row).sort(),fields.slice().sort(),"event hook field coverage changed");
 return fields.map(k=>row[k]);
}
export function mapProviderDDL(observed,archive){
 assert.equal(observed.format,"powerhub-cba-managed-ddl-hooks-v1");
 assert.equal(observed.version,170012,"target PostgreSQL version needs review");
 assert.equal(observed.targetAppAbsent,true,"expected the uninitialized target");
 assert.equal(observed.hooks.length,exact.length,"extra or missing enabled provider hook");
 for(const [i,row] of observed.hooks.entries())assert.deepEqual(shape(row),shape(exact[i]),"provider event hook drift");
 assert.equal(archive.format,"powerhub-cba-inert-import-static-evidence-v1");
 assert.match(archive.source_sha256,/^[0-9a-f]{64}$/);
 assert.ok(Number.isSafeInteger(archive.total_top_level_statements)&&archive.total_top_level_statements>5000);
 assert.equal(archive.counts?.disposable_dump_search_path,1);
 assert.ok(archive.counts?.create_trigger>0&&archive.counts?.alter_table_restore_dropped_slot===2);
 assert.equal(archive.worker_or_provider_runtime_verified,false);
 assert.equal(archive.hosted_import_authorized,false);
 assert.equal(archive.release_authorized,false);
 for(const c of Object.keys(archive.counts))
  assert.match(c,/^(?:alter_(?:default_privileges|(?:function|schema|sequence|table)_owner|table_(?:constraint|identity|restore_dropped_slot|row_security))|create_(?:function|index|policy|schema|sequence|table|trigger)|disposable_dump_search_path|grant|revoke|set)$/);
 assert.equal(Object.values(archive.counts).reduce((x,y)=>x+y,0),archive.total_top_level_statements);
 const w=observed.workers;
 assert.equal(w.cronJobsRelation,false,"target already has a cron-job relation");
 assert.equal(w.networkQueueRelation,false,"target already has a network queue");
 assert.deepEqual(w.extensions,[],"target worker extensions are not absent");
 assert.ok(Number.isSafeInteger(w.targetWorkerCount)&&w.targetWorkerCount>=0);
 return {format:"powerhub-cba-managed-ddl-impact-review-v1",sourceSha256:archive.source_sha256,
  exactReviewedHooks:exact.length,relevantHooks:["pgrst_ddl_watch","pgrst_drop_watch"],
  internalPostgrestSchemaReloadExpected:true,applicationWorkerRelationsPresent:false,
  observedPreloadedWorkers:w.targetWorkerCount,workerIsolationApproved:false,
  transactionalImportExecuted:false,hostedImportAuthorized:false,releaseAuthorized:false};
}
if(process.argv[1]&&import.meta.url===pathToFileURL(process.argv[1]).href){
 assert.equal(process.argv.length,4);
 const load=p=>JSON.parse(readFileSync(p,"utf8"));
 console.log(JSON.stringify(mapProviderDDL(load(process.argv[2]),load(process.argv[3]))));
}
