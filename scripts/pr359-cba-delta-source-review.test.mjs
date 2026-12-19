import {createHash} from "node:crypto";
import {test} from "node:test";
import assert from "node:assert/strict";
import {reviewEntries,referenceCategory,scanReferences,reconcileOwnershipObservations,bindArchivedDependencies,bindHistoricalDisposition,compareHistoricalRootAdjacency,combinedHistoricalFrontier,verifyIncomingRelationEdgePayloads} from "./pr359-cba-delta-source-review.mjs";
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

test("includes executed candidate overlays without accepting arbitrary SQL fixtures",()=>{
 const overlays=[
  ["pr359_cba_historical_acl_hardening_candidate_20261217.sql","cba_offline_reading_device_fences"],
  ["pr359_cba_settlement_guard_lock_candidate_20261218.sql","powerhub_settlement_lock_guard"],
  ["pr359_cba_collector_lock_candidate_20261218.sql","powerhub_create_payment"],
 ];
 for(const [file,name] of overlays){
  const path="supabase/tests/fixtures/"+file;
  assert.equal(referenceCategory(path),"candidate_sql");
  assert.equal(scanReferences(path,"b".repeat(40),"-- other\nSELECT "+name+"()",[name])[0].firstLine,2);
 }
 assert.equal(referenceCategory("supabase/tests/fixtures/pr359_uninstalled_review_trial.sql"),null);
});
test("separates exact owner observations from retirement and dependency approval",()=>{
 const old={...f,owner:"postgres",extension_name:""};
 const changed={...old,directApplicationDependencies:{count:2,sha256:"a".repeat(64)}};
 const added={...r,owner:"postgres",extension_name:"",directApplicationDependencies:{count:0,sha256:"b".repeat(64)}};
 const absent={...g,owner:"postgres",extension_name:""};
 const refs=[{category:"migration"}];
 const rows=[{...f,category:"changed",references:refs},
  {...r,category:"candidate_only",references:refs},{...g,category:"historical_only",references:[]}];
 const result=reconcileOwnershipObservations(rows,[old,absent],[changed,added]);
 assert.deepEqual(result.counts,{total:3,retainedOwnerAndExtension:1,retainedOwnerOrExtensionChanged:0,
  candidateOwnerObserved:1,historicalAbsent:1,candidateWithSourceReference:1,currentDependencyEvidence:2});
 assert.ok(result.entries.every(x=>!x.ownershipApproved&&!x.retirementApproved&&!x.dependencyClosureApproved));
 assert.equal(result.entries[2].directDependencyEvidence,null);
 assert.throws(()=>reconcileOwnershipObservations(rows,[old,absent],[changed,added,absent]),/category/);
 assert.throws(()=>reconcileOwnershipObservations([...rows,rows[0]],[old,absent],[changed,added]),/duplicate/);
 const mismatch=reconcileOwnershipObservations(rows,[old,absent],[{...changed,owner:"other"},added]);
 assert.equal(mismatch.counts.retainedOwnerOrExtensionChanged,1);
});

test("bind archived roots and missing identity-owned pairs without retirement or digest equivalence",()=>{
 const seq={schema:"public",kind:"relation",id:"public.sample_table_id_seq#S"};
 const review=[{...r,category:"historical_only"},{...seq,category:"historical_only"},
  {...f,category:"changed"},{...g,category:"candidate_only"}];
 const entries=[r,seq,f].map(x=>({kind:x.kind,identity:x.id,incoming_edges:1,outgoing_edges:2,
  incoming_sha256:"a".repeat(64),outgoing_sha256:"b".repeat(64)}));
 const archive={format:"PR359_R4_STAGING_ROOT_DEPENDENCY_DIGESTS_V1",root_count:3,unique_root_count:3,entries};
 const sequences={format:"PR359_CB_A_STAGING_SEQUENCE_OWNERSHIP_CATALOG_V1",expected_sequences:1,
  rows:[{sequence_schema:"public",sequence_name:"sample_table_id_seq",owning_table_schema:"public",
   owning_table_name:"sample_table",owning_column_name:"id",ownership_dependency_type:"i"}]};
 const result=bindArchivedDependencies(review,archive,sequences);
 assert.deepEqual(result.counts,{reviewed:4,archivedRootsBound:3,absentRoots:2,absentIdentityPairs:1});
 assert.ok(result.rows.every(x=>!x.comparableWithCurrentDirectDigest&&!x.dependencyClosureApproved));
 assert.equal(result.pairs[0].retirementApproved,false);
 assert.throws(()=>bindArchivedDependencies(review,{...archive,entries:entries.slice(1),root_count:2,unique_root_count:2},sequences),/identity mismatch/);
});

