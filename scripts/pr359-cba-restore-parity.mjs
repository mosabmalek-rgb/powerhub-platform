// Read-only comparison of extracted and independently restored metadata.
// Preserve strict parity; report compact field differences instead of a truncated assertion dump.
import assert from "node:assert/strict";
import {isDeepStrictEqual} from "node:util";
import {readFileSync,writeFileSync} from "node:fs";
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
export function compareRestoreMetadata(source,baseline,restored){
 const objects=diff(source.objects,restored.objects,objectKey);
 const baselineDefaults=diff(source.creationDefaults,baseline.creationDefaults,defaultKey);
 const restoredDefaults=diff(source.creationDefaults,restored.creationDefaults,defaultKey);
 const schemasEqual=isDeepStrictEqual(source.schemas,restored.schemas);
 return {objects,objectParityClassification:classifyObjectParity(source.objects,restored.objects),grantDifferenceSummary:summarizeGrantDifferences(source.objects,restored.objects),baselineDefaults,restoredDefaults,schemasEqual,metadataEqual:objects.equal&&restoredDefaults.equal&&schemasEqual,releaseAuthorized:false};
}
if(process.argv[1]&&import.meta.url===pathToFileURL(resolve(process.argv[1])).href){
 assert.equal(process.argv.length,5);
 const [source,restored,reportFile]=process.argv.slice(2);
 const read=(d,n)=>readFileSync(join(d,n));
 const json=(d,n)=>JSON.parse(read(d,n));
 const report=compareRestoreMetadata(json(source,"candidate-catalog.json"),json(restored,"baseline-catalog.json"),json(restored,"catalog.json"));
 const expected=schemaComparisonDigest(read(source,"application-schema.sql")),actual=schemaComparisonDigest(read(restored,"restored.sql"));
 const summary={...report,dumpEqual:expected===actual};
 writeFileSync(reportFile,JSON.stringify(summary,null,2)+"\n",{flag:"wx",mode:0o600});
 // Keep counts independently visible even when detailed lines exceed log limits.
 const concise=d=>({expected:d.expected,observed:d.observed,matched:d.matched,exact:d.exact,missing:d.missing.length,extra:d.extra.length,changed:d.changed.length,byField:d.byField,equal:d.equal});
 console.log("PR359_CBA_INDEPENDENT_RESTORE_METADATA_SUMMARY "+JSON.stringify({objects:concise(report.objects),objectParityClassification:report.objectParityClassification,grantDifferenceSummary:report.grantDifferenceSummary,baselineDefaults:concise(report.baselineDefaults),restoredDefaults:concise(report.restoredDefaults),schemasEqual:report.schemasEqual,dumpEqual:summary.dumpEqual,releaseAuthorized:false}));
 console.log("PR359_CBA_INDEPENDENT_RESTORE_METADATA_REPORT "+JSON.stringify(summary));
 assert.ok(report.metadataEqual,"independent restore metadata mismatch; see field report");
 assert.equal(actual,expected,"independent restore schema or ACL mismatch");
 console.log("PR359_CBA_INDEPENDENT_RESTORE_CATALOG_DDL_ACL_PARITY_PASS; extracted schema scope only");
}
