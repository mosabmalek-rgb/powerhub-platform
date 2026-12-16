// Read-only comparison of extracted and independently restored metadata.
// Preserve strict parity; report compact field differences instead of a truncated assertion dump.
import assert from "node:assert/strict";
import {isDeepStrictEqual} from "node:util";
import {readFileSync,writeFileSync} from "node:fs";
import {createHash} from "node:crypto";
import {join,resolve} from "node:path";
import {pathToFileURL} from "node:url";
import {schemaComparisonDigest} from "./pr359-cba-compare-schema-packages.mjs";
function index(rows,key){
 assert.ok(Array.isArray(rows));
 const m=new Map();
 for(const row of rows){const id=key(row);assert.ok(!m.has(id),"duplicate metadata identity");m.set(id,row);}
 return m;
}
function diff(a,b,key){
 const left=index(a,key),right=index(b,key);
 const missing=[],extra=[],changed=[],byField={};
 for(const [id,row] of left){
  if(!right.has(id)){missing.push(id);continue;}
  const other=right.get(id);
  const fields=[...new Set([...Object.keys(row),...Object.keys(other)])].filter(f=>!isDeepStrictEqual(row[f],other[f])).sort();
  if(fields.length){changed.push({id,fields});for(const f of fields)byField[f]=(byField[f]??0)+1;}
 }
 for(const id of right.keys())if(!left.has(id))extra.push(id);
 return {expected:left.size,observed:right.size,matched:left.size-missing.length,
  exact:left.size-missing.length-changed.length,missing,extra,changed,byField,
  equal:missing.length===0&&extra.length===0&&changed.length===0};
}
const objectKey=o=>{assert.ok(o&&typeof o.schema==="string"&&typeof o.kind==="string"&&typeof o.id==="string");return JSON.stringify([o.schema,o.kind,o.id]);};
const defaultKey=o=>{assert.ok(o&&typeof o.role==="string"&&typeof o.scope==="string"&&typeof o.objectType==="string");return JSON.stringify([o.role,o.scope,o.objectType]);};
// This additional comparison never substitutes for exact acceptance. Raw ACLs,
// including NULL versus explicit ACL, remain part of the original strict gate.
export function classifyObjectParity(source,restored){
 const prior=index(source,objectKey),next=index(restored,objectKey);
 const counts={matched:0,strictEqual:0,normalizedOnly:0,substantiveOrUnresolved:0};
 for(const [key,a] of prior){
  const b=next.get(key);
  if(!b)continue;
  counts.matched++;
  if(isDeepStrictEqual(a,b)){counts.strictEqual++;continue;}
  const hasEvidence=o=>/^[a-f0-9]{64}$/.test(o.normalized_acl_sha256??"")&&
    (o.kind!=="relation"||/^[a-f0-9]{64}$/.test(o.normalized_catalog_structure_sha256??""));
  if(!hasEvidence(a)||!hasEvidence(b)){counts.substantiveOrUnresolved++;continue;}
  const normalize=o=>{
   const {acl_sha256,acl_is_null,catalog_structure_sha256,...retained}=o;
   return retained;
  };
  if(isDeepStrictEqual(normalize(a),normalize(b)))counts.normalizedOnly++;
  else counts.substantiveOrUnresolved++;
 }
 return counts;
}
// Summarize differences in object grant tuples without emitting SQL, role
// names, or object names in this additional report. All raw comparisons remain.
export function summarizeGrantDifferences(source,restored){
 const prior=index(source,objectKey),next=index(restored,objectKey);
 const counts={matched:0,missingEvidence:0,equal:0,different:0,missingTuples:0,extraTuples:0};
 const byPrivilege={};
 for(const [key,a] of prior){
  const b=next.get(key);
  if(!b)continue;
  counts.matched++;
  if(!Array.isArray(a.acl_grants)||!Array.isArray(b.acl_grants)){counts.missingEvidence++;continue;}
  const validate=rows=>{
   const result=new Map();
   for(const row of rows){
    assert.ok(Array.isArray(row)&&row.length===4&&row.slice(0,3).every(v=>typeof v==="string"&&v.length>0)&&typeof row[3]==="boolean","invalid ACL tuple");
    const k=JSON.stringify(row);assert.ok(!result.has(k),"duplicate ACL tuple");result.set(k,row);
   }
   return result;
  };
  const left=validate(a.acl_grants),right=validate(b.acl_grants);
  const missing=[...left].filter(([k])=>!right.has(k)),extra=[...right].filter(([k])=>!left.has(k));
  if(!missing.length&&!extra.length){counts.equal++;continue;}
  counts.different++;
  for(const [side,rows] of [["missing",missing],["extra",extra]]){
   counts[side+"Tuples"]+=rows.length;
   for(const [,row] of rows){
    const label=a.kind+":"+row[2]+":"+(row[3]?"grantable":"not_grantable");
    byPrivilege[label]??={missing:0,extra:0};byPrivilege[label][side]++;
   }
  }
 }
 return {...counts,byPrivilege};
}
// The 20260922151000 legacy-package migration drops plan on both relations.
 // Keep raw attnum evidence. A logical hash is diagnostic only; require
 // matching live order and exactly one historical removed slot before
 // characterizing these differences as a reviewed layout compaction.
