// A5 non-destructive disposition of every identity in a verified candidate package.
// Catalog dependency summaries omit references inside routine bodies and some
// dependent DDL. Lexical evidence is deliberately not a complete dependency graph.
import assert from "node:assert/strict";
import {readFileSync,writeFileSync} from "node:fs";
import {join} from "node:path";
import {createHash} from "node:crypto";

import {sequenceIdentity,verifySmsSequenceAclChange} from "./pr359-cba-a5-sequence-acl.mjs";
import {verifyIncomingRelationEdgePayloads} from "./pr359-cba-delta-source-review.mjs";

const [directory,output]=process.argv.slice(2);
assert.ok(directory&&output&&process.argv.length===4,"usage: node pr359-cba-a5-disposition.mjs <package-directory> <new-json>");
const required=["application-schema.sql","candidate-catalog.json","candidate-identity-comparison.json","manifest.txt","public-schema.sql","source-inventory.json","reference-seed-candidate.json"].sort();
const hashes=new Map();
for(const line of readFileSync(join(directory,"SHA256SUMS"),"utf8").trim().split(/\r?\n/)){
 const m=/^([a-f0-9]{64}) [ *]([a-z-]+\.(?:sql|json|txt))$/.exec(line);
 assert.ok(m,"invalid manifest hash entry");assert.ok(!hashes.has(m[2]),"duplicate hash entry");
 hashes.set(m[2],m[1]);
}
assert.deepEqual([...hashes.keys()].sort(),required);
for(const [name,digest] of hashes)assert.equal(createHash("sha256").update(readFileSync(join(directory,name))).digest("hex"),digest,"package hash mismatch: "+name);
const load=name=>JSON.parse(readFileSync(join(directory,name),"utf8"));
const catalog=load("candidate-catalog.json"),comparison=load("candidate-identity-comparison.json"),inventory=load("source-inventory.json");
assert.match(comparison.revision,/^[a-f0-9]{40}$/);
assert.ok(readFileSync(join(directory,"manifest.txt"),"utf8").split(/\r?\n/).includes("commit="+comparison.revision));
assert.equal(comparison.releaseAuthorized,false);assert.equal(comparison.ownershipApproved,false);
// Bind the classifier and its package builder to the exact source inventory
// shipped alongside the catalog. A matching artifact digest alone does not
// establish that the executing classifier is the inventoried revision.
assert.equal(inventory.format,"powerhub-cba-source-inventory-v2");
assert.equal(inventory.revision,comparison.revision,"source inventory revision differs");
assert.equal(inventory.candidateOnly,true);
assert.equal(inventory.releaseAuthorized,false);
assert.equal(inventory.counts.candidateInputs,inventory.candidateInputs.length);
const inputPaths=new Set(inventory.candidateInputs.map(e=>e.path));
assert.equal(inputPaths.size,inventory.candidateInputs.length,"duplicate candidate input");
const archivedFingerprintsPath="docs/security/pr359-r4-staging-live-ownership-fingerprints-20261123.json";
const archivedAdjacencyPath="docs/security/pr359-r4-staging-root-dependency-digests-20261123.json";
for(const path of [archivedAdjacencyPath,archivedFingerprintsPath,"scripts/pr359-cba-a5-sequence-acl.mjs","docs/security/pr359-cba-staging-incoming-symbolic-20261217.json","docs/security/pr359-cba-staging-toast-identities-20261217.json","scripts/pr359-cba-delta-source-review.mjs","scripts/pr359-cba-candidate-catalog.sql","scripts/pr359-cba-source-package.mjs","scripts/pr359-cba-a5-disposition.mjs","docs/security/pr359-cba-historical-live-source-archive-20261216.json"]){
 const entry=inventory.candidateInputs.find(e=>e.path===path);
 assert.ok(entry,"missing inventoried classifier input: "+path);
 const bytes=readFileSync(path);
 assert.equal(entry.bytes,bytes.length,"classifier input size differs: "+path);
 assert.equal(entry.sha256,createHash("sha256").update(bytes).digest("hex"),"classifier input digest differs: "+path);
}
const key=o=>JSON.stringify([o.schema,o.kind,o.id]);
function index(rows){const m=new Map();for(const row of rows){const k=key(row);assert.ok(!m.has(k),"duplicate identity");m.set(k,row);}return m;}
const roots=index(catalog.objects),frontier=index(comparison.combinedFrontier.review);
const sources=index(comparison.combinedSourceReview.review),owners=index(comparison.combinedOwnershipObservations.entries);
assert.equal(roots.size,comparison.counts.candidate);assert.equal(frontier.size,comparison.combinedFrontier.counts.total);
assert.deepEqual([...sources.keys()].sort(),[...frontier.keys()].sort());
assert.deepEqual([...owners.keys()].sort(),[...frontier.keys()].sort());
const absent=index(comparison.historicalOnly);
assert.equal(absent.size,comparison.counts.historicalOnly);
for(const [k,row] of frontier)assert.equal(roots.has(k),row.category!=="historical_only");
const historicalGroups=new Map();
for(const group of comparison.historicalDisposition.decisions){
 assert.equal(group.retirementApproved,false);
 for(const id of group.identities){assert.ok(!historicalGroups.has(id),"duplicate historical disposition");historicalGroups.set(id,group.group);}
}
assert.deepEqual([...historicalGroups.keys()].sort(),[...absent.values()].map(o=>o.id).sort(),"historical disposition must cover exactly the protected absent identities");
// Independently bind the grouped managed edges to the raw root summaries,
// rather than relying on a previously generated comparison report alone.
const managedSchemas=new Set(["auth","storage","realtime","vault","extensions","cron","net","supabase_migrations","supabase_functions"]);
const rootIds=new Set([...roots.values()].map(o=>o.id));
assert.equal(rootIds.size,roots.size,"ambiguous root identity");
const summaryById=new Map();
for(const row of catalog.archivedAlgorithmRootDependencies){
 assert.ok(rootIds.has(row.identity)&&!summaryById.has(row.identity),"unknown or duplicate dependency summary");
 summaryById.set(row.identity,row);
}
assert.equal(summaryById.size,roots.size,"incomplete dependency summaries");
const directByRoot=new Map(),directKeys=new Set(),directTotals=new Map();
assert.ok(Array.isArray(catalog.managedRootDependencyEdges));
for(const row of catalog.managedRootDependencyEdges){
 assert.ok(rootIds.has(row.identity),"unknown managed root");
 assert.ok(["incoming","outgoing"].includes(row.direction)&&managedSchemas.has(row.peerSchema));
 assert.equal(row.peer.peer_schema,row.peerSchema);
 assert.ok(Number.isSafeInteger(row.multiplicity)&&row.multiplicity>0);
 const group=JSON.stringify([row.identity,row.direction,row.peerSchema,row.peer]);
 assert.ok(!directKeys.has(group),"duplicate managed root edge group");
 directKeys.add(group);
 const countKey=JSON.stringify([row.identity,row.direction]);
 directTotals.set(countKey,(directTotals.get(countKey)??0)+row.multiplicity);
 const list=directByRoot.get(row.identity)??[];
 list.push(row);directByRoot.set(row.identity,list);
}
for(const [id,row] of summaryById){
 assert.equal(directTotals.get(JSON.stringify([id,"incoming"]))??0,row.managed_incoming,"incoming managed edge mismatch: "+id);
 assert.equal(directTotals.get(JSON.stringify([id,"outgoing"]))??0,row.managed_outgoing,"outgoing managed edge mismatch: "+id);
}
assert.equal(comparison.managedDependencyReview.dependencyClosureApproved,false);
assert.deepEqual(comparison.managedDependencyReview.entries.map(({inHistoricalFrontier,disposition,dependencyClosureApproved,...row})=>{
 assert.equal(dependencyClosureApproved,false);
 return row;
}),catalog.managedRootDependencyEdges,"managed dependency evidence differs from comparison");
const sql=readFileSync(join(directory,"application-schema.sql"),"utf8");
const headings=[...sql.matchAll(/^-- Name: (.*); Type: (.*); Schema: (.*); Owner: (.*)$/gm)];
assert.ok(headings.length>0,"missing dump headings");
const managedPattern=/(?<![\w$])"?\b(auth|storage|realtime|vault|extensions|cron|net|supabase_migrations|supabase_functions)"?\s*\./gi;
const rootHits=new Map(),unbound=[],sections=[];
for(let i=0;i<headings.length;i++){
 const h=headings[i],body=sql.slice(h.index+h[0].length,headings[i+1]?.index??sql.length);
 const schemas=[...new Set([...body.matchAll(managedPattern)].map(m=>m[1].toLowerCase()))].sort();
 if(!schemas.length)continue;
 const [,name,type,schema]=h;
 let root=null;
 if(type==="FUNCTION")root={schema,kind:"function",id:(schema==="public"?"":schema+".")+name.replace(/,\s*/g,",")};
 else if(["FK CONSTRAINT","CONSTRAINT","POLICY","TRIGGER","INDEX"].includes(type)){
  const relation=/(?:ALTER TABLE(?: ONLY)?|\bON(?: ONLY)?)\s+([a-z_][a-z0-9_]*)\.([a-z_][a-z0-9_]*)\b/i.exec(body);
  if(relation){const matches=catalog.objects.filter(o=>o.kind==="relation"&&o.schema===relation[1]&&o.id.startsWith(relation[1]+"."+relation[2]+"#"));if(matches.length===1)root=matches[0];}
 }
 const k=root?key(root):null;
 const section={name,type,schema,managedSchemas:schemas,root:k&&roots.has(k)?roots.get(k).id:null};
 sections.push(section);
 if(!section.root){unbound.push(section);continue;}
 const hits=rootHits.get(k)??[];hits.push(section);rootHits.set(k,hits);
}
const childEdges=catalog.managedChildDependencyEdges;
assert.ok(Array.isArray(childEdges)&&childEdges.length>0,"managed child dependencies missing");
const childrenByRoot=new Map(),childKeys=new Set();
const relationIds=new Set(catalog.objects.filter(o=>o.kind==="relation").map(o=>o.id));
for(const row of childEdges){
 assert.ok(relationIds.has(row.identity),"unknown managed child root");
 assert.ok(Number.isSafeInteger(row.multiplicity)&&row.multiplicity>0);
 assert.ok(["auth","storage","realtime","vault","extensions","cron","net","supabase_migrations","supabase_functions"].includes(row.edge.peerSchema));
 assert.ok(row.edge.childIdentity&&row.edge.peerIdentity);
 const childKey=JSON.stringify([row.identity,row.edge]);
 assert.ok(!childKeys.has(childKey),"duplicate child dependency group");
 childKeys.add(childKey);
 const list=childrenByRoot.get(row.identity)??[];
 list.push(row);childrenByRoot.set(row.identity,list);
}
// Staging metadata is an inert, exact-source archive, not installable DDL.
const historicalArchive=JSON.parse(readFileSync("docs/security/pr359-cba-historical-live-source-archive-20261216.json","utf8"));
assert.equal(historicalArchive.format,"powerhub-cba-historical-live-source-archive-v1");
assert.equal(historicalArchive.mode,"READ_ONLY_METADATA_ARCHIVE_NOT_EXECUTABLE_MIGRATION");
assert.equal(historicalArchive.environment,"powerhub-staging-dr");
assert.equal(historicalArchive.retirementApproved,false);
assert.equal(historicalArchive.releaseAuthorized,false);
assert.equal(historicalArchive.ownershipApproved,false);
assert.deepEqual(historicalArchive.destructiveAllowlist,[]);
const archiveIdentities=new Set();
for(const fn of historicalArchive.functions){
 assert.equal(fn.owner,"postgres");
 assert.equal(createHash("sha256").update(fn.definition,"utf8").digest("hex"),fn.digest,"archived function body digest mismatch");
 assert.match(fn.definition,/^CREATE OR REPLACE FUNCTION public\./);
 archiveIdentities.add(fn.proname+"("+fn.args.replace(/,\s+/g,",")+")");
}
for(const t of historicalArchive.tables){
 assert.equal(t.relrowsecurity,true);assert.equal(t.owner,"postgres");
 assert.ok(t.columns.some(c=>c.name==="id"&&c.identity==="d"));
 assert.equal(t.indexes.length,1);
 const count=historicalArchive.row_counts.filter(r=>r.relation===t.relname);
 assert.equal(count.length,1);assert.equal(Number(count[0].rows),0);
 archiveIdentities.add("public."+t.relname+"#r");
}
for(const seq of historicalArchive.sequences){
 assert.equal(seq.owner,"postgres");assert.equal(seq.seqmax,"9223372036854775807");
 assert.equal(seq.owned_by,"column id of table "+seq.relname.replace(/_id_seq$/,""));
 archiveIdentities.add("public."+seq.relname+"#S");
}
const historicalIds=[...absent.values()].map(o=>o.id.replace(/,\s+/g,",")).sort();
assert.deepEqual([...archiveIdentities].sort(),historicalIds,"archive does not cover current historical frontier");
const liveDependencies=historicalArchive.dependency_observation;
assert.equal(liveDependencies.dependencyClosureApproved,false);
const observedIds=liveDependencies.direct_root_edges.map(r=>{
 const id=r.identity.replace(/,\s+/g,",");
 return id.includes("(")?id:"public."+id+(id.endsWith("_id_seq")?"#S":"#r");
});
assert.deepEqual(observedIds.sort(),historicalIds,"missing live dependency root");
const historicalEdges=liveDependencies.direct_root_edges.flatMap(r=>r.direct_edges);
assert.ok(historicalEdges.length>0);
for(const e of historicalEdges){
 assert.ok(["incoming","outgoing"].includes(e.direction));
 assert.ok(typeof e.peer==="string"&&e.peer.length>0);
 assert.ok(Number.isSafeInteger(e.multiplicity)&&e.multiplicity>0);
}
const bodyNames=new Set(liveDependencies.routine_body_mentions.map(r=>r.name));
assert.deepEqual([...bodyNames].sort(),[...new Set([...historicalArchive.functions.map(f=>f.proname),...historicalArchive.tables.map(t=>t.relname)])].sort());
console.log("PR359_CBA_HISTORICAL_LIVE_DEPENDENCY_EVIDENCE_PASS roots="+observedIds.length+" edgeGroups="+historicalEdges.length+"; no external closure or retirement approval");
 // Explicitly distinguish exclusion from a NEW clean candidate from deleting
 // an object on a hosted database. The latter remains prohibited.
 const nonhistoricalRefs=new Map(liveDependencies.nonhistorical_database_references.map(r=>[r.name,r.references]));
 assert.deepEqual([...nonhistoricalRefs.keys()].sort(),[...bodyNames].sort());
 const shareName="powerhub_create_invoice_share_link";
 const callSites=liveDependencies.invoice_share_caller_source;
 assert.equal(callSites.length,3);
 assert.deepEqual(callSites.map(c=>c.name).sort(),["powerhub_enqueue_invoice_sms","powerhub_queue_payment_sms","powerhub_queue_selected_invoice_sms"]);
 // Count only commas at the top argument level; nested digest/encode/left
 // calls and SQL string literals are not additional arguments.
 function shareArity(call){
  const prefix="public.powerhub_create_invoice_share_link(";
  assert.ok(call.startsWith(prefix));
  let depth=1,quoted=false,arity=1,closed=false;
  for(let i=prefix.length;i<call.length;i++){
   const c=call[i];
   if(c==="'"){if(quoted&&call[i+1]==="'"){i++;continue;}quoted=!quoted;continue;}
   if(quoted)continue;
   if(c==="(")depth++;
   if(c===")"&&--depth===0){assert.match(call.slice(i+1),/^\s*;\s*$/);closed=true;break;}
   if(c===","&&depth===1)arity++;
  }
  assert.ok(closed&&!quoted);return arity;
 }
 for(const c of callSites){
  assert.match(c.digest,/^[a-f0-9]{64}$/);
  assert.equal(shareArity(c.call),7,"historical caller requires overload review");
 }
 assert.deepEqual(nonhistoricalRefs.get(shareName).map(r=>r.identity.split("(")[0]).sort(),callSites.map(c=>c.name).sort());
 const proposedCleanExclusions=new Map();
 for(const t of historicalArchive.tables){
  assert.equal(t.policies,0);assert.equal(t.triggers,0);
  assert.deepEqual(nonhistoricalRefs.get(t.relname),[]);
  assert.deepEqual(liveDependencies.routine_body_mentions.find(r=>r.name===t.relname).routine_body_mentions,[]);
  for(const id of ["public."+t.relname+"#r","public."+t.relname+"_id_seq#S"]){
   const observation=[...sources.values()].find(r=>r.id===id);
   assert.ok(observation);
   assert.ok(!observation.references.some(r=>r.category==="runtime_source"),"tracked runtime reference to legacy table or sequence");
   proposedCleanExclusions.set(id,"ARCHIVE_ONLY_EMPTY_LEGACY_RELATION_NEW_CANDIDATE");
  }
 }
 for(const fn of historicalArchive.functions.filter(f=>f.proname.startsWith("p6_"))){
  const id=fn.proname+"("+fn.args.replace(/,\s+/g,",")+")";
  assert.deepEqual(nonhistoricalRefs.get(fn.proname),[]);
  const observation=[...sources.values()].find(r=>r.id.replace(/,\s+/g,",")===id);
  assert.ok(observation&&!observation.references.some(r=>r.category==="runtime_source"));
  proposedCleanExclusions.set(id,"ARCHIVE_ONLY_TEST_HELPER_NEW_CANDIDATE");
 }
 assert.equal(proposedCleanExclusions.size,8);
 // Engineering decision for composition of the NEW empty baseline, not
 // retirement of live objects or approval of global dependency closure.
 // Pin the exact reviewed set so a change in classification cannot silently
 // admit a ninth object or exchange one historical identity for another.
 const cleanBuildExcluded=[
  "p6_assert_subscription_guard()",
  "p6_subscription_access_status(bigint,timestamp with time zone)",
  "public.emergency_requests#r","public.emergency_requests_id_seq#S",
  "public.sms_dispatch_queue#r","public.sms_dispatch_queue_id_seq#S",
  "public.tweet_sms_report_snapshots#r","public.tweet_sms_report_snapshots_id_seq#S",
 ].sort();
 assert.deepEqual([...proposedCleanExclusions.keys()].sort(),cleanBuildExcluded);
 const share7="powerhub_create_invoice_share_link(bigint,bigint,bigint,bigint,text,text,timestamp with time zone)";
 const share8=share7.slice(0,-1)+",text)";
 const normalizeId=id=>id.replace(/,\s+/g,",").replace(/\btimestamptz\b/g,"timestamp with time zone");
 assert.ok([...roots.values()].some(o=>o.kind==="function"&&normalizeId(o.id)===share7),
  "current seven-argument share contract is missing");
 assert.ok(![...roots.values()].some(o=>o.kind==="function"&&normalizeId(o.id)===share8),
  "historical share overload was unexpectedly installed");
 assert.ok(historicalIds.some(id=>normalizeId(id)===share8),
  "historical share overload is not archived");
 const cleanCandidateBuildDecision={
  scope:"new empty candidate composition only",
  excludedIdentities:cleanBuildExcluded,
  invoiceShare:{selectedContract:share7,archivedCompatibilityContract:share8,
   compatibilityTrialInstalled:false,externalCallerClosureApproved:false},
  mobileSession:{historicalContract:"powerhub_mobile_touch_session(bigint,bigint,bigint,timestamp with time zone)",decision:"HOLD_PENDING_RUNTIME_CONCURRENCY_PROOF"},
  hostedDeletionAuthorized:false,ownershipApproved:false,releaseAuthorized:false
 };
 console.log("PR359_CBA_CLEAN_BUILD_DECISION_BOUNDARY_PASS; eight archive-only identities; seven-argument share contract retained; mobile proof pending");

 console.log("PR359_CBA_CLEAN_CANDIDATE_EXCLUSION_PROPOSAL identities=8; three seven-argument callers; no hosted deletion or release authorization");


