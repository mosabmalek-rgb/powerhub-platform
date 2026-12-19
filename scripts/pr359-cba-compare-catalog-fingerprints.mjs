// Historical vs local candidate metadata; exact fingerprint algorithm inherited
// from the archived R4 capture, not a security or ownership decision.
import assert from "node:assert/strict";
const hex=/^[a-f0-9]{64}$/;
const key=o=>JSON.stringify([o.schema,o.kind,o.id]);
const common=["owner","extension_name","acl_sha256"];
const fields={function:[...common,"definition_sha256","security_definer","anon_execute","authenticated_execute"],
 relation:[...common,"relkind","rls","force_rls","catalog_structure_sha256","catalog_structure_not_full_ddl"]};
function validate(o){
 assert.ok(o && ["public","private","powerhub_private"].includes(o.schema));
 assert.ok(typeof o.id==="string" && o.id.length>0);
 assert.ok(o.kind==="function"||o.kind==="relation");
 for(const field of fields[o.kind]){
  const value=o[field];
  if(field.endsWith("_sha256"))assert.match(value,hex,field);
  else if(["security_definer","anon_execute","authenticated_execute","rls","force_rls","catalog_structure_not_full_ddl"].includes(field))assert.equal(typeof value,"boolean",field);
  else assert.equal(typeof value,"string",field);
 }
 assert.ok(o.owner.length>0);
 if(o.kind==="relation"){
  assert.ok(["r","p","v","m","S"].includes(o.relkind));
  assert.equal(o.catalog_structure_not_full_ddl,true);
 }
}
function index(rows){
 assert.ok(Array.isArray(rows));
 const map=new Map();
 for(const o of rows){validate(o);assert.ok(!map.has(key(o)),"duplicate fingerprint identity");map.set(key(o),o);}
 return map;
}
export function compareCatalogFingerprints(historical,candidate){
 const old=index(historical),next=index(candidate);
 const summary={matched:0,exact:0,changed:0,functions:{matched:0,exact:0,changed:0},relations:{matched:0,exact:0,changed:0},byField:{}};
 const entries=[];
 for(const [k,o] of old){
  const n=next.get(k);
  if(!n)continue;
  const changedFields=fields[o.kind].filter(f=>o[f]!==n[f]);
  const group=summary[o.kind==="function"?"functions":"relations"];
  summary.matched++;group.matched++;
  if(changedFields.length){summary.changed++;group.changed++;}
  else{summary.exact++;group.exact++;}
  for(const f of changedFields)summary.byField[f]=(summary.byField[f]??0)+1;
  entries.push({schema:o.schema,kind:o.kind,id:o.id,changedFields});
 }
 return {summary,entries,fullRelationDdlProven:false,ownershipApproved:false,releaseAuthorized:false};
}
