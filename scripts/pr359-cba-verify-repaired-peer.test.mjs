import test from "node:test";
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {classifyPinnedDepositReceiptPaths,classifyInternalCallSites,classifySupplementalInternalEdges,classifySupplementalWriterRoots,supplementalWriterRoots,verifyPeerCatalog,paymentReceiptRepairDefinitionPins,maintenanceRepairDefinitionPins,staffResetBeginRepairDefinitionPins} from "./pr359-cba-verify-repaired-peer.mjs";
import {verifyCrossRestoreCatalogs} from "./pr359-cba-join-unparked-schema.mjs";

function physicalToast(catalog,oid,override={}){
 const payload=JSON.stringify({peer_type:"toast table",dependency:"i",peer_subid:0,root_subid:0,
  peer_schema:"pg_toast",peer_catalog:"pg_class",peer_identity:"pg_toast.pg_toast_"+oid,...override});
 const identity="public.tenants#r";
 catalog.incomingRelationEdgePayloads=[{identity,payload}];
 catalog.archivedAlgorithmRootDependencies=[{identity,kind:"relation",incoming_edges:1,
  incoming_sha256:createHash("sha256").update(payload).digest("hex")}];
}
function fixture(){
 const signature=n=>"powerhub_admin_complete_generator_owner_provisioning("+Array(n).fill("text").join(",")+")";
 const objects=[
  ["private","function","private.chat_create_inbox_notification_for_message()"],
  ["public","function",signature(20)],["public","function",signature(21)],
  ["private","function","private.chat_broadcast_message_event()"],["private","function","private.chat_broadcast_receipt_event()"],
  ["public","function","powerhub_save_tenant_tweetsms_account(bigint,bigint,text,text,text,text,integer,boolean)"],
  ["public","function","powerhub_record_tenant_tweetsms_test(bigint,bigint,timestamp with time zone,boolean,integer,text)"],
  ["public","function","powerhub_mark_sms_provider_request_started(bigint,bigint,integer)"],
  ["public","function","powerhub_resolve_sms_needs_review(bigint,bigint,text,text)"],
  ["public","function","powerhub_claim_sms_notification(bigint,bigint)"],
  ["public","function","powerhub_mobile_create_field_reading(bigint,bigint,bigint,bigint,uuid,timestamp with time zone,numeric,text,text,text,text,boolean,boolean,text,double precision,double precision)"],
  ["public","function","powerhub_enforce_single_reading_per_cycle()"],
  ["public","function","powerhub_create_payment(bigint,bigint,bigint,bigint,bigint,text,numeric,text,bigint,text,text,text,text,text,bigint,uuid)"],
  ["public","function","powerhub_create_payment_with_discount(bigint,bigint,bigint,bigint,bigint,text,numeric,text,bigint,text,text,text,text,text,bigint,uuid,numeric,text)"],
  ["public","function","powerhub_refund_subscriber_security_deposit(bigint,bigint,bigint,bigint,numeric,text,bigint,text,text,uuid,boolean)"],
  ["public","function","powerhub_finalize_expired_subscriber_purge(bigint)"],
  ["public","function",paymentReceiptRepairDefinitionPins.identity],
  ["public","function",maintenanceRepairDefinitionPins.identity],
  ["public","function",staffResetBeginRepairDefinitionPins.identity],
  ["public","function","unrelated()"],["public","relation","public.tenants#r"]
 ].map(([schema,kind,id],i)=>({schema,kind,id,definition_sha256:id===paymentReceiptRepairDefinitionPins.identity?paymentReceiptRepairDefinitionPins.before:id===maintenanceRepairDefinitionPins.identity?maintenanceRepairDefinitionPins.before:id===staffResetBeginRepairDefinitionPins.identity?staffResetBeginRepairDefinitionPins.before:"a".repeat(64),owner:"postgres",acl_grants:[["service_role","EXECUTE"]]}));
 const original={objects,creationDefaults:[{role:"postgres"}],managedRootDependencyEdges:[{identity:"public.tenants#r"}]};
 physicalToast(original,100);
 const repaired=structuredClone(original);
 physicalToast(repaired,999);
 for(const o of repaired.objects.slice(0,19))o.definition_sha256=o.id===paymentReceiptRepairDefinitionPins.identity?paymentReceiptRepairDefinitionPins.after:o.id===maintenanceRepairDefinitionPins.identity?maintenanceRepairDefinitionPins.after:o.id===staffResetBeginRepairDefinitionPins.identity?staffResetBeginRepairDefinitionPins.after:"b".repeat(64);
 return {original,repaired};
}
test("accepts only the nineteen exact function bodies with unchanged metadata",()=>{
 const {original,repaired}=fixture();
 assert.equal(verifyPeerCatalog(original,repaired).length,19);
});
test("rejects unchanged body, extra body, owner, ACL and dependency drift",()=>{
 for(const mutate of [
  r=>r.objects[0].definition_sha256="a".repeat(64),
  r=>r.objects[19].definition_sha256="c".repeat(64),
  r=>r.objects[18].definition_sha256="c".repeat(64),
  r=>r.objects[17].definition_sha256="c".repeat(64),
  r=>r.objects[16].definition_sha256="c".repeat(64),
  r=>r.objects[1].owner="service_role",r=>r.objects[2].acl_grants=[],
  r=>r.managedRootDependencyEdges=[],r=>r.objects.pop(),r=>r.objects.push(r.objects[2])
 ]){
  const {original,repaired}=fixture();
  mutate(repaired);
  assert.throws(()=>verifyPeerCatalog(original,repaired));
 }
});

