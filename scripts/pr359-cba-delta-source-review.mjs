// Bind every observed catalog difference to tracked source mentions.
// This is a review frontier, not a proof of call reachability or safe removal.
import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
const candidates=[
 "docs/security/pr359-cb-a-runtime-integration-draft-20261207.sql",
 "supabase/tests/fixtures/pr359_cba_composed_intent_candidate_20261209.sql"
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
