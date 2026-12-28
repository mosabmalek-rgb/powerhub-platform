import test from "node:test";
import assert from "node:assert/strict";
import {comparePgcryptoCustody} from "./pr359-cba-pgcrypto-custody.mjs";
function make(owner){
 const sample="ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
 return {format:"powerhub-cba-pgcrypto-custody-v1",serverVersion:170012,vectors:[sample,sample,true,true],
  rows:["bytea, text","text, text"].map(args=>({arguments:args,definition:"a".repeat(64),rawAclSha256:(owner==="postgres"?"b":"c").repeat(64),
   extension:["pgcrypto","1.3","extensions"],volatility:"i",strict:true,securityDefiner:false,resultType:"bytea",
   owner,aclIsNull:false,acl:[[owner,"PUBLIC","EXECUTE",false],[owner,owner,"EXECUTE",true]],
   effective:Object.fromEntries(["anon","authenticated","dashboard_user","postgres","service_role","supabase_admin"].map(x=>[x,true]))}))};
}
test("identical custody is a functional check but never release approval",()=>{
 const r=comparePgcryptoCustody(make("postgres"),make("postgres"));
 assert.equal(r.needsCustodyReview,false);assert.equal(r.hostedCompatibilityApproved,false);
});
test("reports changed custody and additional raw grants even with unchanged effective access",()=>{
 const source=make("supabase_admin"),target=make("postgres");
 source.rows.forEach(r=>r.acl.push(["supabase_admin","postgres","EXECUTE",true]));
 target.rows[0].acl.push(["postgres","dashboard_user","EXECUTE",false]);
 const r=comparePgcryptoCustody(source,target);
 assert.equal(r.runtimeContractMatched,true);assert.equal(r.needsCustodyReview,true);
 assert.deepEqual(r.differences[0].normalizedGrantTuplesAdded,[["<owner>","dashboard_user","EXECUTE",false]]);
 assert.equal(r.managedAclChangeAuthorized,false);
});
test("rejects extended execution, definition drift, non-owner grant option and missing overloads",()=>{
 for(const edit of [x=>x.rows[0].effective.anon=false,x=>x.rows[0].definition="d".repeat(64),
  x=>x.rows[0].acl.push(["postgres","dashboard_user","EXECUTE",true]),x=>x.rows.pop(),
  x=>x.rows[0].acl.push(["postgres","arbitrary_role","EXECUTE",false]),x=>x.vectors[1]="changed"]){
  const src=make("supabase_admin"),tar=make("postgres");edit(tar);
  assert.throws(()=>comparePgcryptoCustody(src,tar));
 }
});