test("requires raw edge integrity and does not mask non-TOAST dependency drift",()=>{
 const {original,repaired}=fixture();
 repaired.archivedAlgorithmRootDependencies[0].incoming_sha256="0".repeat(64);
 assert.throws(()=>verifyPeerCatalog(original,repaired),/raw incoming edge digest/);
 physicalToast(repaired,999,{dependency:"a"});
 assert.throws(()=>verifyPeerCatalog(original,repaired),/catalog graph/);
});

test("joins an independently observed repaired schema to the same parked original without widening graph comparison",()=>{
 const {original,repaired}=fixture();
 const observed=structuredClone(repaired);
 physicalToast(observed,1001);
 const deltas=verifyPeerCatalog(original,repaired);
 assert.deepEqual(verifyCrossRestoreCatalogs(original,repaired,observed,deltas),deltas);
 // Even an exact changed-body count does not excuse any non-TOAST edge drift
 // or a different final definition in the same approved family.
 const edgeDrift=structuredClone(observed);
 physicalToast(edgeDrift,1002,{dependency:"a"});
 assert.throws(()=>verifyCrossRestoreCatalogs(original,repaired,edgeDrift,deltas),/catalog graph/);
 const bodyDrift=structuredClone(observed);
 bodyDrift.objects[0].definition_sha256="e".repeat(64);
 assert.throws(()=>verifyCrossRestoreCatalogs(original,repaired,bodyDrift,deltas),/delta list differs/);
});

