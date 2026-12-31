// Offline source-only plan. Emits hashes and a closed decision inventory,
// never runnable SQL, a database connection, or an activation authority.
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {composePackageRepairs} from "./pr359-cba-compose-package-repairs.mjs";
import {verifyRepairedPackageReceipt} from "./pr359-cba-verify-repaired-peer.mjs";
import {reviewedLaunchOrigin} from "./pr359-cba-clean-launch-origin-check.mjs";
import {cleanSupabaseOrigin} from "./pr359-cba-supabase-origins.mjs";
const sha=x=>createHash("sha256").update(x).digest("hex");
const hex=(x,n)=>typeof x==="string"&&x.length===n&&/^[a-f0-9]+$/.test(x)&&!/^0+$/.test(x);
const kernelPath="supabase/tests/pr359_cba_repaired_peer_prepare_kernel.sql";
const exact=(s,needle,repl)=>{assert.equal(s.split(needle).length,2,"overlay anchor drift");return s.replace(needle,repl);};
const one=(arr,label)=>{assert.equal(arr.length,1,label);return arr[0];};
function extract(s,from,to){
 assert.equal(s.split(from).length,2);
 const start=s.indexOf(from)+from.length,end=s.indexOf(to,start);assert.ok(end>=start);
 return s.slice(start,end);
}
function observedSignature(identity){
 const m=/^public\.([a-z_0-9]+)\((.*)\)$/.exec(identity);assert.ok(m,"prepared identity format changed");
 const args=m[2]?m[2].split(", ").map(a=>{const p=/^[a-z_0-9]+ (bigint|uuid|text|numeric|boolean|timestamp with time zone)$/.exec(a);assert.ok(p,"unreviewed prepared argument type");return p[1];}):[];
 return m[1]+"("+args.join(",")+")";
}

