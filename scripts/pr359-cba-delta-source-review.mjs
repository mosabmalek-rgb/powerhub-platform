// Bind every observed catalog difference to tracked source mentions.
// This is a review frontier, not a proof of call reachability or safe removal.
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {execFileSync} from "node:child_process";
const candidates=[
 "docs/security/pr359-cb-a-runtime-integration-draft-20261207.sql",
 "supabase/tests/fixtures/pr359_cba_composed_intent_candidate_20261209.sql",
 "supabase/tests/fixtures/pr359_cba_deposit_reconciliation_candidate_20261210.sql",
 "supabase/tests/fixtures/pr359_cba_deposit_posting_candidate_20261210.sql",
 "supabase/tests/fixtures/pr359_cba_field_reader_order_candidate_20261210.sql",
 "supabase/tests/fixtures/pr359_cba_mobile_reading_intent_candidate_20261216.sql",
 "supabase/tests/fixtures/pr359_cba_owner_main_site_attachment_candidate_20261210.sql",
 "supabase/tests/fixtures/pr359_cba_legacy_automation_cutover_candidate_20261213.sql",
 "supabase/tests/fixtures/pr359_cba_sms_receipt_claim_candidate_20261216.sql",
 // Installed by compose-local before the exact candidate catalog is captured.
 "supabase/tests/fixtures/pr359_cba_historical_acl_hardening_candidate_20261217.sql",
 "supabase/tests/fixtures/pr359_cba_settlement_guard_lock_candidate_20261218.sql",
 "supabase/tests/fixtures/pr359_cba_reading_cycle_lock_candidate_20261220.sql",
 "supabase/tests/fixtures/pr359_cba_exceptional_payment_candidate_20261220.sql",
 "supabase/tests/fixtures/pr359_cba_inventory_rank_candidate_20261220.sql",
 "supabase/tests/fixtures/pr359_cba_collector_lock_candidate_20261218.sql"
];
export function reviewEntries(historicalOnly,candidateOnly,entries){
 const all=[
  ...historicalOnly.map(o=>({...o,category:"historical_only",changedFields:[]})),
  ...candidateOnly.map(o=>({...o,category:"candidate_only",changedFields:[]})),
  ...entries.filter(o=>o.changedFields.length).map(o=>({...o,category:"changed"}))
 ];
 const keys=new Set();
 for(const o of all){
  assert.ok(["function","relation"].includes(o.kind));
  assert.ok(["public","private","powerhub_private"].includes(o.schema));
  const key=JSON.stringify([o.schema,o.kind,o.id]);
  assert.ok(!keys.has(key),"duplicate review identity");keys.add(key);
  const identity=o.kind==="function"?o.id.split("(")[0]:o.id.split("#")[0];
  const name=identity.split(".").at(-1);
  // Unrecognized quoted/nonstandard identifiers remain explicitly unresolved.
  o.name=/^[a-z_][a-z0-9_]*$/.test(name)?name:null;
 }
 return all;
}
export function referenceCategory(path){
 if(candidates.includes(path))return "candidate_sql";
 if(/^supabase\/migrations\/[^/]+\.sql$/.test(path))return "migration";
 if(/^(server|client|shared|supabase\/functions)\//.test(path)&&/\.(?:ts|tsx|js|jsx|mjs|cjs|sql)$/.test(path)&&
 !/(?:^|\/)(?:__tests__|tests|fixtures|__mocks__|test-utils)(?:\/|$)|\.(?:test|spec)\.[^.]+$/.test(path))return "runtime_source";
 return null;
}
export function scanReferences(file,blob,body,names){
 const category=referenceCategory(file);
 if(!category||names.length===0)return [];
 assert.match(blob,/^[a-f0-9]{40}$/);
 assert.ok(names.every(n=>/^[a-z_][a-z0-9_]*$/.test(n)));
 const re=new RegExp("(^|[^a-z0-9_$])("+names.join("|")+")(?=$|[^a-z0-9_$])","gi");
 const hits=new Map();
 for(const [index,line] of body.split(/\r?\n/).entries()){
  for(const name of new Set([...line.matchAll(re)].map(x=>x[2].toLowerCase()))){
   const row=hits.get(name)??{name,file,blob,category,firstLine:index+1,lineCount:0};
   row.lineCount++;hits.set(name,row);
  }
 }
 return [...hits.values()];
}
export function buildDeltaReview(revision,historicalOnly,candidateOnly,entries){
 assert.match(revision,/^[a-f0-9]{40}$/);
 const rows=reviewEntries(historicalOnly,candidateOnly,entries);
 const names=[...new Set(rows.map(x=>x.name).filter(Boolean))].sort();
 const git=(args)=>execFileSync("git",args,{encoding:"utf8",maxBuffer:64*1024*1024});
 const sources=new Map(names.map(n=>[n,[]]));
 if(names.length){
  const pattern="(^|[^a-zA-Z0-9_$])("+names.join("|")+")($|[^a-zA-Z0-9_$])";
  let output;
  try{
   output=git(["grep","--no-color","-I","-i","-l","-z","-E","-e",pattern,revision,"--","supabase/migrations","server","client","shared","supabase/functions",...candidates]);
  }catch(e){
   if(e.status!==1)throw e;
   output="";
  }
  for(const hit of output.split("\0").filter(Boolean).sort()){
   assert.ok(hit.startsWith(revision+":"));
   const path=hit.slice(revision.length+1);
   if(!referenceCategory(path))continue;
   const blob=git(["rev-parse",revision+":"+path]).trim();
   for(const {name,...reference} of scanReferences(path,blob,git(["cat-file","blob",blob]),names))sources.get(name).push(reference);
  }
 }
 const review=rows.map(o=>{
  const refs=sources.get(o.name)??[];
  return {...o,references:refs,disposition:"UNRESOLVED",ownershipApproved:false};
 });
 return {format:"powerhub-cba-delta-source-review-v1",scope:"Tracked exact-name lexical references only; overload, dynamic and external caller review unresolved",
  counts:{total:review.length,withReferences:review.filter(o=>o.references.length).length,withoutReferences:review.filter(o=>!o.references.length).length,
  runtimeMentioned:review.filter(o=>o.references.some(r=>r.category==="runtime_source")).length,
  historicalOnly:historicalOnly.length,candidateOnly:candidateOnly.length,changed:entries.filter(o=>o.changedFields.length).length},
  review,fullCallerClosureApproved:false,ownershipApproved:false,releaseAuthorized:false};
}