test("supplemental observed roots bind installed definitions, exact deltas and ACL metadata without claiming closure",()=>{
 const objects=supplementalWriterRoots.map(n=>({schema:"public",kind:"function",id:n+"(bigint)",definition_sha256:"a".repeat(64),owner:"postgres",acl_grants:[["service_role","EXECUTE"]]}));
 const original={objects}, repaired=structuredClone(original);
 repaired.objects[0].definition_sha256="b".repeat(64);
 const delta={identity:objects[0].id,before:"a".repeat(64),after:"b".repeat(64)};
 const actual=classifySupplementalWriterRoots(original,repaired,[delta]);
 assert.equal(actual.allSelectedRootsPresent,true);
 assert.equal(actual.routines.length,supplementalWriterRoots.length);
 assert.equal(actual.routines.filter(r=>r.classification==="installed_reviewed_definition_delta").length,1);
 assert.ok(actual.routines.every(r=>r.installedTransitiveConsumersVerified===false&&/^[a-f0-9]{64}$/.test(r.aclMetadataSha256)));
 assert.equal(actual.globalCallerClosureApproved,false);
 assert.equal(actual.globalLockOrderApproved,false);
 assert.throws(()=>classifySupplementalWriterRoots(original,repaired,[]));
 for(const mutate of [
  c=>c.objects[0].acl_grants=[],
  c=>c.objects.push(c.objects[0]),
  c=>c.objects.shift()
 ]){
  const drift=structuredClone(repaired);mutate(drift);
  assert.throws(()=>classifySupplementalWriterRoots(original,drift,[delta]));
 }
 const absent={objects:objects.slice(1)};
 const incomplete=classifySupplementalWriterRoots(absent,structuredClone(absent),[]);
 assert.deepEqual(incomplete.missing,[supplementalWriterRoots[0]]);
 assert.equal(incomplete.allSelectedRootsPresent,false);
});

test("installed lexical internal edge review distinguishes exact matches, drift and ambiguous targets",()=>{
 const names=["powerhub_create_subscriber_with_security_deposit","powerhub_record_security_deposit_receipt",
 "powerhub_financial_gl_correction_readiness","powerhub_financial_gl_reversal_source_proof"];
 const objects=names.map(n=>({schema:"public",kind:"function",id:n+"(bigint)",definition_sha256:"a".repeat(64)}));
 const catalog={objects,archivedAlgorithmRootDependencies:[]};
 const section=(caller,body)=>"-- Name: "+caller+"(bigint); Type: FUNCTION; Schema: public; Owner: postgres\n\nCREATE FUNCTION public."+caller+"(bigint) RETURNS void\n AS $x$\n"+body+"\n$x$;\n";
 const first=section(names[0],"perform public."+names[1]+"(1);"), second=section(names[2],("perform public."+names[3]+"(1);\n").repeat(2));
 const report=classifySupplementalInternalEdges(catalog,first+second);
 assert.equal(report.allSourceBoundLexicalCountsMatch,true);
 assert.equal(report.globalCallerClosureApproved,false);
 assert.ok(report.edges.every(e=>!e.executionVerified&&!e.dynamicConsumersVerified));
 const drift=classifySupplementalInternalEdges(catalog,first+section(names[2],"select 1;"));
 assert.equal(drift.edges[1].classification,"installed_lexical_count_requires_review");
 const extra=structuredClone(catalog);extra.objects.push({...objects[1],id:names[1]+"(text)"});
 assert.equal(classifySupplementalInternalEdges(extra,first+second).edges[0].classification,"missing_or_ambiguous_installed_family");
});

// Exercise the separate read-only scoped launch peer join in this existing CI test entrypoint.
import "./pr359-cba-launch-routine-peer.test.mjs";

test("mismatch diagnostic distinguishes lexical code, comments and string literals without control-flow claims",()=>{
 const x="public.target_fn(";
 const body="select 1 from "+x+"1);\n-- "+x+"2)\n/* "+x+"3) */\nperform "+x+"4);\nselect '"+x+"5)';";
 const r=classifyInternalCallSites(body,"target_fn");
 assert.equal(r.lexicalMaskComplete,true);
 assert.deepEqual(r.sites.map(s=>s.context),["code","line_comment","block_comment","code","string_literal"]);
 assert.equal(r.sites[0].precedingKeyword,"from");
 assert.equal(r.sites[3].precedingKeyword,"perform");
 assert.ok(r.sites.every(s=>s.bodyControlFlowVerified===false&&/^[a-f0-9]{64}$/.test(s.precedingFragmentSha256)));
});

test("unreviewed two-call receipt text does not qualify for pinned replay/fresh classification",()=>{
 const arbitrary="if found then perform public.powerhub_record_security_deposit_receipt(1); return; end if; perform public.powerhub_record_security_deposit_receipt(1);";
 assert.equal(classifyPinnedDepositReceiptPaths(arbitrary),null);
});
