import {test} from "node:test";
import assert from "node:assert/strict";
import {reviewEntries,referenceCategory,scanReferences} from "./pr359-cba-delta-source-review.mjs";
const f={schema:"public",kind:"function",id:"sample(bigint)"};
const g={schema:"private",kind:"function",id:"private.sample(text)"};
const r={schema:"public",kind:"relation",id:"public.sample_table#r"};
test("classify differences without conflating overloaded identities",()=>{
 const rows=reviewEntries([f],[g],[{...r,changedFields:["catalog_structure_sha256"]}]);
 assert.deepEqual(rows.map(x=>[x.category,x.name]),[["historical_only","sample"],["candidate_only","sample"],["changed","sample_table"]]);
 assert.throws(()=>reviewEntries([f],[f],[]),/duplicate/);
 assert.equal(reviewEntries([{...f,id:'"MixedCase"()'}],[],[])[0].name,null);
});
test("bind exact token references and omit source text and tests",()=>{
 const blob="a".repeat(40);
 const text='sample(sample_table); sample(1);\nSAMPLE(2);\nsample_suffix(); secret_fixture_text';
 const hits=scanReferences("server/a.ts",blob,text,["sample","sample_table"]);
 assert.deepEqual(hits.map(x=>[x.name,x.firstLine,x.lineCount]),[["sample",1,2],["sample_table",1,1]]);
 assert.ok(!JSON.stringify(hits).includes("secret_fixture_text"));
 assert.deepEqual(scanReferences("server/a.test.ts",blob,text,["sample"]),[]);
 assert.equal(referenceCategory("supabase/migrations/a.sql"),"migration");
 assert.equal(referenceCategory("docs/security/pr359-cb-a-runtime-integration-draft-20261207.sql"),"candidate_sql");
});
