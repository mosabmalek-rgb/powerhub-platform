import test from "node:test";
import assert from "node:assert/strict";
import {verifyPeerCatalog} from "./pr359-cba-verify-repaired-peer.mjs";

function fixture(){
 const signature=n=>"powerhub_admin_complete_generator_owner_provisioning("+Array(n).fill("text").join(",")+")";
 const objects=[
  ["private","function","private.chat_create_inbox_notification_for_message()"],
  ["public","function",signature(20)],["public","function",signature(21)],
  ["public","function","unrelated()"],["public","relation","public.tenants#r"]
 ].map(([schema,kind,id],i)=>({schema,kind,id,definition_sha256:"a".repeat(64),owner:"postgres",acl_grants:[["service_role","EXECUTE"]]}));
 const original={objects,creationDefaults:[{role:"postgres"}],managedRootDependencyEdges:[{identity:"public.tenants#r"}]};
 const repaired=structuredClone(original);
 for(const o of repaired.objects.slice(0,3))o.definition_sha256="b".repeat(64);
 return {original,repaired};
}
test("accepts only the three exact function families with unchanged metadata",()=>{
 const {original,repaired}=fixture();
 assert.equal(verifyPeerCatalog(original,repaired).length,3);
});
test("rejects unchanged body, extra body, owner, ACL and dependency drift",()=>{
 for(const mutate of [
  r=>r.objects[0].definition_sha256="a".repeat(64),
  r=>r.objects[3].definition_sha256="c".repeat(64),
  r=>r.objects[1].owner="service_role",r=>r.objects[2].acl_grants=[],
  r=>r.managedRootDependencyEdges=[],r=>r.objects.pop(),r=>r.objects.push(r.objects[2])
 ]){
  const {original,repaired}=fixture();
  mutate(repaired);
  assert.throws(()=>verifyPeerCatalog(original,repaired));
 }
});
