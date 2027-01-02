// Report source-bound ownership candidates and the unresolved frontier.
// This verifies coverage and retention policy; it does not confer ownership.
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {compareCatalogFingerprints} from "./pr359-cba-compare-catalog-fingerprints.mjs";

const key=r=>JSON.stringify([r.schema,r.kind,r.id]);
function indexed(rows){
 const out=new Map();
 for(const r of rows){
  assert.ok([r.schema,r.kind,r.id].every(v=>typeof v==="string"&&v.length>0),"invalid ownership identity");
  const k=key(r);
  assert.ok(!out.has(k),"duplicate ownership identity: "+k);
  out.set(k,r);
 }
 return out;
}
const flagKeys=["ownershipApproved","dependencyClosureApproved","retirementApproved"];
const sortByKey=(a,b)=>key(a)<key(b)?-1:key(a)>key(b)?1:0;

// These are clean-candidate composition exclusions, never permission to
// retire, delete or change ownership of any historical object.
const archiveOnlyHelpers=new Set([
 "p6_assert_subscription_guard()","p6_subscription_access_status(bigint,timestamp with time zone)",
]);
const archiveOnlyRelations=new Set(["emergency_requests","sms_dispatch_queue","tweet_sms_report_snapshots"]
 .flatMap(name=>[`public.${name}#r`,`public.${name}_id_seq#S`]));
function expectedHistoricalDisposition({schema,kind,id}){
 if(schema==="public" && kind==="function" && archiveOnlyHelpers.has(id.replace(/,\s+/g,",")))
  return "ARCHIVE_ONLY_TEST_HELPER_NEW_CANDIDATE";
 if(schema==="public" && kind==="relation" && archiveOnlyRelations.has(id))
  return "ARCHIVE_ONLY_EMPTY_LEGACY_RELATION_NEW_CANDIDATE";
 return "PRESERVE_HISTORICAL_UNTIL_CANONICAL_DECISION";
}

// Exact source-bound recommendation, not owner disposition or hosted readiness.
const legacyCanonicalAlternatives=[
 {
  archived:"powerhub_create_invoice_share_link(bigint,bigint,bigint,bigint,text,text,timestamp with time zone,text)",
  current:"powerhub_create_invoice_share_link(bigint,bigint,bigint,bigint,text,text,timestamp with time zone)",
  operation:"invoice_share_current_7arg",
 },
 {
  archived:"powerhub_mobile_touch_session(bigint,bigint,bigint,timestamp with time zone)",
  current:"powerhub_mobile_create_single_device_session(bigint,bigint,text,text,timestamp with time zone,timestamp with time zone)",
  operation:"single_device_login_and_conditional_session_table_touch",
 },
];
export function reviewCanonicalLegacyContracts(catalog,archive,historyReview){
 const normalize=id=>id.replace(/,\s+/g,",").replace(/\btimestamptz\b/g,"timestamp with time zone");
 const proposed=historyReview.canonicalDecisionRequired;
 assert.deepEqual(proposed.map(row=>[row.schema,row.kind,normalize(row.id),row.disposition]).sort(),
  legacyCanonicalAlternatives.map(x=>["public","function",x.archived,"PRESERVE_HISTORICAL_UNTIL_CANONICAL_DECISION"]).sort(),
  "unexpected legacy contract decision scope");
 assert.equal(catalog.objects.filter(r=>r.schema==="public"&&r.kind==="relation"&&r.id==="public.mobile_api_sessions#r").length,1,
  "restored mobile session table missing");
 const functions=catalog.objects.filter(r=>r.schema==="public"&&r.kind==="function");
 const contracts=legacyCanonicalAlternatives.map(({archived,current,operation})=>{
  assert.ok(!functions.some(r=>normalize(r.id)===archived),"historical routine unexpectedly installed: "+archived);
  const historical=archive.functions.filter(fn=>normalize(fn.proname+"("+fn.args+")")===archived);
  assert.equal(historical.length,1,"missing reviewed legacy source: "+archived);
  assert.equal(createHash("sha256").update(historical[0].definition).digest("hex"),historical[0].digest,"legacy source digest mismatch");
  const installed=functions.filter(r=>normalize(r.id)===current);
  assert.equal(installed.length,1,"missing or ambiguous current routine: "+current);
  assert.match(installed[0].definition_sha256,/^[a-f0-9]{64}$/);
  return {archived,archiveDefinitionSha256:historical[0].digest,installedInCandidate:false,
   current,installedDefinitionSha256:installed[0].definition_sha256,operation};
 });
 return {contracts,recommendation:"PRESERVE_ARCHIVE_DO_NOT_INSTALL_IN_CLEAN_CANDIDATE",
  ownerDecisionApproved:false,hostedChangeAuthorized:false,externalCallersCertified:false,retirementApproved:false};
}

