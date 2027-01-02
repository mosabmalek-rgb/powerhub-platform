import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {isDeepStrictEqual} from "node:util";
import {pathToFileURL} from "node:url";

const signatures=["bytea, text","text, text"];
const roles=["anon","authenticated","dashboard_user","postgres","service_role","supabase_admin"];
const sample="ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
const goodHash=x=>/^[a-f0-9]{64}$/.test(x??"");
function validate(input){
 assert.equal(input?.format,"powerhub-cba-pgcrypto-custody-v1");
 assert.ok(Number.isSafeInteger(input.serverVersion)&&Math.trunc(input.serverVersion/10000)===17);
 assert.deepEqual(input.vectors,[sample,sample,true,true]);
 assert.deepEqual(input.rows.map(r=>r.arguments),signatures);
 for(const r of input.rows){
  assert.ok(goodHash(r.definition)&&goodHash(r.rawAclSha256));
  assert.deepEqual(r.extension,["pgcrypto","1.3","extensions"]);
  assert.ok(["postgres","supabase_admin"].includes(r.owner));
  assert.equal(r.strict,true);assert.equal(r.securityDefiner,false);
  assert.equal(r.volatility,"i");assert.equal(r.resultType,"bytea");
  assert.deepEqual(Object.keys(r.effective).sort(),roles);
  assert.ok(Object.values(r.effective).every(v=>v===true),"required default execution contract drift");
  assert.ok(Array.isArray(r.acl)&&r.acl.length>0);
  const ids=new Set();
  for(const tuple of r.acl){
   assert.ok(Array.isArray(tuple)&&tuple.length===4);
   const [grantor,grantee,privilege,grantable]=tuple;
   assert.equal(grantor,r.owner,"unexpected delegated grantor");
   assert.ok(["PUBLIC",...roles].includes(grantee),"unknown managed grant recipient");
   assert.equal(privilege,"EXECUTE");
   // The exact archived provider explicitly delegates EXECUTE WITH GRANT OPTION
   // to postgres; the fresh provider makes postgres the owner instead.
   const archivedPostgresGrant=r.owner==="supabase_admin"&&grantor==="supabase_admin"&&grantee==="postgres";
   assert.ok(typeof grantable==="boolean"&&(!grantable||grantee===r.owner||archivedPostgresGrant),"unreviewed non-owner grant option");
   assert.ok(!ids.has(grantee),"duplicate grant recipient");ids.add(grantee);
  }
  assert.ok(r.acl.some(x=>x[1]==="PUBLIC"&&!x[3]),"changed public execute grant");
 }
}
export function comparePgcryptoCustody(reference,target){
 validate(reference);validate(target);
 const differences=[];
 for(let i=0;i<2;i++){
  const a=reference.rows[i],b=target.rows[i];
  for(const k of ["arguments","definition","extension","securityDefiner","strict","volatility","resultType","effective"])
   assert.ok(isDeepStrictEqual(a[k],b[k]),"runtime contract mismatch: "+k);
  const aclTupleSet=r=>r.acl.map(([g,b,...rest])=>JSON.stringify([g===r.owner?"<owner>":g,b===r.owner?"<owner>":b,...rest])).sort();
  const left=aclTupleSet(a),right=aclTupleSet(b);
  const added=right.filter(x=>!left.includes(x)),removed=left.filter(x=>!right.includes(x));
  differences.push({signature:a.arguments,sourceOwner:a.owner,targetOwner:b.owner,rawAclChanged:a.rawAclSha256!==b.rawAclSha256,
   aclRepresentationChanged:a.aclIsNull!==b.aclIsNull,normalizedGrantTuplesAdded:added.map(x=>JSON.parse(x)),normalizedGrantTuplesRemoved:removed.map(x=>JSON.parse(x))});
 }
 const needsCustodyReview=differences.some(x=>x.sourceOwner!==x.targetOwner||x.rawAclChanged||x.aclRepresentationChanged
  ||x.normalizedGrantTuplesAdded.length||x.normalizedGrantTuplesRemoved.length);
 return {format:"powerhub-cba-pgcrypto-custody-comparison-v1",runtimeContractMatched:true,needsCustodyReview,
  sourceServerVersion:reference.serverVersion,targetServerVersion:target.serverVersion,differences,
  hostedCompatibilityApproved:false,managedAclChangeAuthorized:false,releaseAuthorized:false};
}
if(process.argv[1]&&import.meta.url===pathToFileURL(process.argv[1]).href){
 const [source,target]=process.argv.slice(2);
 assert.equal(process.argv.length,4);
 const load=p=>JSON.parse(readFileSync(p));
 console.log(JSON.stringify(comparePgcryptoCustody(load(source),load(target))));
}