export function extractLaunchLanePins(kernel){
 const old=extract(kernel,"DO $overlay$","END $overlay$;"),writers=extract(kernel,"DO $finance_writers$","END $finance_writers$;");
 const pins=[...old.matchAll(/\('public\.([^']+)'::regprocedure,'([a-f0-9]{64})','(finance|offline|queue)'\)/g)].map(([,signature,before,lane])=>({signature,before,lane,original:true}));
 const extra=[...writers.matchAll(/\('public\.([^']+)'::regprocedure,'([a-f0-9]{64})',/g)].map(([,signature,before])=>({signature,before,lane:"finance",original:false}));
 assert.equal(pins.length,12);assert.equal(extra.length,3);assert.equal(new Set([...pins,...extra].map(p=>p.signature)).size,15);
 const mutations=extract(old,"p.proname NOT IN (",") THEN 'admits'").match(/'[^']+'/g).map(x=>x.slice(1,-1));assert.equal(new Set(mutations).size,6);
 const name=p=>p.signature.split("(")[0];assert.ok(mutations.every(n=>pins.some(p=>name(p)===n&&p.lane==="finance")));
 const [oneLine,offlineLine]=["single_line","offline_line"].map(key=>extract(old,`${key} constant text:=$body$`,"$body$;"));
 const format=extract(old,"next_check:=format($guard$","$guard$,");
 const guard=extract(writers,"guard constant text := $g$","$g$;");
 const rows=[...pins.map(p=>({...p,locked:p.lane!=="finance"||mutations.includes(name(p)),anchor:p.lane==="offline"?offlineLine:oneLine})),...extra.map(p=>({...p,locked:true}))];
 for(const p of rows){
  if(p.original){p.replacement=format.replace("%I",p.locked?"admits_locked":"admits").replace("%L",`'${p.lane}'`);continue;}
  switch(name(p)){
   case "powerhub_refund_subscriber_security_deposit":p.anchor="begin\n  if p_client_operation_id";p.replacement="begin\n  "+guard+"\n  if p_client_operation_id";break;
   case "powerhub_financial_gl_post_source":p.anchor=" v_plan:=public.powerhub_financial_gl_source_plan(";p.replacement=" IF p_source_type IN ('invoice','payment','deposit_application','deposit_application_reversal') THEN\n  "+guard+"\n END IF;\n"+p.anchor;break;
   case "powerhub_financial_gl_recognize_billed_service":p.anchor=" v_month:=(p_period||'-01')::date;";p.replacement=" "+guard+"\n"+p.anchor;break;
   default:assert.fail("unknown scoped writer");
  }
 }
 for(const [lane,n] of [["finance",13],["offline",1],["queue",1]])assert.equal(rows.filter(x=>x.lane===lane).length,n);
 assert.equal(rows.filter(x=>!x.locked).length,4);
 return rows;
}

export function validatePreparedBoundary(prepared,revision,digest){
 assert.equal(prepared.format,"powerhub-prepared-lane-inventory-v1");assert.equal(prepared.revision,revision);assert.equal(prepared.draftSha256,digest);assert.equal(prepared.schemaEpoch,2);
 for(const k of ["hosted","activationAuthorized","installAuthorized","releaseAuthorized"])assert.equal(prepared[k],false);
 assert.deepEqual(prepared.decisions,[{lane:"finance",approved:false},{lane:"offline",approved:false},{lane:"queue",approved:false}]);
 assert.equal(prepared.routines.length,15);assert.equal(new Set(prepared.routines.map(x=>x.identity)).size,15);
}

export function derivePermanentLaunchBodyPins(draftSql,kernel,prepared,revision,repairedSha){
 assert.equal(sha(draftSql),repairedSha);validatePreparedBoundary(prepared,revision,repairedSha);
 const dump=Buffer.from(draftSql).toString("utf8"),headings=[...dump.matchAll(/^-- Name: (.+); Type: ([^;]+); Schema: ([^;]+); Owner: (.+)$/gm)];
 return extractLaunchLanePins(kernel).map(p=>{
  const name=p.signature.split("(")[0];const hit=one(headings.map((h,i)=>({h,i})).filter(({h})=>h[2]==="FUNCTION"&&h[3]==="public"&&h[1].startsWith(name+"(")),"exact public function section");
  assert.equal(hit.h[4],"postgres");const section=dump.slice(hit.h.index,headings[hit.i+1]?.index??dump.length);const body=one([...section.matchAll(/\bAS (\$[a-zA-Z_0-9]*\$)([\s\S]*?)\1;/g)],"one function body")[2];assert.equal(sha(body),p.before);
  const observed=one(prepared.routines.filter(x=>observedSignature(x.identity)===p.signature),"prepared routine identity");assert.equal(observed.lane,p.lane);assert.equal(observed.owner,"postgres");assert.equal(observed.browserExecute,false);assert.equal(observed.serviceExecute,p.lane!=="queue");
  const preparedBody=exact(body,p.anchor,p.replacement);assert.equal(sha(preparedBody),observed.bodySha256,"measured prepared body mismatch");
  const permanent=p.locked?"powerhub_private.cba_launch_admits_locked":"powerhub_private.cba_launch_admits";const proposed=exact(preparedBody,`cba_combined_admission_probe.${p.locked?"admits_locked":"admits"}`,permanent);
  assert.ok(!proposed.includes("cba_combined_admission_probe")&&!proposed.includes("CBA_DISPOSABLE_ONLY")&&!proposed.includes("CBA_OFFLINE_FENCE_DISPOSABLE_ONLY"));
  return {identity:"public."+p.signature,lane:p.lane,locked:p.locked,original:p.original,originalBodySha256:p.before,anchorSha256:sha(p.anchor),preparedBodySha256:sha(preparedBody),permanentBodySha256:sha(proposed),securityDefiner:observed.securityDefiner,serviceExecute:observed.serviceExecute};
 });
}

export function bindLaunchCandidate({revision,archive,catalog,receipt,sourceInventory,kernel,prepared,origin}){
 assert.ok(hex(revision,40));assert.equal(sourceInventory.revision,revision);assert.equal(sourceInventory.candidateOnly,true);assert.equal(sourceInventory.releaseAuthorized,false);
 const target=cleanSupabaseOrigin(origin);assert.equal(origin,target);assert.equal(target,reviewedLaunchOrigin);
 const record=one(sourceInventory.candidateInputs.filter(x=>x.path===kernelPath),"kernel source binding");assert.equal(record.sha256,sha(kernel));assert.equal(record.bytes,Buffer.byteLength(kernel));
 const verified=verifyRepairedPackageReceipt(revision,archive,catalog,receipt);
 const {draftSql}=composePackageRepairs(archive,sha(archive));assert.equal(sha(draftSql),verified.repairedDraftSha256);
 validatePreparedBoundary(prepared,revision,verified.repairedDraftSha256);
 const rows=derivePermanentLaunchBodyPins(draftSql,kernel,prepared,revision,verified.repairedDraftSha256).map(p=>{
  const original=one(catalog.objects.filter(x=>x.schema==="public"&&x.kind==="function"&&x.id===p.identity.slice("public.".length)),"catalog exact identity");
  assert.equal(original.owner,"postgres");assert.equal(original.security_definer,p.securityDefiner);assert.equal(original.anon_execute,false);assert.equal(original.authenticated_execute,false);assert.equal(original.acl_grants.some(x=>x[1]==="service_role"&&x[2]==="EXECUTE"),p.serviceExecute);
  assert.ok(hex(original.definition_sha256,64)&&hex(original.acl_sha256,64)&&hex(original.normalized_acl_sha256,64));
  const permanent=p.locked?"powerhub_private.cba_launch_admits_locked":"powerhub_private.cba_launch_admits";
  return {identity:p.identity,lane:p.lane,originalFixture:p.original,admissionMode:p.locked?"locked":"snapshot",guardIdentity:permanent,originalRepairedBodySha256:p.originalBodySha256,observedPreparedBodySha256:p.preparedBodySha256,proposedPermanentBodySha256:p.permanentBodySha256,anchorSha256:p.anchorSha256,owner:original.owner,securityDefiner:original.security_definer,archivedCatalogDefinitionSha256:original.definition_sha256,aclSha256:original.acl_sha256,normalizedAclSha256:original.normalized_acl_sha256,browserExecute:false,serviceExecute:p.serviceExecute};
 }).sort((a,b)=>a.identity.localeCompare(b.identity));
 return {format:"powerhub-launch-closed-source-candidate-v1",targetBinding:{origin:target,projectRef:new URL(target).hostname.split(".")[0],databaseOid:null,verifiedConnection:false},revision,schemaEpoch:2,archiveSha256:verified.archivedImportSha256,repairedSha256:verified.repairedDraftSha256,catalogSha256:sha(JSON.stringify(catalog)),sourceInventorySha256:sha(JSON.stringify(sourceInventory)),preparedInventorySha256:sha(JSON.stringify(prepared)),kernelSha256:sha(kernel),registry:{target:"powerhub_private.cba_launch_target",decision:"powerhub_private.cba_launch_decision",queueUpdateGuard:"powerhub_private.cba_launch_guard_queue_update",decisions:prepared.decisions},routines:rows,workerIsolationApproved:false,targetCatalogParityVerified:false,installed:false,executionAuthorized:false,activationAuthorized:false,installAuthorized:false,releaseAuthorized:false};
}