export function summarizeReviewedColumnLayouts(source,restored){
 const left=index(source??[],objectKey),right=index(restored??[],objectKey);
 const reviewed=new Set(["public.tenants#r","public.tenant_subscriptions#r"]);
 const rows=[];
 for(const [key,a] of left){
   assert.ok(a.schema==="public"&&a.kind==="relation"&&reviewed.has(a.id),"unexpected reviewed layout");
   const b=right.get(key);
   const verify=x=>{
     assert.ok(Array.isArray(x.slots)&&x.slots.length>0,"missing layout slots");
     for(const [i,s] of x.slots.entries()){
       assert.equal(s.number,i+1,"noncontiguous physical slots");
       assert.equal(typeof s.dropped,"boolean");
       assert.ok(s.dropped?s.name===null:typeof s.name==="string"&&s.name.length>0,"invalid layout slot");
     }
     const live=x.slots.filter(s=>!s.dropped).map(s=>s.name);
     assert.equal(new Set(live).size,live.length,"duplicate live column");
     return {live,dropped:x.slots.filter(s=>s.dropped).length};
   };
   const x=verify(a),y=b?verify(b):null;
   rows.push({id:a.id,sourceDropped:x.dropped,restoredDropped:y?.dropped??null,
     liveOrderEqual:!!y&&isDeepStrictEqual(x.live,y.live),
     physicalEqual:!!b&&isDeepStrictEqual(a.slots,b.slots),
     reviewedCompaction:!!y&&x.dropped===1&&y.dropped===0&&isDeepStrictEqual(x.live,y.live)});
 }
 assert.ok([...right.keys()].every(k=>left.has(k)),"unexpected restored layout identity");
 return rows;
}
// Read-only, non-authorizing dump comparison. Never remove or accept any
// SQL section; report hashes rather than function bodies or SQL contents.
export function summarizeDumpSections(source,restored){
 const digest=x=>createHash("sha256").update(x).digest("hex");
 const parse=bytes=>{
   const whole=schemaComparisonDigest(bytes);
   const lines=bytes.toString("utf8").split("\n");
   lines[4]="\\restrict <comparison-only>";
   const footer=lines.findIndex(l=>l.startsWith("\\unrestrict "));
   lines[footer]="\\unrestrict <comparison-only>";
   const headings=[];
   for(let i=1;i<lines.length-1;i++){
     const m=/^-- Name: .+; Type: ([A-Z ]+); Schema: .+; Owner: .+$/.exec(lines[i]);
     if(m&&lines[i-1]==="--"&&lines[i+1]==="--")headings.push({id:lines[i],type:m[1],start:i-1});
   }
   assert.ok(headings.length>0,"no pg_dump object headings");
   const complete=lines.lastIndexOf("-- PostgreSQL database dump complete");
   assert.ok(complete>headings.at(-1).start&&complete<footer,"invalid dump completion boundary");
   const sections=[{id:"<header>",type:"HEADER",start:0},...headings,
     {id:"<footer>",type:"FOOTER",start:complete-1}];
   const mapped=new Map();
   for(const [i,s] of sections.entries()){
     assert.ok(!mapped.has(s.id),"duplicate pg_dump section heading");
     const end=sections[i+1]?.start??lines.length;
     mapped.set(s.id,{type:s.type,sha256:digest(lines.slice(s.start,end).join("\n"))});
   }
   return {whole,mapped,order:[...mapped.keys()]};
 };
 const left=parse(source),right=parse(restored);
 const counts={matched:0,exact:0,changed:0,missing:0,extra:0};
 const differences=[],byType={};
 const mark=(side,id,s,other)=>{
   counts[side]++;
   byType[s.type]??={changed:0,missing:0,extra:0};
   byType[s.type][side]++;
   differences.push({kind:side,type:s.type,sectionSha256:digest(id),
     sourceSha256:side==="extra"?null:s.sha256,
     restoredSha256:side==="extra"?s.sha256:other?.sha256??null});
 };
 for(const [id,s] of left.mapped){
   const r=right.mapped.get(id);
   if(!r){mark("missing",id,s);continue}
   counts.matched++;
   if(s.sha256===r.sha256)counts.exact++;
   else mark("changed",id,s,r);
 }
 for(const [id,s] of right.mapped)if(!left.mapped.has(id))mark("extra",id,s);
 const commonOrderEqual=isDeepStrictEqual(left.order.filter(id=>right.mapped.has(id)),
   right.order.filter(id=>left.mapped.has(id)));
 return {sourceSections:left.mapped.size,restoredSections:right.mapped.size,...counts,
   commonOrderEqual,sourceSha256:left.whole,restoredSha256:right.whole,
   dumpEqual:left.whole===right.whole,byType,differences,releaseAuthorized:false};
}
export function compareRestoreMetadata(source,baseline,restored){
 const objects=diff(source.objects,restored.objects,objectKey);
 const baselineDefaults=diff(source.creationDefaults,baseline.creationDefaults,defaultKey);
 const restoredDefaults=diff(source.creationDefaults,restored.creationDefaults,defaultKey);
 const schemasEqual=isDeepStrictEqual(source.schemas,restored.schemas);
 const reviewedColumnLayouts=summarizeReviewedColumnLayouts(source.reviewedColumnLayouts,restored.reviewedColumnLayouts);
 const classification=classifyObjectParity(source.objects,restored.objects);
 // Normalized-only comparisons of the two reviewed relations require both
 // layout observations. Absent evidence is not evidence of equivalence.
 const requiredLayouts=new Set(["public.tenants#r","public.tenant_subscriptions#r"]);
 const layoutById=new Map(reviewedColumnLayouts.map(r=>[r.id,r]));
 for(const a of source.objects){
   if(a.schema!=="public"||a.kind!=="relation"||!requiredLayouts.has(a.id))continue;
   const b=restored.objects.find(o=>objectKey(o)===objectKey(a));
   if(b&&classifyObjectParity([a],[b]).normalizedOnly===1&&!layoutById.has(a.id)){
     classification.normalizedOnly--;classification.substantiveOrUnresolved++;
   }
 }
 // Fail closed for a normalized-only layout difference unless its physical
 // change matches the independently recorded source-reviewed removal.
 for(const row of reviewedColumnLayouts){
   if(row.physicalEqual||row.reviewedCompaction)continue;
   const a=source.objects.find(o=>o.id===row.id&&o.schema==="public"&&o.kind==="relation");
   const b=restored.objects.find(o=>o.id===row.id&&o.schema==="public"&&o.kind==="relation");
   if(a&&b&&classifyObjectParity([a],[b]).normalizedOnly===1){
     classification.normalizedOnly--;classification.substantiveOrUnresolved++;
   }
 }
 return {objects,objectParityClassification:classification,grantDifferenceSummary:summarizeGrantDifferences(source.objects,restored.objects),reviewedColumnLayouts,baselineDefaults,restoredDefaults,schemasEqual,metadataEqual:objects.equal&&restoredDefaults.equal&&schemasEqual,releaseAuthorized:false};
}
// Exact catalog-recorded root edges to provider schemas, independently checked
// against each side's raw adjacency counts. Child edges remain a separate gate.
export function compareManagedRootEdges(source,restored){
 const managed=new Set(["auth","storage","realtime","vault","extensions","cron","net","supabase_migrations","supabase_functions"]);
 const validate=catalog=>{
  const roots=index(catalog.objects,o=>o.id);
  const summary=index(catalog.archivedAlgorithmRootDependencies,o=>o.identity);
  assert.deepEqual([...roots.keys()].sort(),[...summary.keys()].sort(),"managed root coverage mismatch");
  assert.ok(Array.isArray(catalog.managedRootDependencyEdges),"managed root edges missing");
  const totals=new Map(),groups=new Set();
  for(const row of catalog.managedRootDependencyEdges){
   assert.ok(roots.has(row.identity)&&["incoming","outgoing"].includes(row.direction)&&managed.has(row.peerSchema),"invalid managed root edge");
   assert.ok(row.peer&&row.peer.peer_schema===row.peerSchema&&typeof row.peer.peer_identity==="string"&&row.peer.peer_identity.length>0,"invalid managed peer");
   assert.ok(Number.isSafeInteger(row.multiplicity)&&row.multiplicity>0,"invalid managed edge multiplicity");
   const id=JSON.stringify([row.identity,row.direction,row.peerSchema,row.peer]);
   assert.ok(!groups.has(id),"duplicate managed edge");groups.add(id);
   const k=JSON.stringify([row.identity,row.direction]);totals.set(k,(totals.get(k)??0)+row.multiplicity);
  }
  for(const [id,row] of summary)for(const dir of ["incoming","outgoing"])
   assert.equal(totals.get(JSON.stringify([id,dir]))??0,row["managed_"+dir],"managed adjacency count mismatch: "+id);
  return catalog.managedRootDependencyEdges;
 };
 const before=validate(source),after=validate(restored);
 const changes=diff(before,after,r=>JSON.stringify([r.identity,r.direction,r.peerSchema,r.peer]));
 return {...changes,sourceRoots:new Set(before.map(r=>r.identity)).size,
  restoredRoots:new Set(after.map(r=>r.identity)).size,
  sourceEdges:before.reduce((sum,r)=>sum+r.multiplicity,0),
  restoredEdges:after.reduce((sum,r)=>sum+r.multiplicity,0),
  providerSchemaOwnershipApproved:false,releaseAuthorized:false};
}
if(process.argv[1]&&import.meta.url===pathToFileURL(resolve(process.argv[1])).href){
 assert.equal(process.argv.length,5);
 const [source,restored,reportFile]=process.argv.slice(2);
 const read=(d,n)=>readFileSync(join(d,n));
 const json=(d,n)=>JSON.parse(read(d,n));
 const sourceCatalog=json(source,"candidate-catalog.json"),restoredCatalog=json(restored,"catalog.json");
 const report=compareRestoreMetadata(sourceCatalog,json(restored,"baseline-catalog.json"),restoredCatalog);
 const managedChildren=sourceCatalog.managedChildDependencyEdges;
 assert.ok(Array.isArray(managedChildren)&&managedChildren.length>0,"managed child dependency evidence missing");
 const rootIds=new Set(sourceCatalog.objects.filter(o=>o.kind==="relation").map(o=>o.id));
 const groups=new Set();
 for(const row of managedChildren){
   assert.ok(rootIds.has(row.identity),"unknown managed child relation");
   assert.ok(Number.isSafeInteger(row.multiplicity)&&row.multiplicity>0);
   assert.ok(["auth","storage","realtime","vault","extensions","cron","net","supabase_migrations","supabase_functions"].includes(row.edge.peerSchema));
   assert.ok(row.edge.childIdentity&&row.edge.peerIdentity);
   const key=JSON.stringify([row.identity,row.edge]);
   assert.ok(!groups.has(key),"duplicate managed child group");
   groups.add(key);
 }
 const managedChildDependencyParity=isDeepStrictEqual(managedChildren,restoredCatalog.managedChildDependencyEdges);
 report.managedChildDependencyParity={equal:managedChildDependencyParity,
   sourceGroups:managedChildren.length,restoredGroups:restoredCatalog.managedChildDependencyEdges?.length??0,
   sourceRoots:new Set(managedChildren.map(row=>row.identity)).size,
   sourceEdges:managedChildren.reduce((sum,row)=>sum+row.multiplicity,0)};
 report.managedRootDependencyParity=compareManagedRootEdges(sourceCatalog,restoredCatalog);
 report.metadataEqual=report.metadataEqual&&managedChildDependencyParity&&report.managedRootDependencyParity.equal;
 console.log("PR359_CBA_MANAGED_ROOT_DEPENDENCY_PARITY "+JSON.stringify(report.managedRootDependencyParity));
 console.log("PR359_CBA_MANAGED_CHILD_DEPENDENCY_PARITY "+JSON.stringify(report.managedChildDependencyParity));
 const sourceDump=read(source,"application-schema.sql"),restoredDump=read(restored,"restored.sql");
 const expected=schemaComparisonDigest(sourceDump),actual=schemaComparisonDigest(restoredDump);
 // Diagnostic failures cannot turn an existing strict failure into success.
 let dumpSections;
 try {dumpSections=summarizeDumpSections(sourceDump,restoredDump);}
 catch {dumpSections={available:false,reason:"section comparison could not be established",releaseAuthorized:false};}
 const summary={...report,dumpEqual:expected===actual,dumpSections};
 writeFileSync(reportFile,JSON.stringify(summary,null,2)+"\n",{flag:"wx",mode:0o600});
 // Keep counts independently visible even when detailed lines exceed log limits.
 const concise=d=>({expected:d.expected,observed:d.observed,matched:d.matched,exact:d.exact,missing:d.missing.length,extra:d.extra.length,changed:d.changed.length,byField:d.byField,equal:d.equal});
 console.log("PR359_CBA_INDEPENDENT_RESTORE_METADATA_SUMMARY "+JSON.stringify({objects:concise(report.objects),objectParityClassification:report.objectParityClassification,grantDifferenceSummary:report.grantDifferenceSummary,reviewedColumnLayouts:report.reviewedColumnLayouts,baselineDefaults:concise(report.baselineDefaults),restoredDefaults:concise(report.restoredDefaults),schemasEqual:report.schemasEqual,dumpEqual:summary.dumpEqual,releaseAuthorized:false}));
 const {differences,...dumpSectionSummary}=dumpSections;
 console.log("PR359_CBA_INDEPENDENT_RESTORE_DUMP_SECTION_SUMMARY "+JSON.stringify(dumpSectionSummary));
 console.log("PR359_CBA_INDEPENDENT_RESTORE_METADATA_REPORT "+JSON.stringify({...summary,dumpSections:dumpSectionSummary}));
 assert.ok(report.metadataEqual,"independent restore metadata mismatch; see field report");
 assert.equal(actual,expected,"independent restore schema or ACL mismatch");
 console.log("PR359_CBA_INDEPENDENT_RESTORE_CATALOG_DDL_ACL_PARITY_PASS; extracted schema scope only");
}
