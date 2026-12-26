import assert from "node:assert/strict";
import {readFileSync,writeFileSync} from "node:fs";
import {resolve} from "node:path";
import {pathToFileURL} from "node:url";

const symbols=["auth.uid","auth.users","realtime.broadcast_changes","realtime.send","extensions.digest","extensions.gin_trgm_ops"].sort();
const ownKeys=(obj,keys)=>assert.deepEqual(Object.keys(obj??{}).sort(),[...keys].sort(),"unexpected provider fingerprint fields");
export function verifyProviderFingerprint(value){
 ownKeys(value,["format","postgresMajor","extensions","symbols"]);
 assert.equal(value.format,"powerhub-cba-provider-fingerprint-v1");
 assert.ok(Number.isInteger(value.postgresMajor)&&value.postgresMajor>=14,"invalid Postgres major");
 ownKeys(value.extensions,["pg_trgm","pgcrypto"]);
 for(const name of ["pg_trgm","pgcrypto"]){
  const ext=value.extensions[name];
  ownKeys(ext,["schema","version"]);
  assert.equal(ext.schema,"extensions","unexpected extension schema: "+name);
  assert.match(ext.version??"",/^\d+(\.\d+){1,2}$/,"invalid extension version");
 }
 ownKeys(value.symbols,symbols);
 for(const name of symbols){
  const row=value.symbols[name];
  ownKeys(row,["variants","sha256"]);
  assert.ok(Number.isSafeInteger(row.variants)&&row.variants>0,"no provider symbol variants: "+name);
  assert.match(row.sha256??"",/^[0-9a-f]{64}$/,"invalid provider fingerprint");
 }
 return value;
}

export function compareProviderFingerprints(before,after){
 verifyProviderFingerprint(before); verifyProviderFingerprint(after);
 return {
  postgresMajorChanged:before.postgresMajor!==after.postgresMajor,
  changedExtensions:Object.keys(before.extensions).sort().filter(name=>
   before.extensions[name].version!==after.extensions[name].version),
  changedSymbols:symbols.filter(name=>before.symbols[name].sha256!==after.symbols[name].sha256||
   before.symbols[name].variants!==after.symbols[name].variants),
 };
}

export function compareHostedProviderObservation(localRestore,revision,observation){
 verifyLocalProviderRestore(localRestore,revision);
 ownKeys(observation,["format","environment","observedDate","scope","fingerprint","hostedCompatibilityApproved"]);
 assert.equal(observation.format,"powerhub-cba-hosted-provider-observation-v1");
 assert.equal(observation.environment,"powerhub-staging-dr");
 assert.match(observation.observedDate,/^\d{4}-\d{2}-\d{2}$/);
 assert.equal(observation.scope,"read-only catalog observation; not a compatibility decision");
 assert.equal(observation.hostedCompatibilityApproved,false);
 return {environment:observation.environment,observedDate:observation.observedDate,
  ...compareProviderFingerprints(localRestore.after,observation.fingerprint),
  hostedCompatibilityApproved:false};
}
const unchanged={postgresMajorChanged:false,changedExtensions:[],changedSymbols:[]};
export function verifyLocalProviderRestore(evidence,revision){
 ownKeys(evidence,["format","revision","scope","before","after","hostedCompatibilityApproved"]);
 assert.equal(evidence.format,"powerhub-cba-provider-restore-v1");
 assert.match(revision??"",/^[a-f0-9]{40}$/);
 assert.equal(evidence.revision,revision,"stale provider evidence");
 assert.equal(evidence.scope,"independent disposable restore only");
 assert.equal(evidence.hostedCompatibilityApproved,false);
 assert.deepEqual(compareProviderFingerprints(evidence.before,evidence.after),unchanged,"provider changed during restore");
 return evidence;
}

if(process.argv[1]&&pathToFileURL(resolve(process.argv[1])).href===import.meta.url){
 const [baseline,observed,destination]=process.argv.slice(2);
 assert.ok(baseline&&observed&&(process.argv.length===4||process.argv.length===5));
 const load=file=>JSON.parse(readFileSync(file,"utf8"));
 const before=load(baseline),after=load(observed);
 const comparison=compareProviderFingerprints(before,after);
 if(!destination){
  console.log(JSON.stringify({...comparison,hostedCompatibilityApproved:false}));
  if(comparison.postgresMajorChanged||comparison.changedExtensions.length||comparison.changedSymbols.length)process.exitCode=1;
 }else{
  const revision=process.env.GITHUB_SHA;
  const evidence=verifyLocalProviderRestore({format:"powerhub-cba-provider-restore-v1",revision,
   scope:"independent disposable restore only",before,after,hostedCompatibilityApproved:false},revision);
  writeFileSync(destination,JSON.stringify(evidence,null,2)+"\n",{flag:"wx",mode:0o600});
 }
}