export function verifyOwnershipBoundary(catalog, comparison, disposition, revision){
 assert.match(revision,/^[a-f0-9]{40}$/);
 assert.equal(comparison.revision,revision);
 assert.equal(disposition.revision,revision);
 for(const flag of ["ownershipApproved","appOwnedApproved","dependencyClosureApproved","releaseAuthorized"])
  assert.equal(disposition[flag],false,flag);
 assert.equal(comparison.ownershipApproved,false);
 assert.equal(comparison.releaseAuthorized,false);
 assert.deepEqual(disposition.destructiveAllowlist,[]);
 const byRoot=indexed(catalog.objects), historical=indexed(comparison.historicalOnly);
 const reviewed=indexed(comparison.combinedFrontier.review);
 const rows=indexed(disposition.rows);
 assert.equal(rows.size,byRoot.size+historical.size);
 assert.equal(byRoot.size,comparison.counts.candidate);
 assert.equal(historical.size,comparison.counts.historicalOnly);
 assert.equal(reviewed.size,comparison.combinedFrontier.counts.total);
 const classes={}, frontierClasses={}, reviewerQueue=[], historicalReview=[];
 const direct=new Map(),child=new Map();
 for(const [groups,byIdentity] of [[catalog.managedRootDependencyEdges,direct],[catalog.managedChildDependencyEdges,child]]){
  for(const edge of groups){
   const list=byIdentity.get(edge.identity)??[];
   list.push(edge);byIdentity.set(edge.identity,list);
  }
 }
 const lexical=new Map();
 assert.deepEqual(disposition.unboundManagedSections,[]);
 for(const section of disposition.managedSections){
  assert.ok(typeof section.root==="string"&&section.root.length>0,"unbound managed source section");
  const sections=lexical.get(section.root)??[];
  sections.push(section);lexical.set(section.root,sections);
 }
 const seen=new Set();
 for(const [k,row] of rows){
  for(const flag of flagKeys)assert.equal(row[flag],false,flag+": "+k);
  const root=byRoot.get(k), absent=historical.get(k), review=reviewed.get(k);
  assert.ok(Boolean(root)!==Boolean(absent),"unknown or ambiguous disposition: "+k);
  let expected;
  if(root){
   assert.ok(!seen.has(root.id),"ambiguous managed root: "+root.id);
   seen.add(root.id);
   assert.equal(row.owner,root.owner,"candidate catalog owner mismatch: "+k);
   assert.equal(row.extension,root.extension_name,"candidate catalog extension mismatch: "+k);
   const edges=direct.get(root.id)??[], children=child.get(root.id)??[];
   assert.deepEqual(row.managedCatalogDependencyEdges,edges,"managed root edge coverage: "+k);
   assert.deepEqual(row.managedChildDependencyEdges,children,"managed child edge coverage: "+k);
   assert.equal(row.managedCatalogEdgeGroups,edges.length);
   assert.deepEqual(row.managedSourceSections,lexical.get(root.id)??[],"managed lexical section coverage: "+k);
   expected=root.extension_name?"MANAGED_OWNED_PROTECTED":
    row.managedSourceSections.length||edges.length||children.length?"SHARED_DEPENDENCY_CANDIDATE":"APP_OWNED_CANDIDATE";
   assert.equal(row.disposition,review?"RETAIN_CANDIDATE_REVIEW_DELTA":"RETAIN_CANDIDATE_NO_OBSERVED_DELTA");
   assert.deepEqual(row.metadataFields,review?.metadataFields??[]);
   assert.deepEqual(row.dependencyFields,review?.dependencyFields??[]);
  } else {
   expected="HISTORICAL_PROTECTED";
   assert.equal(row.stagingSourceArchived,true);
   assert.equal(row.disposition,expectedHistoricalDisposition(absent),"historical disposition mismatch: "+k);
   assert.equal(review?.category,"historical_only");
   historicalReview.push({schema:row.schema,kind:row.kind,id:row.id,disposition:row.disposition});
  }
  assert.equal(row.classification,expected,"ownership classification mismatch: "+k);
  assert.equal(row.frontier,review?.category??null,"ownership frontier mismatch: "+k);
  classes[expected]=(classes[expected]??0)+1;
  if(review){
   frontierClasses[expected]=(frontierClasses[expected]??0)+1;
   reviewerQueue.push({schema:row.schema,kind:row.kind,id:row.id,classification:expected,delta:review.category,
    metadataFields:review.metadataFields??[],dependencyFields:review.dependencyFields??[]});
  }
 }
 for(const id of [...direct.keys(),...child.keys(),...lexical.keys()])assert.ok(seen.has(id),"unbound managed dependency: "+id);
 assert.equal(reviewerQueue.length,reviewed.size);
 assert.deepEqual(disposition.counts.classification,classes);
 assert.deepEqual(disposition.counts.frontierClassification,frontierClasses);
 for(const [k,v] of Object.entries({total:rows.size,candidate:byRoot.size,historicalProtected:historical.size,frontier:reviewed.size}))
  assert.equal(disposition.counts[k],v,k);
 return {catalogCoverageVerified:true,classificationCounts:classes,unresolvedFrontierCount:reviewerQueue.length,
  unresolvedFrontierByClass:frontierClasses,unresolvedFrontier:reviewerQueue.sort(sortByKey),
  historicalDispositionReview:{
   candidateOnlyArchiveExclusions:historicalReview.filter(r=>r.disposition!=="PRESERVE_HISTORICAL_UNTIL_CANONICAL_DECISION").sort(sortByKey),
   canonicalDecisionRequired:historicalReview.filter(r=>r.disposition==="PRESERVE_HISTORICAL_UNTIL_CANONICAL_DECISION").sort(sortByKey),
  },
  ownershipApproved:false,dependencyClosureApproved:false,retirementApproved:false};
}

