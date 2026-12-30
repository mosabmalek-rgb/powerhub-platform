import {readFileSync} from "node:fs";
import {createHash} from "node:crypto";
import test from "node:test";
import assert from "node:assert/strict";
import {verifyManagedSourceSections,verifyOwnershipBoundary,reconcileIncomingReview,reviewCanonicalLegacyContracts,verifyProtectedArchiveFingerprints,verifyApplicationSourceCohort,verifyApplicationOwnershipMetadata,verifyNewApplicationRisk} from "./pr359-cba-a5-ownership-boundary.mjs";

const revision="a".repeat(40);
function fixture(){
 const [app,shared,archive]=["a","b","c"].map(id=>({schema:"public",kind:"function",id}));
 const owner={owner:"postgres",extension_name:""};
 const section={root:shared.id,schema:"public",type:"FUNCTION",managedSchemas:["auth"]};
 const edge={identity:shared.id,edge:{peerSchema:"auth"}};
 const catalog={objects:[{...app,...owner},{...shared,...owner}],managedRootDependencyEdges:[],managedChildDependencyEdges:[edge]};
 const comparison={revision,ownershipApproved:false,releaseAuthorized:false,historicalOnly:[archive],counts:{candidate:2,historicalOnly:1},
  combinedFrontier:{counts:{total:2},review:[{...shared,category:"candidate_only",metadataFields:[],dependencyFields:[]},{...archive,category:"historical_only"}]}};
 const noApproval={ownershipApproved:false,dependencyClosureApproved:false,retirementApproved:false};
 const retain={...noApproval,owner:"postgres",extension:"",managedCatalogDependencyEdges:[],managedCatalogEdgeGroups:0,metadataFields:[],dependencyFields:[]};
 const disposition={revision,...noApproval,appOwnedApproved:false,releaseAuthorized:false,destructiveAllowlist:[],unboundManagedSections:[],managedSections:[section],
  counts:{total:3,candidate:2,historicalProtected:1,frontier:2,classification:{APP_OWNED_CANDIDATE:1,SHARED_DEPENDENCY_CANDIDATE:1,HISTORICAL_PROTECTED:1},
   frontierClassification:{SHARED_DEPENDENCY_CANDIDATE:1,HISTORICAL_PROTECTED:1}},
  rows:[
   {...app,...retain,classification:"APP_OWNED_CANDIDATE",frontier:null,disposition:"RETAIN_CANDIDATE_NO_OBSERVED_DELTA",managedSourceSections:[],managedChildDependencyEdges:[]},
   {...shared,...retain,classification:"SHARED_DEPENDENCY_CANDIDATE",frontier:"candidate_only",disposition:"RETAIN_CANDIDATE_REVIEW_DELTA",managedSourceSections:[section],managedChildDependencyEdges:[edge]},
   {...archive,...noApproval,classification:"HISTORICAL_PROTECTED",frontier:"historical_only",stagingSourceArchived:true,disposition:"PRESERVE_HISTORICAL_UNTIL_CANONICAL_DECISION"},
  ]};
 return [catalog,comparison,disposition];
}

test("inventory is complete, deterministic, and non-authorizing",()=>{
 const result=verifyOwnershipBoundary(...fixture(),revision);
 assert.deepEqual(result.unresolvedFrontier.map(r=>r.id),["b","c"]);
 assert.equal(result.unresolvedFrontierCount,2);
 assert.deepEqual(result.historicalDispositionReview.candidateOnlyArchiveExclusions,[]);
 assert.deepEqual(result.historicalDispositionReview.canonicalDecisionRequired.map(x=>x.id),["c"]);
 assert.equal(result.ownershipApproved,false);
 assert.equal(result.retirementApproved,false);
});
test("rejects missing identities, stale evidence, unbound dependencies, and premature decisions",()=>{
 for(const mutate of [
  a=>a[1].revision="b".repeat(40), a=>a[2].rows.pop(),
  a=>a[2].rows[1].classification="APP_OWNED_CANDIDATE",
  a=>a[2].rows[1].managedChildDependencyEdges=[],
  a=>a[2].rows[1].managedSourceSections=[],
  a=>a[2].managedSections.push({root:"missing"}),
  a=>a[2].rows[0].owner="different",
  a=>a[2].rows[2].retirementApproved=true,
  a=>a[2].rows[2].disposition="DROP",
  a=>a[2].rows[2].disposition="ARCHIVE_ONLY_TEST_HELPER_NEW_CANDIDATE",
  a=>a[2].rows[2].disposition="ARCHIVE_ONLY_EMPTY_LEGACY_RELATION_NEW_CANDIDATE",
  a=>a[2].counts.frontierClassification.HISTORICAL_PROTECTED=0,
 ]){
  const args=fixture();mutate(args);assert.throws(()=>verifyOwnershipBoundary(...args,revision));
 }
});

