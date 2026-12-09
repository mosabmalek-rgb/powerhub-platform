import {test} from "node:test";
import assert from "node:assert/strict";
import {compareRestoreMetadata} from "./pr359-cba-restore-parity.mjs";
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