// Reconcile exact identities against the archived owner snapshot and the
// current candidate catalog. Lexical references and recorded direct edges
// are evidence, not proof of dynamic callers, historical retirement or
// authorization to delete/alter any object.
export function reconcileOwnershipObservations(review,historical,candidate){
 const key=o=>JSON.stringify([o.schema,o.kind,o.id]);
 const index=rows=>{
  const out=new Map();
  for(const o of rows){assert.ok(!out.has(key(o)),"duplicate catalog identity");out.set(key(o),o);}
  return out;
 };
 const before=index(historical),after=index(candidate);
 const seen=new Set();
 const counts={total:0,retainedOwnerAndExtension:0,retainedOwnerOrExtensionChanged:0,
   candidateOwnerObserved:0,historicalAbsent:0,candidateWithSourceReference:0,
   currentDependencyEvidence:0};
 const entries=review.map(o=>{
  const k=key(o),old=before.get(k),next=after.get(k);
  assert.ok(!seen.has(k),"duplicate ownership review identity");seen.add(k);
  assert.ok(o.category==="historical_only"?old&&!next:
    o.category==="candidate_only"?!old&&next:o.category==="changed"&&old&&next,
    "ownership review category disagrees with catalogs");
  counts.total++;
  let ownerObservation;
  if(old&&next){
   const equal=old.owner===next.owner&&old.extension_name===next.extension_name;
   ownerObservation=equal?"RETAINED_OWNER_AND_EXTENSION":"OWNER_OR_EXTENSION_CHANGED";
   counts[equal?"retainedOwnerAndExtension":"retainedOwnerOrExtensionChanged"]++;
  }else if(next){
   assert.ok(typeof next.owner==="string"&&next.owner.length>0&&typeof next.extension_name==="string");
   ownerObservation="CANDIDATE_OWNER_OBSERVED";
   counts.candidateOwnerObserved++;
   if(o.references.some(r=>r.category==="migration"||r.category==="candidate_sql"))counts.candidateWithSourceReference++;
  }else{
   ownerObservation="HISTORICAL_IDENTITY_ABSENT_NO_RETIREMENT_DECISION";
   counts.historicalAbsent++;
  }
  let directDependencyEvidence=null;
  if(next?.directApplicationDependencies){
   const dep=next.directApplicationDependencies;
   assert.ok(Number.isSafeInteger(dep.count)&&dep.count>=0,"invalid direct dependency count");
   assert.match(dep.sha256,/^[a-f0-9]{64}$/,"invalid direct dependency digest");
   directDependencyEvidence={count:dep.count,sha256:dep.sha256};
   counts.currentDependencyEvidence++;
  }
  return {schema:o.schema,kind:o.kind,id:o.id,category:o.category,ownerObservation,
   sourceReferenceObserved:o.references.some(r=>r.category==="migration"||r.category==="candidate_sql"),
   directDependencyEvidence,dependencyClosureApproved:false,ownershipApproved:false,retirementApproved:false};
 });
 return {format:"powerhub-cba-ownership-observations-v1",counts,entries,
   scope:"Exact identity owner and extension observation; direct application catalog edges only, no historical/dynamic/managed dependency closure",
   ownershipApproved:false,releaseAuthorized:false};
}

