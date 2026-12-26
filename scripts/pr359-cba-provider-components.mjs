import assert from "node:assert/strict";
const fields=["owner","strict","symbol","signature","acl_sha256","volatility","result_type","anon_execute","service_execute","security_definer","definition_sha256","authenticated_execute"].sort();
const expectedVectors={text_sha256:"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",bytea_sha256:"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",empty_sha256:"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",text_null_strict:true,bytea_null_strict:true};
function validate(v){
 assert.deepEqual(Object.keys(v).sort(),["components","digestVectors","format","realtimeSendInvoked"].sort());
 assert.equal(v.format,"powerhub-cba-provider-components-v1");assert.equal(v.realtimeSendInvoked,false);
 assert.deepEqual(v.digestVectors,expectedVectors);
 assert.equal(v.components.length,3);
 const by=new Map();
 for(const row of v.components){
  assert.deepEqual(Object.keys(row).sort(),fields);
  for(const k of ["definition_sha256","acl_sha256"])assert.match(row[k],/^[a-f0-9]{64}$/);
  for(const k of ["strict","anon_execute","authenticated_execute","service_execute","security_definer"])assert.equal(typeof row[k],"boolean");
  for(const k of ["owner","signature","result_type"])assert.ok(typeof row[k]==="string"&&row[k].length);
  assert.match(row.volatility,/^[ivs]$/);const key=row.symbol+"("+row.signature+")";assert.ok(!by.has(key));by.set(key,row);
 }
 assert.deepEqual([...by.keys()].sort(),["extensions.digest(bytea, text)","extensions.digest(text, text)","realtime.send(payload jsonb, event text, topic text, private boolean)"].sort());
 return by;
}
export function compareProviderComponents(local,hosted){
 const a=validate(local),b=validate(hosted.snapshot);
 assert.equal(hosted.environment,"powerhub-staging-dr");assert.match(hosted.observedDate,/^\d{4}-\d{2}-\d{2}$/);assert.equal(hosted.hostedCompatibilityApproved,false);
 const comparisons=[...a].map(([signature,row])=>({signature,changedFields:fields.filter(k=>row[k]!==b.get(signature)[k])}));
 const semanticFields=new Set(["strict","signature","result_type","volatility","security_definer","anon_execute","authenticated_execute","service_execute"]);
 const interfaceDrift=comparisons.filter(row=>row.changedFields.some(k=>semanticFields.has(k)));
 assert.deepEqual(interfaceDrift,[],"provider executable interface drift requires review");
 for(const [signature,localRow] of a){
  const hostedRow=b.get(signature);
  if(signature.startsWith("extensions.digest(")){
   assert.equal(localRow.definition_sha256,hostedRow.definition_sha256,"digest definition drift");
   assert.equal(localRow.owner,"supabase_admin");assert.equal(hostedRow.owner,"postgres");
   assert.equal(localRow.acl_sha256,"c1c4a67525acb2f6c3af37492ce997513fbaca25e0442627e07ff6c40d5369e4");
   assert.equal(hostedRow.acl_sha256,"73418b2708f28d82514f85dce790aa45ce37ef5dedb3a69233a0787098f892ae");
  }else{
   assert.equal(localRow.owner,hostedRow.owner);assert.equal(localRow.acl_sha256,hostedRow.acl_sha256);
   assert.equal(localRow.definition_sha256,"1bf1f10c0845cb9611224dd8268f2088f70115ee2ced0a3e9b9700437f3c10ed","unreviewed local realtime implementation");
   assert.equal(hostedRow.definition_sha256,"a59ff7fd7608eb6b987fbeb20e49aacb0b29f7ee75dbf5046e10bc5f1d058f33","unreviewed hosted realtime implementation");
  }
 }
 return {observedDate:hosted.observedDate,environment:hosted.environment,digestVectorsMatched:true,executableInterfacesMatched:true,
  components:comparisons,
  realtimeSendInvoked:false,hostedCompatibilityApproved:false};
}
