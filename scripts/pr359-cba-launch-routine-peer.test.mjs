import test from "node:test";
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {classifyLaunchRoutinePeer} from "./pr359-cba-launch-routine-peer.mjs";
const h=x=>createHash("sha256").update(x).digest("hex");
const rows=Array.from({length:15},(_,i)=>({id:"f_"+i+"(bigint)",lane:i===10?"offline":i===11?"queue":"finance",body:"\nselect "+i+";\n"}));
const pin=(x,writer=false)=>"('public."+x.id+"'::regprocedure,'"+h(x.body)+"',"+(writer?"'anchor'":"'"+x.lane+"'")+")";
const kernel="DO $overlay$\n"+rows.slice(0,12).map(x=>pin(x)).join("\n")+"\nEND $overlay$;\nDO $finance_writers$\n"+rows.slice(12).map(x=>pin(x,true)).join("\n")+"\nEND $finance_writers$;";
const dump=rows.map(x=>"-- Name: "+x.id+"; Type: FUNCTION; Schema: public; Owner: postgres\n\nCREATE FUNCTION public."+x.id+" RETURNS bigint LANGUAGE sql AS $x$"+x.body+"$x$;\n").join("");
const fixture=()=>{
 const objects=rows.map(x=>({schema:"public",kind:"function",id:x.id,owner:"postgres",anon_execute:false,authenticated_execute:false,acl_grants:x.lane==="queue"?[]:[["postgres","service_role","EXECUTE"]],acl_sha256:h("acl"),normalized_acl_sha256:h("normalized"),definition_sha256:h(x.body)}));
 const original={objects,archivedAlgorithmRootDependencies:[]},repaired=structuredClone(original);
 repaired.objects[0].definition_sha256=h("changed");
 const deltas=[{identity:objects[0].id,before:objects[0].definition_sha256,after:repaired.objects[0].definition_sha256}];
 return {original,repaired,deltas};
};
test("binds fifteen scoped actual peer identities without inferring activation or transitive consumers",()=>{
 const {original,repaired,deltas}=fixture();
 const report=classifyLaunchRoutinePeer(kernel,original,repaired,deltas,dump);
 assert.equal(report.routines.length,15);assert.ok(report.allSelectedBodiesMatch&&report.allSelectedAclMatch);
 assert.equal(report.routines[0].classification,"reviewed_delta");
 assert.ok(report.routines.every(r=>r.adjacency.classification==="missing_catalog_adjacency"&&!r.lexicalConsumersVerified&&!r.dynamicConsumersVerified));
 for(const k of ["transitiveConsumersVerified","workerIsolationApproved","permanentRegistryBound","activationAuthorized","hostedInstallAuthorized","releaseAuthorized"])assert.equal(report[k],false);
});
test("rejects body, identity, ACL and reviewed delta drift",()=>{
 const f=fixture();
 assert.throws(()=>classifyLaunchRoutinePeer(kernel,f.original,f.repaired,f.deltas,dump.replace("select 0;","select 99;")));
 assert.throws(()=>classifyLaunchRoutinePeer(kernel,f.original,f.repaired,[],dump));
 for(const mutate of [c=>{c.objects.pop()},c=>{c.objects[0].acl_grants=[]},c=>{c.objects.push(c.objects[0])}]){
  const c=structuredClone(f.repaired);mutate(c);
  assert.throws(()=>classifyLaunchRoutinePeer(kernel,f.original,c,f.deltas,dump));
 }
});