// Archived root adjacency has a different scope from the current direct
// application digest. Bind the observations, never assert equivalence.
export function bindArchivedDependencies(review,archive,sequenceArchive){
 assert.equal(archive.format,"PR359_R4_STAGING_ROOT_DEPENDENCY_DIGESTS_V1");
 assert.equal(sequenceArchive.format,"PR359_CB_A_STAGING_SEQUENCE_OWNERSHIP_CATALOG_V1");
 const key=(kind,id)=>JSON.stringify([kind,id]);
 const roots=new Map();
 for(const row of archive.entries){
  const k=key(row.kind,row.identity);assert.ok(!roots.has(k),"duplicate archived root");
  roots.set(k,row);
 }
 assert.equal(roots.size,archive.root_count);
 assert.equal(roots.size,archive.unique_root_count);
 const absent=new Set(review.filter(o=>o.category==="historical_only").map(o=>key(o.kind,o.id)));
 const seen=new Set();
 const rows=review.map(o=>{
  const k=key(o.kind,o.id),old=roots.get(k);
  assert.ok(!seen.has(k),"duplicate review root");seen.add(k);
  assert.equal(!!old,o.category!=="candidate_only","archived root identity mismatch");
  if(old){
   for(const field of ["incoming_edges","outgoing_edges"])assert.ok(Number.isSafeInteger(old[field])&&old[field]>=0);
   for(const field of ["incoming_sha256","outgoing_sha256"])assert.match(old[field],/^[a-f0-9]{64}$/);
  }
  return {schema:o.schema,kind:o.kind,id:o.id,category:o.category,archivedRootObserved:!!old,
   historicalIncomingCount:old?.incoming_edges??null,historicalOutgoingCount:old?.outgoing_edges??null,
   historicalIncomingSha256:old?.incoming_sha256??null,historicalOutgoingSha256:old?.outgoing_sha256??null,
   comparableWithCurrentDirectDigest:false,dependencyClosureApproved:false};
 });
 const pairs=[];
 for(const s of sequenceArchive.rows){
  const seq=s.sequence_schema+"."+s.sequence_name+"#S";
  if(!absent.has(key("relation",seq)))continue;
  const table=s.owning_table_schema+"."+s.owning_table_name+"#r";
  if(s.ownership_dependency_type==="i"&&absent.has(key("relation",table))){
   assert.ok(!pairs.some(x=>x.sequence===seq),"duplicate archived sequence ownership");
   pairs.push({sequence:seq,table,column:s.owning_column_name,identityOwnershipObserved:true,retirementApproved:false});
  }
 }
 assert.equal(sequenceArchive.rows.length,sequenceArchive.expected_sequences);
 return {format:"powerhub-cba-archived-dependency-binding-v1",counts:{reviewed:rows.length,
  archivedRootsBound:rows.filter(o=>o.archivedRootObserved).length,
  absentRoots:absent.size,absentIdentityPairs:pairs.length},rows,pairs,
  scope:"Archived root adjacency and sequence ownership; current direct-edge digest has a different scope. Not dependency closure or retirement approval.",
  ownershipApproved:false,releaseAuthorized:false};
}