const rows=[];
for(const [k,o] of roots){
 const delta=frontier.get(k),refs=rootHits.get(k)??[];
 const direct=directByRoot.get(o.id)??[];
 const children=childrenByRoot.get(o.id)??[];
 const managed=!!o.extension_name||refs.length>0||direct.length>0||children.length>0;
 rows.push({schema:o.schema,kind:o.kind,id:o.id,owner:o.owner,extension:o.extension_name,
  classification:o.extension_name?"MANAGED_OWNED_PROTECTED":managed?"SHARED_DEPENDENCY_CANDIDATE":"APP_OWNED_CANDIDATE",
  disposition:delta?"RETAIN_CANDIDATE_REVIEW_DELTA":"RETAIN_CANDIDATE_NO_OBSERVED_DELTA",
  frontier:delta?.category??null,metadataFields:delta?.metadataFields??[],dependencyFields:delta?.dependencyFields??[],
  managedSourceSections:refs,managedCatalogEdgeGroups:direct.length,
  managedCatalogDependencyEdges:direct,
  managedChildDependencyEdges:children,
  provenanceObserved:delta?sources.get(k).references.some(r=>["migration","candidate_sql"].includes(r.category)):null,
  ownershipApproved:false,dependencyClosureApproved:false,retirementApproved:false});
}
for(const [k,o] of absent){
 assert.ok(!roots.has(k));assert.ok(frontier.has(k));
 rows.push({schema:o.schema,kind:o.kind,id:o.id,classification:"HISTORICAL_PROTECTED",
  disposition:proposedCleanExclusions.get(o.id.replace(/,\s+/g,","))??"PRESERVE_HISTORICAL_UNTIL_CANONICAL_DECISION",frontier:"historical_only",
  historicalGroup:historicalGroups.get(o.id)??null,stagingSourceArchived:true,ownershipApproved:false,dependencyClosureApproved:false,retirementApproved:false});
}
assert.equal(index(rows).size,roots.size+absent.size);
assert.equal(rows.filter(r=>r.frontier!==null).length,frontier.size);
// Prioritize the review without treating equal edge counts as equivalence.
const archivedAdjacency=JSON.parse(readFileSync(archivedAdjacencyPath,"utf8"));
assert.equal(archivedAdjacency.format,"PR359_R4_STAGING_ROOT_DEPENDENCY_DIGESTS_V1");
assert.equal(archivedAdjacency.application_ownership_approved,false);
assert.deepEqual(archivedAdjacency.destructive_allowlist,[]);
const archivedAdjacencyById=new Map(archivedAdjacency.entries.map(row=>[row.identity,row]));
assert.equal(archivedAdjacencyById.size,archivedAdjacency.entries.length);
const archivedFingerprints=JSON.parse(readFileSync(archivedFingerprintsPath,"utf8"));
const archivedSequence=archivedFingerprints.objects?.find(row=>row.id===sequenceIdentity);
assert.ok(archivedSequence,"missing archived SMS sequence fingerprint");
const sequenceAclReview=verifySmsSequenceAclChange(archivedSequence,
 roots.get(key({schema:"public",kind:"relation",id:sequenceIdentity})),
 archivedAdjacencyById.get(sequenceIdentity),summaryById.get(sequenceIdentity));