test("archived table group records both identities and refuses evidence drift",()=>{
 const table="public.emergency_requests#r",sequence="public.emergency_requests_id_seq#S";
 const signature="p6_assert_subscription_guard()";
 const binding={rows:[table,sequence,signature,"unknown()"].map(id=>({id,category:"historical_only"})),
  pairs:[{table,sequence,identityOwnershipObserved:true}]};
 const functions={format:"R0 functions inventory v1",objects:[{schema:"public",signature,definition_sha256:"a".repeat(64)}]};
 const relations={format:"R0 relations inventory v1",objects:[{schema:"public",name:"emergency_requests",kind:"r"}]};
 const structures={objects:[...Array.from({length:7},()=>({schema:"public",category:"CONSTRAINT",details:{table:"emergency_requests"}})),
  {schema:"public",category:"INDEX",details:{table:"emergency_requests"}}]};
 const r=bindHistoricalDisposition(binding,functions,relations,structures);
 assert.deepEqual(r.counts,{historicalAbsent:4,reviewed:3,reviewGroups:2,unclassified:1,historicalRetirementApproved:0});
 assert.ok(r.decisions.every(x=>!x.retirementApproved));
 assert.deepEqual(r.unclassified,["unknown()"]);
 assert.throws(()=>bindHistoricalDisposition(binding,functions,relations,{objects:structures.objects.slice(1)}));
 assert.throws(()=>bindHistoricalDisposition({...binding,pairs:[]},functions,relations,structures),/ownership evidence/);
});

test("comparable historical adjacency detects changes outside the original metadata delta",()=>{
 const third={schema:"public",kind:"relation",id:"public.other#r"};
 const row=o=>({kind:o.kind,identity:o.id,incoming_edges:1,outgoing_edges:2,
  managed_incoming:0,managed_outgoing:0,unidentified_incoming:0,unidentified_outgoing:0,
  incoming_sha256:"a".repeat(64),outgoing_sha256:"b".repeat(64)});
 const archive={format:"PR359_R4_STAGING_ROOT_DEPENDENCY_DIGESTS_V1",root_count:3,unique_root_count:3,entries:[row(f),row(r),row(third)]};
 const current=[row(f),{...row(r),incoming_sha256:"c".repeat(64)},row(g)];
 const result=compareHistoricalRootAdjacency(archive,current,[f,r,g],[f,third,g]);
 assert.deepEqual(result.counts,{historical:3,current:3,matched:2,exact:1,changed:1,historicalOnly:1,candidateOnly:1,deltaMatched:1,deltaExact:1,deltaChanged:0,additionalChanged:1});
 assert.equal(result.entries.find(x=>x.id===r.id).inOriginalDelta,false);
 assert.equal(result.releaseAuthorized,false);
 assert.throws(()=>compareHistoricalRootAdjacency(archive,current.slice(1),[f,r,g],[f,third,g]),/coverage/);
 assert.throws(()=>compareHistoricalRootAdjacency(archive,[...current,current[0]],[f,r,g],[f,third,g]),/duplicate/);
});

test("combines metadata and additional dependency-only changes without losing identities or granting approval",()=>{
 const other={schema:"public",kind:"relation",id:"public.other#r"};
 const metadata=[{...f,category:"changed",changedFields:["definition_sha256"]},{...g,category:"candidate_only",changedFields:[]}];
 const adjacency={counts:{additionalChanged:1},entries:[
  {...f,status:"exact_root_adjacency",changedFields:[]},
  {...g,status:"candidate_only"},
  {...other,status:"changed_root_adjacency",changedFields:["incoming_edges","incoming_sha256"]}
 ]};
 const result=combinedHistoricalFrontier(metadata,adjacency,[f,g,other]);
 assert.deepEqual(result.counts,{total:3,metadata:2,additionalDependencyOnly:1,dependencyCountChanged:1,dependencyDigestOnlyChanged:0,metadataOnly:1,historicalOnly:0,candidateOnly:1});
 assert.equal(result.review.find(x=>x.id===other.id).priority,"DEPENDENCY_COUNT_CHANGED");
 assert.ok(result.review.every(x=>!x.dependencyClosureApproved&&!x.ownershipApproved));
 assert.throws(()=>combinedHistoricalFrontier(metadata,{...adjacency,entries:adjacency.entries.slice(1)},[f,g,other]),/missing dependency/);
 assert.throws(()=>combinedHistoricalFrontier(metadata,adjacency,[f,g]),/missing current/);
});