// Reviewed historical disposition register, not a destructive allowlist.
// Exact historical identities are retained as explicit canonical decisions
// even when they are absent from this extracted application schema.
export function bindHistoricalDisposition(binding,functions,relations,structures){
 assert.equal(functions.format,"R0 functions inventory v1");
 assert.equal(relations.format,"R0 relations inventory v1");
 const missing=new Map(binding.rows.filter(r=>r.category==="historical_only").map(r=>[r.id,r]));
 const groups=[
  {table:"emergency_requests",constraints:7,indexes:1},
  {table:"sms_dispatch_queue",constraints:7,indexes:1},
  {table:"tweet_sms_report_snapshots",constraints:2,indexes:1}
 ];
 const signatures=[
  "p6_assert_subscription_guard()",
  "p6_subscription_access_status(bigint,timestamp with time zone)",
  "powerhub_mobile_touch_session(bigint,bigint,bigint,timestamp with time zone)",
  "powerhub_create_invoice_share_link(bigint,bigint,bigint,bigint,text,text,timestamp with time zone,text)"
 ];
 const reviewed=new Set();
 const decisions=[];
 for(const group of groups){
  const table="public."+group.table+"#r",sequence="public."+group.table+"_id_seq#S";
  const absent=[table,sequence].filter(id=>missing.has(id));
  if(!absent.length)continue;
  const historical=relations.objects.filter(o=>o.schema==="public"&&o.name===group.table&&o.kind==="r");
  assert.equal(historical.length,1,"missing or ambiguous archived table");
  const archivedStructures=structures.objects.filter(o=>o.schema==="public"&&o.details?.table===group.table);
  assert.equal(archivedStructures.filter(o=>o.category==="CONSTRAINT").length,group.constraints);
  assert.equal(archivedStructures.filter(o=>o.category==="INDEX").length,group.indexes);
  const pairObserved=binding.pairs.some(p=>p.table===table&&p.sequence===sequence&&p.identityOwnershipObserved===true);
  if(absent.length===2)assert.ok(pairObserved,"missing historical table/sequence ownership evidence");
  absent.forEach(id=>reviewed.add(id));
  decisions.push({group:group.table,identities:absent,archivedTableObserved:true,
   archivedConstraintCount:group.constraints,archivedIndexCount:group.indexes,
   historicalPairObserved:pairObserved,disposition:"PRESERVE_HISTORICAL_UNTIL_CANONICAL_DECISION",
   missingEvidence:["approved executable historical DDL or evidenced replacement","data disposition","complete incoming and runtime dependency review"],
   retirementApproved:false});
 }
 for(const signature of signatures){
  if(!missing.has(signature))continue;
  const historical=functions.objects.filter(o=>o.schema==="public"&&o.signature===signature);
  assert.equal(historical.length,1,"missing or ambiguous archived function");
  assert.match(historical[0].definition_sha256,/^[a-f0-9]{64}$/,"missing archived definition digest");
  reviewed.add(signature);
  const share=signature.startsWith("powerhub_create_invoice_share_link(");
  decisions.push({group:signature,identities:[signature],archivedDefinitionDigestObserved:true,
   disposition:share?"CURRENT_CONTRACT_TESTED_HISTORICAL_OVERLOAD_UNRESOLVED":"PRESERVE_HISTORICAL_UNTIL_CANONICAL_DECISION",
   missingEvidence:["approved historical source disposition","complete caller and dependency review"],
   retirementApproved:false});
 }
 const unclassified=[...missing.keys()].filter(id=>!reviewed.has(id)).sort();
 return {format:"powerhub-cba-historical-disposition-v1",counts:{historicalAbsent:missing.size,
  reviewed:reviewed.size,reviewGroups:decisions.length,unclassified:unclassified.length,
  historicalRetirementApproved:0},decisions,unclassified,ownershipApproved:false,releaseAuthorized:false};
}