console.log("PR359_CBA_A5_SMS_SEQUENCE_ACL_ONLY_EXACT_PASS historical_browser_grants_removed=true owner_unchanged=true ownership_approved=false");
const candidateIncomingMembers=verifyIncomingRelationEdgePayloads(catalog.archivedAlgorithmRootDependencies,catalog.incomingRelationEdgePayloads);
const symbolicArchive=JSON.parse(readFileSync("docs/security/pr359-cba-staging-incoming-symbolic-20261217.json","utf8"));
assert.equal(symbolicArchive.format,"powerhub-cba-historical-incoming-symbolic-v1");
assert.equal(symbolicArchive.environment,"powerhub-staging-dr");
for(const flag of ["ownershipApproved","dependencyClosureApproved","releaseAuthorized"])assert.equal(symbolicArchive[flag],false);
const priorBytes=readFileSync(archivedAdjacencyPath);
assert.equal(createHash("sha1").update("blob "+priorBytes.length+"\0").update(priorBytes).digest("hex"),symbolicArchive.archived_root_digest_git_blob,"symbolic archive is not bound to historical git blob");
const symbolicById=new Map();
for(const entry of symbolicArchive.rows){
 const original=archivedAdjacencyById.get(entry.identity);
 assert.ok(original?.kind==="relation"&&!symbolicById.has(entry.identity),"invalid symbolic historical relation");
 assert.equal(entry.incoming_edges,original.incoming_edges,entry.identity);
 assert.equal(entry.incoming_sha256,original.incoming_sha256,entry.identity);
 assert.match(entry.symbolic_sha256,/^[a-f0-9]{64}$/);
 symbolicById.set(entry.identity,entry);
}
assert.equal(symbolicById.size,archivedAdjacency.entries.filter(r=>r.kind==="relation").length);
const symbolicFields=["peer_catalog","peer_type","peer_schema","peer_identity","dependency"];
const encodeSymbol=v=>{assert.ok(v===null||typeof v==="string");return v===null?"-":Buffer.from(v,"utf8").toString("hex");};
const symbolicDigest=members=>createHash("sha256").update(members.map(m=>symbolicFields.map(k=>encodeSymbol(m[k])).join("|")).sort().join("\n")).digest("hex");
const incomingSymbolicCounts={symbolicMultisetEqual:0,symbolicMultisetDifferent:0};
const toastArchive=JSON.parse(readFileSync("docs/security/pr359-cba-staging-toast-identities-20261217.json","utf8"));
assert.equal(toastArchive.format,"powerhub-cba-historical-toast-identities-v1");
assert.equal(toastArchive.environment,"powerhub-staging-dr");
assert.equal(toastArchive.archived_root_digest_git_blob,symbolicArchive.archived_root_digest_git_blob);
for(const flag of ["ownershipApproved","dependencyClosureApproved","releaseAuthorized"])assert.equal(toastArchive[flag],false);
const toastById=new Map();
for(const entry of toastArchive.rows){
 const original=archivedAdjacencyById.get(entry.identity);
 assert.ok(original?.kind==="relation"&&!toastById.has(entry.identity),"invalid archived TOAST relation");
 assert.equal(entry.incoming_edges,original.incoming_edges,entry.identity);
 assert.equal(entry.incoming_sha256,original.incoming_sha256,entry.identity);
 assert.match(entry.toast_identity,/^pg_toast\.pg_toast_\d+$/);
 toastById.set(entry.identity,entry);
}
const incomingRawById=new Map(catalog.incomingRelationEdgePayloads.map(e=>[e.identity,e.payload]));
const incomingToastCounts={exactHistoricalDigestReconstructed:0,unresolved:0,edgesReconstructed:0};
function reviewToastIdentity(id,members,historicalDigest){
 const historical=toastById.get(id),raw=incomingRawById.get(id);
 const toast=members.filter(m=>m.peer_type==="toast table");
 if(!historical||!raw||toast.length!==1)return {exactHistoricalDigestReconstructed:false};
 const member=toast[0];
 if(member.peer_catalog!=="pg_class"||member.peer_schema!=="pg_toast"||member.dependency!=="i"||member.peer_subid!==0||member.root_subid!==0||!/^pg_toast\.pg_toast_\d+$/.test(member.peer_identity))return {exactHistoricalDigestReconstructed:false};
 const lines=raw.split("\n");
 const matching=lines.map((line,index)=>({line,index})).filter(({line})=>JSON.parse(line).peer_type==="toast table");
 assert.equal(matching.length,1,id);
 const sourceToken='"peer_identity": '+JSON.stringify(member.peer_identity);
 const historicalToken='"peer_identity": '+JSON.stringify(historical.toast_identity);
 const {line,index}=matching[0];
 assert.equal(line.split(sourceToken).length,2,id);
 lines[index]=line.replace(sourceToken,historicalToken);
 const reconstructedDigest=createHash("sha256").update(lines.join("\n")).digest("hex");
 return {candidateToastIdentity:member.peer_identity,historicalToastIdentity:historical.toast_identity,reconstructedDigest,exactHistoricalDigestReconstructed:reconstructedDigest===historicalDigest};
}

