import {test} from "node:test";
import assert from "node:assert/strict";
import {compareRestoreMetadata,classifyObjectParity,summarizeGrantDifferences,summarizeReviewedColumnLayouts} from "./pr359-cba-restore-parity.mjs";
const fn={schema:"public",kind:"function",id:"sample()",anon_execute:false,acl_sha256:"a"};
const relation={schema:"private",kind:"relation",id:"private.t#r",rls:true};
const defaults={role:"postgres",scope:"<global>",objectType:"f",grants:[]};
const source={schemas:["public","private"],objects:[fn,relation],creationDefaults:[defaults]};
test("reports creation-default differences even if all final objects match",()=>{
 const baseline={...source,creationDefaults:[]};
 const r=compareRestoreMetadata(source,baseline,source);
 assert.equal(r.metadataEqual,true);assert.equal(r.baselineDefaults.equal,false);assert.equal(r.objects.exact,2);
});
test("rejects privilege drift, missing identities and final default drift",()=>{
 const restored={...source,objects:[{...fn,anon_execute:true,acl_sha256:"b"}],creationDefaults:[{...defaults,grants:["different"]}]};
 const r=compareRestoreMetadata(source,source,restored);
 assert.equal(r.metadataEqual,false);assert.equal(r.objects.exact,0);assert.equal(r.objects.byField.anon_execute,1);assert.equal(r.objects.missing.length,1);
 assert.equal(r.restoredDefaults.byField.grants,1);assert.equal(r.releaseAuthorized,false);
 assert.throws(()=>compareRestoreMetadata(source,source,{...source,objects:[fn,fn]}),/duplicate/);
});

test("distinguishes normalized ACL parity from strict raw parity without authorizing",()=>{
 const a={...fn,normalized_acl_sha256:"a".repeat(64),acl_is_null:true};
 const b={...a,acl_sha256:"different raw representation",acl_is_null:false};
 const c={...b,normalized_acl_sha256:"b".repeat(64)};
 assert.deepEqual(classifyObjectParity([a],[b]),{matched:1,strictEqual:0,normalizedOnly:1,substantiveOrUnresolved:0});
 assert.equal(classifyObjectParity([a],[c]).substantiveOrUnresolved,1);
 assert.equal(classifyObjectParity([a],[{...b,anon_execute:true}]).substantiveOrUnresolved,1);
 assert.equal(classifyObjectParity([fn],[{...fn,acl_sha256:"other"}]).substantiveOrUnresolved,1);
 const x={...source,objects:[a]},y={...source,objects:[b]};
 assert.equal(compareRestoreMetadata(x,x,y).metadataEqual,false);
 assert.equal(compareRestoreMetadata(x,x,y).releaseAuthorized,false);
 const rel={...relation,acl_sha256:"a",catalog_structure_sha256:"b",normalized_acl_sha256:"c".repeat(64),normalized_catalog_structure_sha256:"d".repeat(64)};
 assert.equal(classifyObjectParity([rel],[{...rel,catalog_structure_sha256:"e"}]).normalizedOnly,1);
 assert.equal(classifyObjectParity([rel],[{...rel,normalized_catalog_structure_sha256:"e".repeat(64)}]).substantiveOrUnresolved,1);
});

test("counts grant differences with direction and grant option, without authorizing",()=>{
 const row={...fn,acl_grants:[["owner","role","EXECUTE",false]]};
 const after={...row,acl_grants:[["owner","role","EXECUTE",true]]};
 const result=summarizeGrantDifferences([row],[after]);
 assert.equal(result.different,1);assert.equal(result.missingTuples,1);assert.equal(result.extraTuples,1);
 assert.deepEqual(result.byPrivilege,{"function:EXECUTE:not_grantable":{missing:1,extra:0},"function:EXECUTE:grantable":{missing:0,extra:1}});
 assert.equal(summarizeGrantDifferences([row],[row]).equal,1);
 assert.equal(summarizeGrantDifferences([fn],[row]).missingEvidence,1);
 assert.throws(()=>summarizeGrantDifferences([row],[{...row,acl_grants:[...row.acl_grants,...row.acl_grants]}]),/duplicate/);
});

test("classifies only reviewed dropped-slot compaction with unchanged ordered live names",()=>{
 const row={schema:"public",kind:"relation",id:"public.tenants#r",slots:[
  {number:1,name:"id",dropped:false},{number:2,name:null,dropped:true},{number:3,name:"name",dropped:false}]};
 const restored={...row,slots:[{number:1,name:"id",dropped:false},{number:2,name:"name",dropped:false}]};
 assert.equal(summarizeReviewedColumnLayouts([row],[restored])[0].reviewedCompaction,true);
 assert.equal(summarizeReviewedColumnLayouts([row],[row])[0].physicalEqual,true);
 const drift={...restored,slots:[{number:1,name:"name",dropped:false},{number:2,name:"id",dropped:false}]};
 assert.equal(summarizeReviewedColumnLayouts([row],[drift])[0].reviewedCompaction,false);
 const obj={...relation,schema:"public",id:row.id,acl_sha256:"a",catalog_structure_sha256:"b",
   normalized_acl_sha256:"c".repeat(64),normalized_catalog_structure_sha256:"d".repeat(64)};
 const next={...obj,catalog_structure_sha256:"e"};
 const src={...source,objects:[obj],reviewedColumnLayouts:[row]};
 const good={...src,objects:[next],reviewedColumnLayouts:[restored]};
 const bad={...good,reviewedColumnLayouts:[drift]};
 assert.equal(compareRestoreMetadata(src,src,good).objectParityClassification.normalizedOnly,1);
 assert.equal(compareRestoreMetadata(src,src,good).metadataEqual,false);
 assert.equal(compareRestoreMetadata(src,src,bad).objectParityClassification.substantiveOrUnresolved,1);
 assert.equal(compareRestoreMetadata(src,src,bad).releaseAuthorized,false);
});