// Compare like-for-like archived and current root adjacency observations.
// This is metadata equality only: external/dynamic callers and managed
// subobject dependency reviews remain distinct requirements.
export function compareHistoricalRootAdjacency(archive,current,expectedIdentities,deltaReview){
 assert.equal(archive.format,"PR359_R4_STAGING_ROOT_DEPENDENCY_DIGESTS_V1");
 const key=(kind,id)=>JSON.stringify([kind,id]);
 const countFields=["incoming_edges","outgoing_edges","managed_incoming","managed_outgoing","unidentified_incoming","unidentified_outgoing"];
 const digestFields=["incoming_sha256","outgoing_sha256"];
 const fields=[...countFields,...digestFields];
 const index=rows=>{
  assert.ok(Array.isArray(rows),"root adjacency evidence missing");
  const out=new Map();
  for(const row of rows){
   assert.ok(["function","relation"].includes(row.kind)&&typeof row.identity==="string"&&row.identity.length>0);
   const k=key(row.kind,row.identity);
   assert.ok(!out.has(k),"duplicate root adjacency identity");
   for(const field of countFields)assert.ok(Number.isSafeInteger(row[field])&&row[field]>=0,"invalid adjacency count");
   for(const field of digestFields)assert.match(row[field],/^[a-f0-9]{64}$/);
   out.set(k,row);
  }
  return out;
 };
 const prior=index(archive.entries),next=index(current);
 assert.equal(prior.size,archive.root_count);assert.equal(prior.size,archive.unique_root_count);
 const expected=new Set(expectedIdentities.map(o=>key(o.kind,o.id)));
 assert.equal(expected.size,expectedIdentities.length);
 assert.equal(next.size,expected.size,"current root coverage mismatch");
 assert.ok([...expected].every(k=>next.has(k)),"current root identity missing");
 const delta=new Set(deltaReview.map(o=>key(o.kind,o.id)));
 assert.equal(delta.size,deltaReview.length);
 const counts={historical:prior.size,current:next.size,matched:0,exact:0,changed:0,
  historicalOnly:0,candidateOnly:0,deltaMatched:0,deltaExact:0,deltaChanged:0,additionalChanged:0};
 const entries=[];
 for(const [k,old] of prior){
  const observed=next.get(k);
  if(!observed){counts.historicalOnly++;entries.push({kind:old.kind,id:old.identity,status:"historical_only"});continue}
  counts.matched++;
  const changedFields=fields.filter(field=>old[field]!==observed[field]);
  const equal=changedFields.length===0;
  counts[equal?"exact":"changed"]++;
  if(delta.has(k)){counts.deltaMatched++;counts[equal?"deltaExact":"deltaChanged"]++;}
  else if(!equal)counts.additionalChanged++;
  if(delta.has(k)||!equal)entries.push({kind:old.kind,id:old.identity,
   status:equal?"exact_root_adjacency":"changed_root_adjacency",changedFields,
   inOriginalDelta:delta.has(k),dependencyClosureApproved:false});
 }
 for(const [k,row] of next)if(!prior.has(k)){
  counts.candidateOnly++;entries.push({kind:row.kind,id:row.identity,status:"candidate_only"});
 }
 return {format:"powerhub-cba-comparable-root-adjacency-v1",counts,entries,
  scope:"Same archived R4 root adjacency algorithm; no dynamic caller or managed subobject closure",
  ownershipApproved:false,releaseAuthorized:false};
}

