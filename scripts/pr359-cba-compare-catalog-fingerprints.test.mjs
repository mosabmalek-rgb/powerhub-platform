import {test} from "node:test";
import assert from "node:assert/strict";
import {compareCatalogFingerprints} from "./pr359-cba-compare-catalog-fingerprints.mjs";
const a="a".repeat(64),b="b".repeat(64);
const f={schema:"public",kind:"function",id:"f()",owner:"postgres",extension_name:"",acl_sha256:a,definition_sha256:a,security_definer:false,anon_execute:false,authenticated_execute:true};
const r={schema:"private",kind:"relation",id:"private.t#r",owner:"postgres",extension_name:"",acl_sha256:a,relkind:"r",rls:true,force_rls:false,catalog_structure_sha256:a,catalog_structure_not_full_ddl:true};
test("counts definition, ACL and relation changes separately, without approving",()=>{
 const result=compareCatalogFingerprints([f,r],[{...f,definition_sha256:b,acl_sha256:b},{...r,rls:false,catalog_structure_sha256:b}]);
 assert.equal(result.summary.matched,2);assert.equal(result.summary.changed,2);
 assert.equal(result.summary.byField.acl_sha256,1);assert.equal(result.summary.byField.rls,1);
 assert.equal(result.summary.functions.changed,1);assert.equal(result.summary.relations.changed,1);
 assert.equal(result.ownershipApproved,false);assert.equal(result.fullRelationDdlProven,false);
});
test("exact comparison, missing identities and malformed metadata",()=>{
 assert.equal(compareCatalogFingerprints([f,r],[f]).summary.exact,1);
 assert.equal(compareCatalogFingerprints([f,r],[f,r]).summary.exact,2);
 for(const invalid of [[f,f],[{...f,definition_sha256:"?"}],[{...r,rls:"true"}],[{...r,catalog_structure_not_full_ddl:false}]])assert.throws(()=>compareCatalogFingerprints([f,r],invalid));
});