function incomingFixture(){
 const id="public.example#r", oldDigest="2".repeat(64), newDigest="3".repeat(64);
 const metadata={kind:"relation",identity:id,incoming_edges:2,outgoing_edges:1,outgoing_sha256:"4".repeat(64),
  managed_incoming:0,managed_outgoing:0,unidentified_incoming:0,unidentified_outgoing:0};
 const old={...metadata,incoming_sha256:oldDigest}, current={...metadata,incoming_sha256:newDigest};
 const row={schema:"public",kind:"relation",id,frontier:"changed",metadataFields:[],dependencyFields:["incoming_sha256"],
  reviewerLane:"incoming_digest_only",classification:"APP_OWNED_CANDIDATE",
  ownershipApproved:false,dependencyClosureApproved:false,retirementApproved:false,
  incomingDependencyReview:{historicalDigest:oldDigest,candidateDigest:newDigest,edgeCount:2,
   toastIdentityReview:{exactHistoricalDigestReconstructed:true,reconstructedDigest:oldDigest}}};
 return [{archivedAlgorithmRootDependencies:[current]},{
  rows:[row,{schema:"public",kind:"function",id:"another()",frontier:"changed",reviewerLane:"definition_or_structure_change"}],
  counts:{frontier:2,incomingToastCounts:{exactHistoricalDigestReconstructed:1},incomingFkCounts:{exactHistoricalDigestReconstructed:0}}
 },{entries:[old]}];
}

test("exact incoming digest triage preserves ownership and other technical review",()=>{
 const proof=reconcileIncomingReview(...incomingFixture());
 assert.deepEqual(proof.reconstructed,[{id:"public.example#r",reason:"TOAST_IDENTITY_ONLY"}]);
 assert.deepEqual(proof.remainingTechnicalReview,[{id:"another()",lane:"definition_or_structure_change"}]);
 assert.equal(proof.ownershipFrontierUnchanged,2);
 assert.equal(proof.ownershipApproved,false);
});

test("rejects stale digests, mixed metadata and promoted ownership",()=>{
 for(const mutate of [
  v=>v[0].archivedAlgorithmRootDependencies[0].incoming_sha256="9".repeat(64),
  v=>v[2].entries[0].outgoing_edges++,
  v=>v[1].rows[0].metadataFields.push("owner"),
  v=>v[1].rows[0].ownershipApproved=true,
  v=>v[1].counts.incomingToastCounts.exactHistoricalDigestReconstructed=2,
 ]){
  const vals=incomingFixture();mutate(vals);assert.throws(()=>reconcileIncomingReview(...vals));
 }
});


test("protected archive independently matches archived capture and rejects changed metadata",()=>{
 const archive=JSON.parse(readFileSync(new URL("../docs/security/pr359-cba-historical-live-source-archive-20261216.json",import.meta.url)));
 const fingerprints=JSON.parse(readFileSync(new URL("../docs/security/pr359-r4-staging-live-ownership-fingerprints-20261123.json",import.meta.url)));
 const expected=[
  ...archive.functions.map(f=>f.proname+"("+f.args+")"),
  ...archive.tables.map(r=>"public."+r.relname+"#r"),
  ...archive.sequences.map(r=>"public."+r.relname+"#S"),
 ];
 assert.equal(expected.length,10);
 const result=verifyProtectedArchiveFingerprints(archive,fingerprints,expected);
 assert.equal(result.identities.length,10);
 assert.equal(result.relationStructureVerified,true);
 assert.equal(result.relationStructureCount,6);
 assert.equal(result.fullExecutableDdlVerified,false);
 assert.equal(result.ownershipApproved,false);
 assert.equal(result.retirementApproved,false);
 for(const mutate of [
  a=>{a.functions[0].definition+=" ";a.functions[0].digest=createHash("sha256").update(a.functions[0].definition).digest("hex");},
  a=>{a.functions[0].security_definer=!a.functions[0].security_definer;},
  a=>{a.tables[0].relforcerowsecurity=!a.tables[0].relforcerowsecurity;},
  a=>{a.tables[0].columns[0].type="integer";},
  a=>{a.tables[1].columns[1].not_null=false;},
  a=>{a.tables[2].constraints.pop();},
  a=>{a.tables[0].indexes[0]=a.tables[0].indexes[0].replace("(id)","(tenant_id)");},
  a=>{a.tables[1].policies=1;},
  a=>{a.tables[2].triggers=1;},
  a=>{a.sequences[0].seqmax="9223372036854775806";},
  a=>{a.sequences[1].seqcache="2";},
  a=>{a.sequences[2].owned_by="column id of table other";},
  a=>{a.sequences[0].acl="";},
  a=>{a.tables.push(a.tables[0]);},
  a=>{a.sequences.pop();},
 ]){
  const changed=structuredClone(archive);mutate(changed);
  assert.throws(()=>verifyProtectedArchiveFingerprints(changed,fingerprints,expected));
 }
});