// The metadata-only register is not the full historical frontier. Join the
// independently observed adjacency changes, retain exact identity and
// classify changed counts separately from changed digests. No closure by
// cardinality alone; all authorization flags remain false.
export function combinedHistoricalFrontier(metadataEntries,adjacency,objects){
 const key=o=>JSON.stringify([o.kind,o.id]);
 const current=new Map(objects.map(o=>[key(o),o]));
 assert.equal(current.size,objects.length);
 const rows=new Map();
 for(const o of metadataEntries){
  assert.ok(!rows.has(key(o)),"duplicate metadata frontier");
  rows.set(key(o),{schema:o.schema,kind:o.kind,id:o.id,
   metadataFields:[...o.changedFields],metadataCategory:o.category,
   dependencyFields:[],dependencyStatus:null});
 }
 const seen=new Set();
 for(const d of adjacency.entries){
  const k=key(d);assert.ok(!seen.has(k),"duplicate adjacency frontier");seen.add(k);
  let row=rows.get(k);
  if(!row){
   assert.equal(d.status,"changed_root_adjacency","unexpected adjacency-only identity");
   const observed=current.get(k);assert.ok(observed,"missing current identity");
   row={schema:observed.schema,kind:d.kind,id:d.id,metadataFields:[],metadataCategory:null,dependencyFields:[],dependencyStatus:null};
   rows.set(k,row);
  }
  row.dependencyStatus=d.status;
  row.dependencyFields=[...(d.changedFields??[])];
 }
 const review=[...rows.values()].map(o=>{
  assert.ok(o.dependencyStatus,"missing dependency observation");
  const category=o.metadataCategory==="historical_only"?"historical_only":o.metadataCategory==="candidate_only"?"candidate_only":"changed";
  const changedFields=[...o.metadataFields,...o.dependencyFields.map(f=>"root_dependency:"+f)];
  const countChanged=o.dependencyFields.some(f=>!f.endsWith("_sha256"));
  const priority=category==="historical_only"?"HISTORICAL_SOURCE_DISPOSITION":
   category==="candidate_only"?"NEW_OBJECT_REVIEW":countChanged?"DEPENDENCY_COUNT_CHANGED":
   o.dependencyStatus==="changed_root_adjacency"?"DEPENDENCY_DIGEST_CHANGED":"METADATA_ONLY";
  return {...o,category,changedFields,priority,dependencyClosureApproved:false,ownershipApproved:false};
 });
 const counts={total:review.length,metadata:metadataEntries.length,
  additionalDependencyOnly:review.filter(o=>!o.metadataCategory).length,
  dependencyCountChanged:review.filter(o=>o.priority==="DEPENDENCY_COUNT_CHANGED").length,
  dependencyDigestOnlyChanged:review.filter(o=>o.priority==="DEPENDENCY_DIGEST_CHANGED").length,
  metadataOnly:review.filter(o=>o.priority==="METADATA_ONLY").length,
  historicalOnly:review.filter(o=>o.category==="historical_only").length,
  candidateOnly:review.filter(o=>o.category==="candidate_only").length};
 assert.equal(counts.total,counts.metadata+counts.additionalDependencyOnly);
 assert.equal(counts.total,counts.dependencyCountChanged+counts.dependencyDigestOnlyChanged+counts.metadataOnly+counts.historicalOnly+counts.candidateOnly);
 assert.equal(counts.additionalDependencyOnly,adjacency.counts.additionalChanged);
 return {format:"powerhub-cba-combined-historical-frontier-v1",counts,review,ownershipApproved:false,releaseAuthorized:false};
}

// Bind exact catalog member payloads to the matching historical-algorithm
// count and digest. This captures one side; it does not reconstruct old
// members from historical fingerprints or establish runtime dependencies.
export function verifyIncomingRelationEdgePayloads(summaries,payloads){
 assert.ok(Array.isArray(payloads),"incoming relation edge payloads missing");
 const roots=new Map(summaries.filter(r=>r.kind==="relation").map(r=>[r.identity,r]));
 const verified=new Map();
 for(const {identity,payload} of payloads){
  assert.ok(roots.has(identity)&&!verified.has(identity),"unknown or duplicate incoming relation identity");
  assert.ok(typeof payload==="string"&&payload.length>0,"catalog payload absent");
  const row=roots.get(identity), members=payload.split("\n").map(line=>JSON.parse(line));
  for(const member of members){
   assert.ok(member&&typeof member==="object"&&!Array.isArray(member),"invalid catalog edge: "+identity);
   assert.deepEqual(Object.keys(member).sort(),["dependency","peer_catalog","peer_identity","peer_schema","peer_subid","peer_type","root_subid"]);
  }
  assert.equal(members.length,row.incoming_edges,"incoming member count mismatch: "+identity);
  assert.equal(createHash("sha256").update(payload).digest("hex"),row.incoming_sha256,"incoming member digest mismatch: "+identity);
  verified.set(identity,members);
 }
 const emptyDigest=createHash("sha256").update("").digest("hex");
 for(const [identity,row] of roots)if(!verified.has(identity)){
  assert.equal(row.incoming_edges,0,"missing incoming members: "+identity);
  assert.equal(row.incoming_sha256,emptyDigest,"empty incoming digest mismatch: "+identity);
  verified.set(identity,[]);
 }
 return verified;
}