// Evidence partition, not an ownership decision. A digest explains only the
// incoming catalog difference; it cannot close dependencies or runtime callers.
export function reconcileIncomingReview(catalog, disposition, archivedAdjacency){
 const byIdentity=rows=>{
  const index=new Map(rows.map(row=>[row.identity,row]));
  assert.equal(index.size,rows.length,"duplicate adjacency identity");
  return index;
 };
 const old=byIdentity(archivedAdjacency.entries), current=byIdentity(catalog.archivedAlgorithmRootDependencies);
 const explained=[], remaining=[];
 const rows=disposition.rows.filter(row=>row.frontier!==null);
 indexed(rows);
 for(const row of rows){
  const toast=row.incomingDependencyReview?.toastIdentityReview;
  const foreignKeys=row.reviewedIncomingForeignKeys;
  const hasToast=toast?.exactHistoricalDigestReconstructed===true;
  const hasFk=foreignKeys?.exactHistoricalDigestReconstructed===true;
  if(!hasToast&&!hasFk){
   remaining.push({id:row.id,lane:row.reviewerLane});
   continue;
  }
  assert.ok(hasToast!==hasFk,"ambiguous reconstruction: "+row.id);
  assert.equal(row.classification,"APP_OWNED_CANDIDATE");
  assert.equal(row.kind,"relation");
  assert.deepEqual(row.metadataFields,[]);
  assert.deepEqual([...row.dependencyFields].sort(),hasToast?["incoming_sha256"]:["incoming_edges","incoming_sha256"]);
  assert.equal(row.reviewerLane,hasToast?"incoming_digest_only":"other_dependency_change");
  for(const flag of flagKeys)assert.equal(row[flag],false);
  const a=old.get(row.id), b=current.get(row.id);
  assert.ok(a&&b,"missing original or candidate adjacency: "+row.id);
  assert.equal(a.kind,"relation");assert.equal(b.kind,"relation");
  assert.match(a.incoming_sha256,/^[a-f0-9]{64}$/);assert.match(b.incoming_sha256,/^[a-f0-9]{64}$/);
  assert.notEqual(a.incoming_sha256,b.incoming_sha256);
  for(const k of ["outgoing_sha256","outgoing_edges","managed_incoming","managed_outgoing","unidentified_incoming","unidentified_outgoing"])
   assert.equal(a[k],b[k],row.id+": "+k);
  assert.equal((hasToast?toast:foreignKeys).reconstructedDigest,a.incoming_sha256,row.id);
  if(hasToast){
   assert.equal(row.incomingDependencyReview.historicalDigest,a.incoming_sha256);
   assert.equal(row.incomingDependencyReview.candidateDigest,b.incoming_sha256);
   assert.equal(row.incomingDependencyReview.edgeCount,b.incoming_edges);
   assert.equal(b.incoming_edges,a.incoming_edges);
  }else{
   assert.equal(foreignKeys.retirementApproved,false);
   assert.equal(foreignKeys.historicalEdges,a.incoming_edges);
  }
  explained.push({id:row.id,reason:hasToast?"TOAST_IDENTITY_ONLY":"REVIEWED_FOREIGN_KEY_DELTA"});
 }
 const counts=Object.fromEntries(["TOAST_IDENTITY_ONLY","REVIEWED_FOREIGN_KEY_DELTA"].map(reason=>[
  reason,explained.filter(row=>row.reason===reason).length
 ]));
 assert.equal(counts.TOAST_IDENTITY_ONLY,disposition.counts.incomingToastCounts.exactHistoricalDigestReconstructed);
 assert.equal(counts.REVIEWED_FOREIGN_KEY_DELTA,disposition.counts.incomingFkCounts.exactHistoricalDigestReconstructed);
 assert.equal(explained.length+remaining.length,disposition.counts.frontier);
 const byId=(a,b)=>a.id<b.id?-1:a.id>b.id?1:0;
 return {scope:"incoming catalog digest triage only",reconstructed:explained.sort(byId),counts,
  remainingTechnicalReview:remaining.sort(byId),ownershipFrontierUnchanged:rows.length,
  ownershipApproved:false,dependencyClosureApproved:false,retirementApproved:false};
}