test("application source cohort binds exact source anchors and dump roots without approving ownership",()=>{
 const path="supabase/migrations/0001_example.sql";
 const bytes=Buffer.from("-- note\nCREATE FUNCTION example() RETURNS void AS $$ SELECT $$ LANGUAGE sql;\n");
 const blob=createHash("sha1").update("blob "+bytes.length+"\0").update(bytes).digest("hex");
 const sha256=createHash("sha256").update(bytes).digest("hex");
 const root={schema:"public",kind:"function",id:"example()",owner:"postgres",extension_name:"",
  acl_sha256:"1".repeat(64),definition_sha256:"2".repeat(64),security_definer:false,anon_execute:false,authenticated_execute:false};
 const historical={...root,definition_sha256:"3".repeat(64)};
 const row={...root,classification:"APP_OWNED_CANDIDATE",reviewerLane:"definition_or_structure_change",
  metadataFields:["definition_sha256"],lexicalSourceAnchors:[{file:path,blob,firstLine:2}],
  ownershipApproved:false,dependencyClosureApproved:false,retirementApproved:false};
 const args=[{objects:[root]},{rows:[row],counts:{reviewLanes:{definition_or_structure_change:1}}},
  {objects:[historical]},{migrations:[{path,blob,sha256,bytes:bytes.length}],candidateInputs:[]},
  "-- Name: example(); Type: FUNCTION; Schema: public; Owner: postgres\n"+bytes,()=>bytes];
 const result=verifyApplicationSourceCohort(...args);
 assert.deepEqual(result.counts,{newCandidate:0,definitionOnly:1,structureOnly:0});
 assert.equal(result.catalogRoots,1);assert.equal(result.sourceAnchors,1);
 assert.equal(result.ownershipApproved,false);
 for(const mutate of [
  a=>a[1].rows[0].lexicalSourceAnchors[0].firstLine=1,
  a=>a[1].rows[0].lexicalSourceAnchors[0].blob="4".repeat(40),
  a=>a[2].objects[0].anon_execute=true,
  a=>a[4]=a[4].replace("Owner: postgres","Owner: other"),
  a=>a[4]+="\n"+a[4],
  a=>a[5]=()=>Buffer.from("different"),
  a=>a[1].rows[0].ownershipApproved=true,
 ]){
  const copy=[...structuredClone(args.slice(0,5)),args[5]];
  mutate(copy);assert.throws(()=>verifyApplicationSourceCohort(...copy));
 }
});

test("requires archive-only dispositions only for the exact reviewed historical identities",()=>{
 for (const [kind,id,wanted] of [
  ["function","p6_assert_subscription_guard()","ARCHIVE_ONLY_TEST_HELPER_NEW_CANDIDATE"],
  ["function","p6_subscription_access_status(bigint, timestamp with time zone)","ARCHIVE_ONLY_TEST_HELPER_NEW_CANDIDATE"],
  ["relation","public.emergency_requests#r","ARCHIVE_ONLY_EMPTY_LEGACY_RELATION_NEW_CANDIDATE"],
  ["relation","public.sms_dispatch_queue_id_seq#S","ARCHIVE_ONLY_EMPTY_LEGACY_RELATION_NEW_CANDIDATE"],
  ["function","p6_subscription_access_status(bigint, text)","PRESERVE_HISTORICAL_UNTIL_CANONICAL_DECISION"],
 ]) {
  const [catalog,comparison,disposition]=fixture();
  const identity={kind,id};
  Object.assign(comparison.historicalOnly[0],identity);
  Object.assign(comparison.combinedFrontier.review[1],identity);
  Object.assign(disposition.rows[2],identity,{disposition:wanted});
  const review=verifyOwnershipBoundary(catalog,comparison,disposition,revision);
  assert.equal(review.retirementApproved,false);
  const bucket=wanted==="PRESERVE_HISTORICAL_UNTIL_CANONICAL_DECISION"?"canonicalDecisionRequired":"candidateOnlyArchiveExclusions";
  assert.deepEqual(review.historicalDispositionReview[bucket].map(x=>[x.id,x.disposition]),[[id,wanted]]);
  assert.equal(Object.values(review.historicalDispositionReview).flat().length,1);
  disposition.rows[2].disposition="DROP";
  assert.throws(()=>verifyOwnershipBoundary(catalog,comparison,disposition,revision),/historical disposition mismatch/);
 }
});