// Exact reviewed FK changes, independently rechecked against the archived historical
// incoming digests. Never normalize arbitrary differences or approve retirement.
const reviewedFkPlan={
 "public.billing_adjustments#r": {
  "added": [
   "financial_deposit_application_corrections_cb_adjustment_id_fkey on public.financial_deposit_application_corrections_cba"
  ],
  "removed": []
 },
 "public.sites#r": {
  "added": [],
  "removed": [
   "emergency_requests_site_id_fkey on public.emergency_requests"
  ]
 },
 "public.subscriber_balance_ledger#r": {
  "added": [
   "financial_deposit_application_lot_re_restoration_ledger_id_fkey on public.financial_deposit_application_lot_restorations_cba",
   "financial_deposit_application_lot_restoratio_allocation_id_fkey on public.financial_deposit_application_lot_restorations_cba",
   "financial_deposit_application_lot_restorations__receipt_id_fkey on public.financial_deposit_application_lot_restorations_cba"
  ],
  "removed": []
 }
};
const incomingFkCounts={exactHistoricalDigestReconstructed:0,unresolved:0,addedForeignKeys:0,removedHistoricalForeignKeys:0,historicalEdgesReconstructed:0};
function reviewIncomingFk(id,old,current){
 const plan=reviewedFkPlan[id],historical=toastById.get(id),raw=incomingRawById.get(id);
 if(!plan||!historical||!raw)return {exactHistoricalDigestReconstructed:false};
 const lines=raw.split("\n");
 assert.equal(lines.length,current.incoming_edges,id);
 assert.equal(createHash("sha256").update(raw).digest("hex"),current.incoming_sha256,id);
 const toast=lines.filter(l=>JSON.parse(l).peer_type==="toast table");
 assert.equal(toast.length,1,id);
 const m=JSON.parse(toast[0]);
 assert.deepEqual({...m,peer_identity:"<toast>"},{peer_type:"toast table",dependency:"i",peer_subid:0,root_subid:0,peer_schema:"pg_toast",peer_catalog:"pg_class",peer_identity:"<toast>"});
 assert.match(m.peer_identity,/^pg_toast\.pg_toast_\d+$/);
 const fkLine=peer_identity=>'{"peer_type": "table constraint", "dependency": "n", "peer_subid": 0, "root_subid": 1, "peer_schema": "public", "peer_catalog": "pg_constraint", "peer_identity": '+JSON.stringify(peer_identity)+'}';
 let adjusted=lines.map(l=>l===toast[0]?l.replace(JSON.stringify(m.peer_identity),JSON.stringify(historical.toast_identity)):l);
 for(const name of plan.added){
  const matches=adjusted.filter(l=>JSON.parse(l).peer_identity===name);
  assert.equal(matches.length,1,id+" "+name);assert.deepEqual(JSON.parse(matches[0]),JSON.parse(fkLine(name)));
  adjusted=adjusted.filter(l=>l!==matches[0]);
 }
 for(const name of plan.removed){
  assert.ok(!adjusted.some(l=>JSON.parse(l).peer_identity===name));
  adjusted.push(fkLine(name));
 }
 const reconstructedDigest=createHash("sha256").update(adjusted.sort().join("\n")).digest("hex");
 const exactHistoricalDigestReconstructed=adjusted.length===old.incoming_edges&&reconstructedDigest===old.incoming_sha256;
 return {exactHistoricalDigestReconstructed,reconstructedDigest,addedForeignKeys:plan.added,removedHistoricalForeignKeys:plan.removed,historicalEdges:adjusted.length,retirementApproved:false};
}
const reviewLanes={};
const newCandidateSecurity={functions:0,relations:0,unprivilegedFunctionExecute:0,unprivilegedRelationGrants:0,relationsWithoutRls:0};
for(const row of rows.filter(r=>r.frontier!==null)){
 const source=sources.get(key(row));
 const old=archivedAdjacencyById.get(row.id), current=summaryById.get(row.id);
 let lane;
 if(row.frontier==="historical_only"){
  assert.ok(old&&!current);lane="historical_contract";
 }else if(row.classification!=="APP_OWNED_CANDIDATE"){
  lane="managed_dependencies";
 }else if(row.frontier==="candidate_only"){
  assert.ok(current&&!old);lane="new_candidate";
  const root=roots.get(key(row));
  assert.ok(root&&Array.isArray(root.acl_grants),"missing new candidate ACL: "+row.id);
  const unprivileged=root.acl_grants.filter(g=>["PUBLIC","anon","authenticated"].includes(g[1]));
  if(root.kind==="function"){
   newCandidateSecurity.functions++;
   assert.equal(typeof root.anon_execute,"boolean");assert.equal(typeof root.authenticated_execute,"boolean");
   if(root.anon_execute||root.authenticated_execute||unprivileged.some(g=>g[2]==="EXECUTE"))newCandidateSecurity.unprivilegedFunctionExecute++;
   assert.ok(!root.anon_execute&&!root.authenticated_execute&&!unprivileged.some(g=>g[2]==="EXECUTE"),"unexpected browser EXECUTE on new candidate: "+row.id);
  }else{
   assert.equal(root.kind,"relation");newCandidateSecurity.relations++;
   if(unprivileged.length)newCandidateSecurity.unprivilegedRelationGrants++;
   if(root.relkind==="r"&&!root.rls)newCandidateSecurity.relationsWithoutRls++;
   assert.deepEqual(unprivileged,[],"unexpected browser relation grants: "+row.id);
   if(root.relkind==="r")assert.equal(root.rls,true,"new candidate lacks RLS: "+row.id);
  }
 }else if(row.metadataFields.some(f=>/acl|rls|owner|extension|security_definer|execute/.test(f))){
  lane="privilege_or_owner_change";
 }else if(row.metadataFields.length){
  lane="definition_or_structure_change";
 }else if(row.kind==="relation"&&row.dependencyFields.join(",")==="incoming_sha256"){
  assert.ok(old&&current,"missing archived/current incoming dependency evidence");
  assert.equal(old.kind,current.kind);assert.equal(old.kind,"relation");
  const adjacencyCounts=["incoming_edges","outgoing_edges","managed_incoming","managed_outgoing","unidentified_incoming","unidentified_outgoing"];
  for(const count of adjacencyCounts)assert.equal(old[count],current[count],row.id+": "+count);
  assert.equal(old.outgoing_sha256,current.outgoing_sha256,row.id);
  assert.notEqual(old.incoming_sha256,current.incoming_sha256,row.id);
  for(const edge of [old,current])assert.match(edge.incoming_sha256,/^[a-f0-9]{64}$/);
  row.incomingDependencyReview={historicalDigest:old.incoming_sha256,candidateDigest:current.incoming_sha256,
   edgeCount:current.incoming_edges,candidateMembers:candidateIncomingMembers.get(row.id),
   historicalMembersAvailable:false,
   historicalSymbolicDigest:symbolicById.get(row.id).symbolic_sha256,
   candidateSymbolicDigest:symbolicDigest(candidateIncomingMembers.get(row.id)),
   symbolicMultisetEqual:symbolicById.get(row.id).symbolic_sha256===symbolicDigest(candidateIncomingMembers.get(row.id)),
   nextEvidence:"COMPARE_EXACT_COLUMN_AND_SUBOBJECT_IDENTITIES; SYMBOLIC_EQUALITY_IS_NOT_CLOSURE"};
  incomingSymbolicCounts[row.incomingDependencyReview.symbolicMultisetEqual?"symbolicMultisetEqual":"symbolicMultisetDifferent"]++;
   const toastReview=reviewToastIdentity(row.id,candidateIncomingMembers.get(row.id),old.incoming_sha256);
   row.incomingDependencyReview.toastIdentityReview=toastReview;
   if(toastReview.exactHistoricalDigestReconstructed){
    incomingToastCounts.exactHistoricalDigestReconstructed++;
    incomingToastCounts.edgesReconstructed+=current.incoming_edges;
    row.incomingDependencyReview.nextEvidence="TOAST_IDENTITY_ONLY_EXACT_DIGEST_RECONSTRUCTED; OWNERSHIP_AND_EXECUTION_CLOSURE_SEPARATE";
   }else incomingToastCounts.unresolved++;
  lane="incoming_digest_only";
 }else{
  assert.ok(row.dependencyFields.length);lane="other_dependency_change";
  if(reviewedFkPlan[row.id]){
   assert.equal(row.kind,"relation");assert.ok(old&&current);
   assert.deepEqual([...row.dependencyFields].sort(),["incoming_edges","incoming_sha256"]);
   const evidence=reviewIncomingFk(row.id,old,current);
   row.reviewedIncomingForeignKeys=evidence;
   assert.equal(evidence.exactHistoricalDigestReconstructed,true,"reviewed FK reconstruction drift: "+row.id);
   incomingFkCounts.exactHistoricalDigestReconstructed++;
   incomingFkCounts.addedForeignKeys+=evidence.addedForeignKeys.length;
   incomingFkCounts.removedHistoricalForeignKeys+=evidence.removedHistoricalForeignKeys.length;
   incomingFkCounts.historicalEdgesReconstructed+=evidence.historicalEdges;
  }else incomingFkCounts.unresolved++;
 }
 const anchors=source.references.filter(r=>["migration","candidate_sql"].includes(r.category));
 if(row.frontier!=="historical_only")assert.equal(anchors.length>0,row.provenanceObserved,row.id);
 for(const anchor of anchors){
  assert.match(anchor.blob,/^[a-f0-9]{40}$/);
  assert.ok(Number.isSafeInteger(anchor.firstLine)&&anchor.firstLine>0);
 }
 if(["new_candidate","managed_dependencies","definition_or_structure_change","privilege_or_owner_change"].includes(lane)){
  assert.ok(anchors.length>0,"missing installed source anchor for "+lane+": "+row.id);
 }
 row.reviewerLane=lane;
 row.lexicalSourceAnchors=anchors.map(({file,blob,firstLine})=>({file,blob,firstLine}));
 reviewLanes[lane]=(reviewLanes[lane]??0)+1;
}
assert.equal(Object.values(reviewLanes).reduce((a,b)=>a+b,0),frontier.size);
assert.equal(incomingFkCounts.exactHistoricalDigestReconstructed,Object.keys(reviewedFkPlan).length);
console.log("PR359_CBA_A5_REVIEWED_FK_RECONSTRUCTION_PASS "+JSON.stringify(incomingFkCounts)+"; no retirement approval");
console.log("PR359_CBA_A5_INCOMING_MEMBER_CAPTURE_PASS candidateRelations="+candidateIncomingMembers.size+" targetedRelations="+(reviewLanes.incoming_digest_only??0)+" historicalMembersAvailable=false");
console.log("PR359_CBA_A5_NEW_CANDIDATE_SECURITY_PASS "+JSON.stringify(newCandidateSecurity)+"; no ownership approval");
console.log("PR359_CBA_A5_REVIEW_LANES "+JSON.stringify(reviewLanes)+"; no ownership or dependency closure");
const tally=items=>items.reduce((a,r)=>(a[r.classification]=(a[r.classification]??0)+1,a),{});
const result={format:"powerhub-cba-a5-disposition-v1",revision:comparison.revision,
 packageHashes:Object.fromEntries(hashes),counts:{total:rows.length,candidate:roots.size,historicalProtected:absent.size,
 frontier:frontier.size,reviewLanes,sequenceAclReview,incomingSymbolicCounts,incomingToastCounts,incomingFkCounts,newCandidateSecurity,classification:tally(rows),frontierClassification:tally(rows.filter(r=>r.frontier!==null)),
 managedLexicalSections:sections.length,managedLexicalRoots:rootHits.size,unboundManagedSections:unbound.length,
 managedRootDependencyGroups:directKeys.size,managedRootDependencyRoots:directByRoot.size,
 managedRootDependencyEdges:[...directTotals.values()].reduce((a,b)=>a+b,0),
 managedChildDependencyGroups:childEdges.length,managedChildDependencyRoots:childrenByRoot.size,
 historicalWithoutGroup:rows.filter(r=>r.classification==="HISTORICAL_PROTECTED"&&!r.historicalGroup).length},
 cleanCandidateExclusionProposal:{identities:[...proposedCleanExclusions.keys()].sort(),count:proposedCleanExclusions.size,scope:"new empty candidate only; retain hosted objects and archive; production/external callers unresolved",approved:false},
 cleanCandidateBuildDecision,
 historicalSourceArchive:{environment:historicalArchive.environment,observedDate:historicalArchive.observed_date,identities:archiveIdentities.size,emptyObservedTables:historicalArchive.row_counts.length,sourceArchiveOnly:true},
 managedSections:sections,unboundManagedSections:unbound,rows,destructiveAllowlist:[],
 ownershipApproved:false,appOwnedApproved:false,dependencyClosureApproved:false,releaseAuthorized:false,
 limitations:["lexical source references are not resolved execution dependencies","unqualified/dynamic calls and external managed jobs are not covered","historical absence is not retirement authorization","retention does not approve changed executable definitions or privileges"]};
writeFileSync(output,JSON.stringify(result,null,2)+"\n",{flag:"wx"});
console.log("PR359_CBA_A5_NONDESTRUCTIVE_DISPOSITION "+JSON.stringify(result.counts));