// Exact reconstruction of the archived PostgreSQL jsonb::text structure
// fingerprint. Only the six explicitly archived simple relations qualify.
// Missing attributes are hypothesized from the archive and accepted only
// if the complete reconstructed SHA-256 matches the independent capture.
function archivedRelationStructure(row,kind){
 const seq=kind==="S";
 const pgJsonb=x=>{
  if(Array.isArray(x))return "["+x.map(pgJsonb).join(", ")+"]";
  if(x&&typeof x==="object")return "{"+Object.keys(x).sort((a,b)=>
   Buffer.byteLength(a)-Buffer.byteLength(b)||Buffer.compare(Buffer.from(a),Buffer.from(b))
  ).map(k=>JSON.stringify(k)+": "+pgJsonb(x[k])).join(", ")+"}";
  return typeof x==="bigint"?x.toString():JSON.stringify(x);
 };
 const columns=seq?["last_value","log_cnt","is_called"].map((name,i)=>({
  name,type:i===2?"boolean":"bigint",not_null:true,identity:"",default:null,
 })):row.columns;
 if(!seq){
  assert.equal(row.policies,0);assert.equal(row.triggers,0);
  assert.ok(Array.isArray(row.columns)&&row.columns.length>0);
  assert.ok(Array.isArray(row.indexes)&&Array.isArray(row.constraints));
 }else{
  assert.equal(row.type,"bigint");
  assert.equal(row.owned_by,"column id of table "+row.relname.replace(/_id_seq$/,""));
  for(const field of ["seqstart","seqincrement","seqmax","seqmin","seqcache"])
   assert.ok(typeof row[field]==="string"&&/^-?[0-9]+$/.test(row[field]),field);
  assert.equal(typeof row.seqcycle,"boolean");
 }
 const structure={
  relkind:kind,owner:row.owner,rls:row.relrowsecurity??false,force_rls:row.relforcerowsecurity??false,
  relacl:row.acl,reloptions:null,persistence:"p",partition:false,partition_bound:null,viewdef:null,
  columns:columns.map((col,i)=>({
   number:i+1,name:col.name,type:col.type,nullable:!col.not_null,identity:col.identity,
   generated:"",default:col.default,acl:null,
  })),
  indexes:seq?[]:row.indexes.map(def=>{
   const match=/^CREATE (?:UNIQUE )?INDEX ([a-z0-9_]+) ON public\.([a-z0-9_]+) USING /.exec(def);
   assert.ok(match&&match[2]===row.relname,"unexpected index definition");
   return {identity:match[1],def,valid:true,ready:true};
  }).sort((a,b)=>a.identity<b.identity?-1:a.identity>b.identity?1:0),
  constraints:seq?[]:row.constraints.map(c=>({
   identity:c.name,def:c.definition.replace(/^CHECK \(\((.*)\)\)$/,"CHECK ($1)"),
   validated:true,deferrable:false,deferred:false,
  })).sort((a,b)=>a.identity<b.identity?-1:a.identity>b.identity?1:0),
  policies:[],triggers:[],sequence:seq?{
   seqstart:BigInt(row.seqstart),seqincrement:BigInt(row.seqincrement),seqmax:BigInt(row.seqmax),
   seqmin:BigInt(row.seqmin),seqcache:BigInt(row.seqcache),seqcycle:row.seqcycle,type:row.type,
  }:null,parent_relations:[],
 };
 return createHash("sha256").update(pgJsonb(structure),"utf8").digest("hex");
}