test("catalog payload retains duplicate edges and rejects same-count peer substitution",()=>{
 const edge={dependency:"a",peer_catalog:"pg_class",peer_type:"index",peer_schema:"public",peer_identity:"public.expected",root_subid:0,peer_subid:0};
 const payload=[edge,edge].map(e=>JSON.stringify(e)).join("\n");
 const hash=s=>createHash("sha256").update(s).digest("hex");
 const rows=[{identity:r.id,kind:r.kind,incoming_edges:2,incoming_sha256:hash(payload)},
  {identity:"public.empty#r",kind:"relation",incoming_edges:0,incoming_sha256:hash("")}];
 const input=[{identity:r.id,payload}];
 assert.deepEqual(verifyIncomingRelationEdgePayloads(rows,input).get(r.id),[edge,edge]);
 assert.deepEqual(verifyIncomingRelationEdgePayloads(rows,input).get("public.empty#r"),[]);
 assert.throws(()=>verifyIncomingRelationEdgePayloads(rows,[{identity:r.id,payload:payload.replace("expected","changed")}]),/digest mismatch/);
 assert.throws(()=>verifyIncomingRelationEdgePayloads(rows,[]),/missing incoming members/);
 assert.throws(()=>verifyIncomingRelationEdgePayloads(rows,[...input,...input]),/duplicate/);
});

test("inter-site transfer prelocks the settlement trigger's scopes before its source writes",async()=>{
 const {readFile}=await import("node:fs/promises");
 const [overlay,transfer,trigger]=await Promise.all([
  "supabase/tests/fixtures/pr359_cba_collector_lock_candidate_20261218.sql",
  "supabase/migrations/20261112121946_powerhub_financial_b3101_cross_site_audit_link_safety.sql",
  "supabase/migrations/20261104231115_powerhub_inventory_accounting_treatment.sql"
 ].map(path=>readFile(path,"utf8")));
 const period=overlay.split("$period$")[1];
 const prelocks=overlay.split("$site_locks$")[1];
 const rowOrder=transfer.indexOf("FOR UPDATE",transfer.indexOf("INTO v_to"));
 const sourceWrite=transfer.indexOf("INSERT INTO public.account_transactions");
 assert.ok(rowOrder>=0&&rowOrder<transfer.indexOf(period)&&transfer.indexOf(period)<sourceWrite);
 assert.ok(transfer.indexOf("B310_SITE_ACCOUNT_MAPPING_INVALID")<transfer.indexOf(period));
 assert.match(trigger,/ORDER BY s\.tenant_id,s\.site_id,s\.guard_mode[\s\S]*?'powerhub-financial-settlement-site:'/);
 assert.deepEqual([...prelocks.matchAll(/'powerhub-financial-settlement-site:'\|\|p_tenant_id::text\|\|':'\|\|(least|greatest)\(p_from_site_id,p_to_site_id\)::text,0/g)].map(m=>m[1]),["least","greatest"]);
 const accrual=overlay.split("$accrual$")[1];
 assert.match(accrual,/v_period:=to_char\(now\(\) AT TIME ZONE 'Asia\/Gaza','YYYY-MM'\)/);
 assert.deepEqual([...accrual.matchAll(/'powerhub:accrual-period:'\|\|p_tenant_id::text\|\|':'\|\|(least|greatest)\(p_from_site_id,p_to_site_id\)::text\|\|':'\|\|v_period,0/g)].map(m=>m[1]),["least","greatest"]);
 assert.match(overlay,/replace\(expected,replacement,inter_site_accrual_locks\|\|replacement\)/);
 assert.match(overlay,/replace\(expected,inter_site_period_anchor,inter_site_settlement_locks\)/);
});