test("canonical review preserves archived bytes while identifying the two installed paths",()=>{
 const archived=["powerhub_create_invoice_share_link(bigint,bigint,bigint,bigint,text,text,timestamp with time zone,text)",
   "powerhub_mobile_touch_session(bigint,bigint,bigint,timestamp with time zone)"];
 const current=[archived[0].replace(",text)",")"),
   "powerhub_mobile_create_single_device_session(bigint,bigint,text,text,timestamp with time zone,timestamp with time zone)"];
 const historyReview={canonicalDecisionRequired:archived.map(id=>({schema:"public",kind:"function",id,
   disposition:"PRESERVE_HISTORICAL_UNTIL_CANONICAL_DECISION"}))};
 const definition="synthetic archived definition";
 const archive={functions:archived.map(id=>({proname:id.split("(")[0],args:id.split("(")[1].slice(0,-1),
   definition,digest:createHash("sha256").update(definition).digest("hex")}))};
 const catalog={objects:[{schema:"public",kind:"relation",id:"public.mobile_api_sessions#r"},
   ...current.map(id=>({schema:"public",kind:"function",id,definition_sha256:"a".repeat(64)}))]};
 const report=reviewCanonicalLegacyContracts(catalog,archive,historyReview);
 assert.deepEqual(report.contracts.map(r=>r.current),current);
 assert.equal(report.ownerDecisionApproved,false);
 assert.equal(report.hostedChangeAuthorized,false);
 assert.throws(()=>reviewCanonicalLegacyContracts({objects:[...catalog.objects,{schema:"public",kind:"function",id:archived[0]}]},archive,historyReview),/unexpectedly installed/);
 assert.throws(()=>reviewCanonicalLegacyContracts({objects:catalog.objects.slice(0,-1)},archive,historyReview),/missing or ambiguous current/);
 archive.functions[0].definition="substituted definition";
 assert.throws(()=>reviewCanonicalLegacyContracts(catalog,archive,historyReview),/digest mismatch/);
});

test("independent managed lexical check rejects omission and wrong root despite self-consistent counts", () => {
 const catalog={objects:[{schema:"public",kind:"function",id:"f()"},
  {schema:"public",kind:"relation",id:"public.jobs#r"}]};
 const dump='-- Name: f(); Type: FUNCTION; Schema: public; Owner: postgres\nSELECT auth.uid();\n'
  +'-- Name: jobs_fk; Type: FK CONSTRAINT; Schema: public; Owner: postgres\n'
  +'ALTER TABLE ONLY public.jobs ADD CONSTRAINT jobs_fk FOREIGN KEY (actor) REFERENCES auth.users(id);\n';
 const disposition={managedSections:[{name:"f()",type:"FUNCTION",schema:"public",managedSchemas:["auth"],root:"f()"},
  {name:"jobs_fk",type:"FK CONSTRAINT",schema:"public",managedSchemas:["auth"],root:"public.jobs#r"}],
  counts:{managedLexicalSections:2,managedLexicalRoots:2,unboundManagedSections:0}};
 assert.deepEqual(verifyManagedSourceSections(catalog,disposition,dump),
  {exactDumpSections:2,catalogRoots:2,dependencyClosureApproved:false});
 const omitted=structuredClone(disposition);
 omitted.managedSections.pop();
 omitted.counts.managedLexicalSections=omitted.counts.managedLexicalRoots=1;
 assert.throws(()=>verifyManagedSourceSections(catalog,omitted,dump),/differ from exact dump/);
 const moved=structuredClone(disposition);
 moved.managedSections[1].root="f()";
 assert.throws(()=>verifyManagedSourceSections(catalog,moved,dump),/differ from exact dump/);
 assert.throws(()=>verifyManagedSourceSections(catalog,disposition,dump.replace("ALTER TABLE ONLY public.jobs","ALTER TABLE ONLY public.absent")),
  /unbound exact-dump/);
});