// Cross-check the protected archive against the earlier read-only fingerprint
// capture. Complete catalog fingerprints are not executable DDL or caller closure.
export function verifyProtectedArchiveFingerprints(archive, fingerprints, expectedIds){
 const hash=value=>createHash("sha256").update(value,"utf8").digest("hex");
 const normalize=id=>id.replace(/,\s+/g,",");
 const ids=new Set(expectedIds.map(normalize));
 assert.equal(ids.size,expectedIds.length,"duplicate expected historical identity");
 const captured=new Map();
 for(const row of fingerprints.objects){
  if(row.schema!=="public"||!ids.has(normalize(row.id)))continue;
  const id=normalize(row.id);
  assert.ok(!captured.has(id),"duplicate historical fingerprint: "+id);
  captured.set(id,row);
 }
 const verified=new Set();
 const reference=(id,kind,row)=>{
  const observed=captured.get(id);
  assert.ok(observed&&!verified.has(id),"unexpected or duplicate historical archive identity: "+id);
  assert.equal(observed.kind,kind,id);
  assert.equal(row.owner,observed.owner,id+": owner");
  assert.ok(row.acl===null||typeof row.acl==="string",id+": ACL shape");
  assert.equal(hash(row.acl??""),observed.acl_sha256,id+": ACL fingerprint");
  verified.add(id);
  return observed;
 };
 for(const fn of archive.functions){
  const id=normalize(fn.proname+"("+fn.args+")");
  const observed=reference(id,"function",fn);
  assert.equal(hash(fn.definition),fn.digest,id+": archive definition digest");
  assert.equal(fn.digest,observed.definition_sha256,id+": captured definition fingerprint");
  assert.equal(fn.security_definer,observed.security_definer,id+": invoker mode");
 }
 for(const [kind,entries] of [["r",archive.tables],["S",archive.sequences]]){
  for(const row of entries){
   const id="public."+row.relname+"#"+kind;
   const observed=reference(id,"relation",row);
   assert.equal(observed.relkind,kind,id+": relation kind");
   assert.equal(observed.catalog_structure_not_full_ddl,true,id+": fingerprint scope");
   assert.equal(archivedRelationStructure(row,kind),observed.catalog_structure_sha256,id+": structure fingerprint");
   if(kind==="r"){
    assert.equal(row.relrowsecurity,observed.rls,id+": RLS");
    assert.equal(row.relforcerowsecurity,observed.force_rls,id+": forced RLS");
   }
  }
 }
 assert.deepEqual([...verified].sort(),[...ids].sort(),"incomplete protected historical archive");
 return {identities:[...verified].sort(),functionDefinitionAclOwnerAndModeMatched:true,
  relationAclOwnerAndApplicableRlsMatched:true,relationStructureVerified:true,
  relationStructureCount:archive.tables.length+archive.sequences.length,fullExecutableDdlVerified:false,
  ownershipApproved:false,retirementApproved:false};
}

