// Non-authorizing review of candidate-only runtime restrictions. Do not use
// this report to remove guards, enable features, or install the candidate.
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {readFileSync} from "node:fs";
import {pathToFileURL} from "node:url";

const expectedNames=new Set([
 "powerhub_cba_deposit_application_correction_approve",
 "powerhub_cba_deposit_application_correction_preview",
 "powerhub_cba_deposit_application_correction_request",
 "powerhub_cba_deposit_application_reversal_payload",
 "powerhub_cba_deposit_receipt_correction_approve",
 "powerhub_cba_deposit_receipt_correction_request",
 "powerhub_cba_deposit_receipt_lot_balance",
 "powerhub_cba_deposit_refund_recovery_approve",
 "powerhub_cba_deposit_refund_recovery_request",
 "powerhub_cba_deposit_unused_receipt_source",
 "powerhub_cba_reserve_offline_reading_device",
 "powerhub_guard_unified_automation_insert_cba",
]);
const hash=text=>createHash("sha256").update(text).digest("hex");
export function reportDisposableRuntimeBoundary(dump, depositRouter, offlineRouter) {
 const headings=[...dump.matchAll(/^-- Name: (.*); Type: (.*); Schema: (.*); Owner: (.*)$/gm)];
 assert.ok(headings.length>0,"missing dump headings");
 const functions=[],seen=new Set(),triggerAttachments=[];
 for(const [i,h] of headings.entries()){
  const [,signature,type,schema,owner]=h, section=dump.slice(h.index,headings[i+1]?.index??dump.length);
  if(type==="TRIGGER" && /EXECUTE FUNCTION public\.powerhub_guard_unified_automation_insert_cba\(\)/.test(section)){
   assert.match(section,/CREATE TRIGGER powerhub_guard_unified_automation_insert_cba BEFORE INSERT OR UPDATE OF [^;]+ ON public\.notification_messages FOR EACH ROW/);
   triggerAttachments.push({schema,scope:"notification_messages INSERT and guarded field UPDATE",sectionSha256:hash(section)});
  }
  if(type!=="FUNCTION")continue;
  const name=signature.split("(")[0];
  const marker=section.includes("CBA_DISPOSABLE_ONLY")||section.includes("CBA_OFFLINE_FENCE_DISPOSABLE_ONLY");
  if(!marker&&!expectedNames.has(name))continue;
  assert.ok(expectedNames.has(name)&&!seen.has(name),"unexpected or duplicate disposable routine");
  seen.add(name);
  assert.equal(schema,"public");
  assert.equal(owner,"postgres");
  assert.ok(marker,"expected candidate-only routine lacks its known guard");
  assert.match(section,/current_database\(\)\s*<>\s*'pr359_runtime_integration_test'/);
  const family=name.includes("_deposit_")?"depositCorrections":name.includes("_offline_")?"offlineReservation":"messagingProducerFence";
  functions.push({signature,schema,family,disposableDatabaseOnly:true,dumpSectionSha256:hash(section)});
 }
 assert.deepEqual([...seen].sort(),[...expectedNames].sort());
 assert.equal(triggerAttachments.length,1);
 for(const [router,flag] of [[depositRouter,"POWERHUB_CBA_LOCAL_DEPOSIT_CORRECTIONS"],[offlineRouter,"POWERHUB_CBA_LOCAL_OFFLINE_READINGS"]]){
  assert.ok(router.includes(flag),"local runtime switch absent");
  assert.match(router,/\benv\.VERCEL\s*\|\|\s*env\.VERCEL_ENV\b/,"local hosted-environment restriction absent");
  for(const marker of ["POWERHUB_CLOUDFLARE_PAGES","CF_PAGES","POWERHUB_CLEAN_LAUNCH_PHASE"])
   assert.ok(router.includes("env."+marker+"!==undefined"),"managed launch restriction absent");
  for(const constraint of ['["test","development"]','url.protocol==="http:"','["127.0.0.1","[::1]","localhost"]'])
   assert.ok(router.includes(constraint),"local runtime restriction absent");
 }
 return {scope:"current disposable candidate runtime restriction inventory",databaseRoutines:functions.sort((a,b)=>a.signature.localeCompare(b.signature)),
  triggerAttachments,localServerRoutes:{depositCorrections:{sourceSha256:hash(depositRouter),localDevelopmentOnly:true},
   offlineReadings:{sourceSha256:hash(offlineRouter),localDevelopmentOnly:true}},
  hostedCompatibilityApproved:false,guardRemovalAuthorized:false,releaseAuthorized:false};
}

if(process.argv[1]&&import.meta.url===pathToFileURL(process.argv[1]).href){
 assert.equal(process.argv.length,3,"Pass an exact verified candidate application-schema.sql");
 const report=reportDisposableRuntimeBoundary(
  readFileSync(process.argv[2],"utf8"),readFileSync("server/financial-deposit-correction-candidate-router.ts","utf8"),
  readFileSync("server/offline-reading-runtime-router.ts","utf8"));
 console.log(JSON.stringify(report,null,2));
}
