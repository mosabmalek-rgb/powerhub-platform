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