test('partitions matched application frontier from exact catalog metadata',()=>{
 const d='a'.repeat(64),e='b'.repeat(64);
 const root=id=>({schema:'public',kind:'function',id,owner:'postgres',extension_name:'',acl_sha256:d,definition_sha256:d,security_definer:false,anon_execute:false,authenticated_execute:false});
 const a=root('a()'),b=root('b()'),c=root('c()');
 const old={objects:[a,b,c]},catalog={objects:[{...a,definition_sha256:e},{...b,acl_sha256:e},c]};
 const rev=(r,metadataFields,reviewerLane,frontier='changed')=>({...r,frontier,metadataFields,reviewerLane,classification:'APP_OWNED_CANDIDATE'});
 const disposition={rows:[rev(a,['definition_sha256'],'definition_or_structure_change'),rev(b,['acl_sha256'],'privilege_or_owner_change'),rev(c,[],'incoming_digest_only')]};
 assert.deepEqual(verifyApplicationOwnershipMetadata(catalog,disposition,old).counts,{matchedApplicationFrontier:3,noObservedOwnerNameOrAccessChange:2,observedOwnerNameOrAccessChange:1,candidateOnlyApplication:0});
 for(const mutate of [x=>x.rows[1].metadataFields=[],x=>x.rows[1].reviewerLane='definition_or_structure_change',x=>x.rows[1].frontier=null]){
  const bad=structuredClone(disposition);mutate(bad);assert.throws(()=>verifyApplicationOwnershipMetadata(catalog,bad,old));
 }
});

test('new application risk identifies privileged roots and rejects incomplete custody',()=>{
 const id='a()',h='a'.repeat(64),root={schema:'public',kind:'function',id,owner:'postgres',extension_name:'',acl_grants:[['postgres','postgres','EXECUTE',false],['postgres','service_role','EXECUTE',false]],security_definer:true,anon_execute:false,authenticated_execute:false};
 const edge={identity:id,kind:'function',incoming_edges:0,outgoing_edges:2,managed_incoming:0,managed_outgoing:0,unidentified_incoming:0,unidentified_outgoing:0,incoming_sha256:h,outgoing_sha256:h};
 const catalog={objects:[root],archivedAlgorithmRootDependencies:[edge]},old={objects:[]};
 const disposition={counts:{reviewLanes:{new_candidate:1}},rows:[{schema:root.schema,kind:root.kind,id,classification:'APP_OWNED_CANDIDATE',frontier:'candidate_only',reviewerLane:'new_candidate',ownershipApproved:false,dependencyClosureApproved:false,retirementApproved:false}]};
 const summary=verifyNewApplicationRisk(catalog,disposition,old);
 assert.deepEqual(summary.counts,{serviceDefiner:1});
 assert.equal(summary.ownershipApproved,false);assert.equal(summary.callableBodiesClosed,false);
 for(const mutate of [x=>x.objects[0].acl_grants[0][3]=true,x=>delete x.archivedAlgorithmRootDependencies[0].incoming_edges,x=>x.archivedAlgorithmRootDependencies[0].unidentified_outgoing=1]){const bad=structuredClone(catalog);mutate(bad);assert.throws(()=>verifyNewApplicationRisk(bad,disposition,old));}
});

import {verifySmsSequenceAclChange,sequenceIdentity} from './pr359-cba-a5-sequence-acl.mjs';
test('sequence ACL witness rejects missing correlated adjacency fields',()=>{
 const archive=JSON.parse(readFileSync(new URL('../docs/security/pr359-r4-staging-live-ownership-fingerprints-20261123.json',import.meta.url))); const edges=JSON.parse(readFileSync(new URL('../docs/security/pr359-r4-staging-root-dependency-digests-20261123.json',import.meta.url)));
 const old=archive.objects.find(x=>x.id===sequenceIdentity),edge=edges.entries.find(x=>x.identity===sequenceIdentity);
 const current={...old,acl_sha256:'b2138e067f3ff44ab148e4c645279cad16fe0e651c01548a8108dd81d936c819',catalog_structure_sha256:'21cee1eb0749ef5b60fcac63387655cd92316cf1fd7fb6289f031e38297e104b',acl_grants:['postgres','service_role'].flatMap(role=>['SELECT','UPDATE','USAGE'].map(privilege=>['postgres',role,privilege,false]))};
 assert.equal(verifySmsSequenceAclChange(old,current,edge,edge).ownerUnchanged,true);
 for(const field of ['incoming_edges','incoming_sha256','kind']){const bad={...edge};delete bad[field];assert.throws(()=>verifySmsSequenceAclChange(old,current,bad,bad));}
});