// Review the new and definition/structure-only application cohort without
// granting ownership. Exact dump sections and source bytes are independently
// bound; a lexical mention is not proof of which statement installed an
// overload or of dynamic/external dependencies.
export function verifyApplicationSourceCohort(catalog, disposition, fingerprints, inventory, dump, readSource){
 const sources=new Map();
 for(const entry of [...inventory.migrations,...inventory.candidateInputs]){
  assert.ok(typeof entry.path==="string"&&entry.path.length>0,"invalid inventory path");
  if(sources.has(entry.path))assert.deepEqual(sources.get(entry.path),entry,"conflicting source identity");
  sources.set(entry.path,entry);
 }
 const roots=indexed(catalog.objects),old=indexed(fingerprints.objects);
 const cohort=disposition.rows.filter(r=>["new_candidate","definition_or_structure_change"].includes(r.reviewerLane));
 indexed(cohort);
 const headers=[...dump.matchAll(/^-- Name: (.*); Type: (.*); Schema: (.*); Owner: (.*)$/gm)];
 assert.ok(headers.length>0,"missing dump headers");
 const relations={r:"TABLE",p:"TABLE",v:"VIEW",m:"MATERIALIZED VIEW",S:"SEQUENCE"};
 const sections=new Map();
 for(const [i,h] of headers.entries()){
  const [,name,type,schema,owner]=h;
  let id,kind;
  if(type==="FUNCTION"){
   kind="function";id=(schema==="public"?"":schema+".")+name.replace(/,\s*/g,",");
  }else{
   const matching=Object.keys(relations).filter(k=>relations[k]===type);
   if(!matching.length)continue;
   kind="relation";
   for(const relkind of matching){
    id=schema+"."+name+"#"+relkind;
    const identity=key({schema,kind,id});
    if(!roots.has(identity))continue;
    assert.ok(!sections.has(identity),"duplicate catalog root dump section");
    sections.set(identity,{owner,bytes:dump.slice(h.index,headers[i+1]?.index??dump.length)});
   }
   continue;
  }
  const identity=key({schema,kind,id});
  if(!roots.has(identity))continue;
  assert.ok(!sections.has(identity),"duplicate catalog root dump section");
  sections.set(identity,{owner,bytes:dump.slice(h.index,headers[i+1]?.index??dump.length)});
 }
 const hex=bytes=>createHash("sha256").update(bytes).digest("hex");
 const cache=new Map(),counts={newCandidate:0,definitionOnly:0,structureOnly:0}, rows=[];
 let anchorCount=0;
 for(const row of cohort){
  const k=key(row),root=roots.get(k),archived=old.get(k),section=sections.get(k);
  assert.ok(root&&section,"missing installed application root: "+row.id);
  assert.equal(row.classification,"APP_OWNED_CANDIDATE");
  assert.equal(row.owner,root.owner);assert.equal(root.owner,section.owner);
  assert.equal(root.extension_name,"");
  for(const flag of flagKeys)assert.equal(row[flag],false);
  const fingerprint=root.kind==="function"?"definition_sha256":"catalog_structure_sha256";
  assert.match(root[fingerprint],/^[a-f0-9]{64}$/);
  if(row.reviewerLane==="new_candidate"){
   assert.equal(archived,undefined,"new candidate already archived: "+row.id);
   counts.newCandidate++;
  }else{
   assert.ok(archived,"missing earlier root fingerprint: "+row.id);
   const unchanged=["owner","extension_name","acl_sha256",...(root.kind==="function"?
    ["security_definer","anon_execute","authenticated_execute"]:["relkind","rls","force_rls"])];
   for(const field of unchanged)assert.equal(root[field],archived[field],row.id+": "+field);
   assert.deepEqual(row.metadataFields,[fingerprint]);
   assert.match(archived[fingerprint],/^[a-f0-9]{64}$/);
   assert.notEqual(root[fingerprint],archived[fingerprint],row.id+": delta not observed");
   counts[root.kind==="function"?"definitionOnly":"structureOnly"]++;
  }
  const name=row.id.split(/[\(#]/)[0].split(".").at(-1);
  assert.match(name,/^[a-z_][a-z0-9_]*$/);
  const re=new RegExp("(^|[^a-z0-9_$])"+name+"(?=$|[^a-z0-9_$])","i");
  assert.ok(Array.isArray(row.lexicalSourceAnchors)&&row.lexicalSourceAnchors.length>0);
  const used=new Set();
  for(const anchor of row.lexicalSourceAnchors){
   assert.match(anchor.file,/^(?:supabase\/migrations\/[^/]+\.sql|supabase\/tests\/fixtures\/[^/]+\.sql|docs\/security\/[^/]+\.sql)$/);
   assert.ok(!used.has(anchor.file),"duplicate source anchor");
   used.add(anchor.file);
   const entry=sources.get(anchor.file);
   assert.ok(entry,"source anchor absent from exact inventory: "+anchor.file);
   assert.equal(anchor.blob,entry.blob);
   if(!cache.has(anchor.file)){
    const bytes=readSource(anchor.file);
    assert.equal(bytes.length,entry.bytes,anchor.file);
    assert.equal(hex(bytes),entry.sha256,anchor.file);
    assert.equal(createHash("sha1").update("blob "+bytes.length+"\0").update(bytes).digest("hex"),entry.blob,anchor.file);
    cache.set(anchor.file,bytes.toString("utf8").split(/\r?\n/));
   }
   assert.ok(Number.isSafeInteger(anchor.firstLine)&&anchor.firstLine>0);
   const first=cache.get(anchor.file).findIndex(line=>re.test(line))+1;
   assert.equal(first,anchor.firstLine,row.id+": "+anchor.file);
   anchorCount++;
  }
  rows.push({id:row.id,schema:row.schema,kind:row.kind,lane:row.reviewerLane,installedFingerprint:root[fingerprint],
   exactDumpSectionSha256:hex(section.bytes),sourceAnchors:used.size});
 }
 assert.equal(counts.newCandidate,disposition.counts.reviewLanes.new_candidate??0);
 assert.equal(counts.definitionOnly+counts.structureOnly,disposition.counts.reviewLanes.definition_or_structure_change??0);
 return {scope:"exact source and dump provenance only",counts,catalogRoots:rows.length,sourceFiles:cache.size,sourceAnchors:anchorCount,
  rows:rows.sort(sortByKey),ownershipApproved:false,dependencyClosureApproved:false,retirementApproved:false};
}

export function scanManagedSourceSections(catalog, sql) {
 const roots=indexed(catalog.objects);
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
 return {sections, unbound, rootHits};
}

export function verifyManagedSourceSections(catalog, disposition, dump) {
 const {sections, unbound, rootHits}=scanManagedSourceSections(catalog,dump);
 assert.deepEqual(unbound,[],"unbound exact-dump managed source section");
 assert.deepEqual(disposition.managedSections,sections,"managed lexical sections differ from exact dump");
 assert.equal(disposition.counts.managedLexicalSections,sections.length);
 assert.equal(disposition.counts.managedLexicalRoots,rootHits.size);
 assert.equal(disposition.counts.unboundManagedSections,0);
 return {exactDumpSections:sections.length,catalogRoots:rootHits.size,dependencyClosureApproved:false};
}

// Re-derive the matched application frontier metadata from the original
// archived and exact restored catalogs, not from the disposition's summary.
// An unchanged role name is not proof of identical role identity on a host.
export function verifyApplicationOwnershipMetadata(catalog, disposition, historicalFingerprints) {
 const compared=compareCatalogFingerprints(historicalFingerprints.objects,catalog.objects);
 const roots=indexed(disposition.rows), rows=[];
 for(const row of compared.entries){
  const review=roots.get(key(row));
  assert.ok(review,'matched catalog root has no disposition: '+row.id);
  if(review.classification!=='APP_OWNED_CANDIDATE')continue;
  assert.deepEqual([...review.metadataFields].sort(),[...row.changedFields].sort(),'independent metadata mismatch: '+row.id);
  assert.ok(review.frontier===null||review.frontier==='changed','matched application root has invalid frontier: '+row.id);
  if(row.changedFields.length)assert.equal(review.frontier,'changed','unreviewed metadata delta: '+row.id);
  if(review.frontier===null)continue;
  const changed=new Set(row.changedFields);
  const accessChanges=['owner','extension_name','acl_sha256','security_definer','anon_execute','authenticated_execute','rls','force_rls'].filter(field=>changed.has(field));
  assert.equal(review.reviewerLane==='privilege_or_owner_change',accessChanges.length>0,'privilege lane mismatch: '+row.id);
  rows.push({schema:row.schema,kind:row.kind,id:row.id,ownerNameUnchanged:!changed.has('owner'),accessChanges});
 }
 const matched=new Set(compared.entries.map(key));
 const candidateOnly=disposition.rows.filter(x=>x.classification==='APP_OWNED_CANDIDATE'&&x.frontier==='candidate_only');
 const candidateKeys=new Set(catalog.objects.map(key));
 for(const root of candidateOnly)assert.ok(candidateKeys.has(key(root))&&!matched.has(key(root)),'candidate-only application root overlaps archive: '+root.id);
 assert.equal(rows.length,disposition.rows.filter(x=>x.classification==='APP_OWNED_CANDIDATE'&&x.frontier==='changed').length,'application frontier comparison coverage mismatch');
 return {scope:'matched exact catalog metadata only',counts:{matchedApplicationFrontier:rows.length,noObservedOwnerNameOrAccessChange:rows.filter(x=>!x.accessChanges.length).length,observedOwnerNameOrAccessChange:rows.filter(x=>x.accessChanges.length).length,candidateOnlyApplication:candidateOnly.length},rows:rows.sort(sortByKey),hostRoleIdentityVerified:false,ownershipApproved:false,dependencyClosureApproved:false,retirementApproved:false};
}

// New roots are separately classified by actual access and catalog adjacency.
// These observations never substitute for a callable-body review or host roles.
export function verifyNewApplicationRisk(catalog, disposition, historical) {
 const old=indexed(historical.objects), roots=indexed(catalog.objects), reviewed=indexed(disposition.rows);
 const adjacency=new Map(catalog.archivedAlgorithmRootDependencies.map(row=>[row.identity,row]));
 assert.equal(adjacency.size,catalog.archivedAlgorithmRootDependencies.length,'duplicate adjacency identity');
 const counts={}, rows=[];
 for(const [k,root] of roots){
  if(old.has(k))continue;
  const review=reviewed.get(k);
  assert.ok(review,'missing new disposition: '+root.id);
  assert.equal(review.frontier,'candidate_only');
  if(review.classification!=='APP_OWNED_CANDIDATE')continue;
  assert.equal(review.reviewerLane,'new_candidate');
  assert.equal(root.owner,'postgres');assert.equal(root.extension_name,'');
  for(const flag of flagKeys)assert.equal(review[flag],false);
  assert.ok(Array.isArray(root.acl_grants)&&root.acl_grants.length>0);
  const recipients=new Set();
  for(const g of root.acl_grants){
   assert.ok(Array.isArray(g)&&g.length===4&&g[0]===root.owner&&[root.owner,'service_role'].includes(g[1])&&typeof g[2]==='string'&&g[3]===false,'unexpected new-root grant: '+root.id);
   recipients.add(g[1]);
  }
  assert.ok(recipients.has(root.owner));
  const service=recipients.has('service_role');
  let lane;
  if(root.kind==='function'){
   assert.equal(typeof root.security_definer,'boolean');
   assert.equal(root.anon_execute,false);assert.equal(root.authenticated_execute,false);
   assert.ok(root.acl_grants.every(g=>g[2]==='EXECUTE'));
   lane=(service?'service':'owner')+(root.security_definer?'Definer':'Invoker');
  }else{
   assert.equal(root.kind,'relation');assert.equal(root.relkind,'r');
   assert.equal(root.rls,true);assert.equal(typeof root.force_rls,'boolean');
   lane=service?'serviceRlsRelation':'ownerRlsRelation';
  }
  const edge=adjacency.get(root.id);
  assert.ok(edge&&edge.kind===root.kind,'missing new-root adjacency: '+root.id);
  for(const field of ['incoming_edges','outgoing_edges','managed_incoming','managed_outgoing','unidentified_incoming','unidentified_outgoing'])
   assert.ok(Number.isSafeInteger(edge[field])&&edge[field]>=0,root.id+': '+field);
  for(const field of ['incoming_sha256','outgoing_sha256'])assert.match(edge[field],/^[a-f0-9]{64}$/);
  for(const field of ['managed_incoming','managed_outgoing','unidentified_incoming','unidentified_outgoing'])assert.equal(edge[field],0,root.id+': '+field);
  counts[lane]=(counts[lane]??0)+1;
  rows.push({schema:root.schema,kind:root.kind,id:root.id,lane,incomingEdges:edge.incoming_edges,outgoingEdges:edge.outgoing_edges,forcedRls:root.kind==='relation'?root.force_rls:null});
 }
 assert.equal(rows.length,disposition.counts.reviewLanes.new_candidate??0);
 return {scope:'new application root ACL and archived-algorithm catalog adjacency only',counts,rows:rows.sort(sortByKey),rootsWithIncomingEdges:rows.filter(r=>r.incomingEdges>0).length,rootsWithOutgoingEdges:rows.filter(r=>r.outgoingEdges>0).length,callableBodiesClosed:false,hostRoleIdentityVerified:false,ownershipApproved:false,dependencyClosureApproved:false,retirementApproved:false};
}
