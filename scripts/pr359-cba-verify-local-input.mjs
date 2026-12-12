// Verify the exact generated local migration input, without executing SQL.
import assert from "node:assert/strict";
import {readFileSync,readdirSync,writeFileSync,realpathSync,existsSync} from "node:fs";
import {join} from "node:path";
import {createHash} from "node:crypto";
import {pathToFileURL} from "node:url";
const sha=b=>createHash("sha256").update(b).digest("hex");
const blob=b=>createHash("sha1").update("blob "+b.length+"\0").update(b).digest("hex");
export function verifyCandidateInputs({mapping,first,additional,sourceNames,localNames,readSource,readLocal,revision,expectedCount=700}){
 assert.match(revision,/^[a-f0-9]{40}$/);
 assert.equal(mapping.format,"powerhub-local-replay-version-map-v1");
 assert.equal(mapping.order,"lexical-candidate-not-historical-provenance");
 assert.equal(mapping.releaseAuthorized,false);
 for(const record of [first,additional]){
  assert.equal(record.status,"CANDIDATE_ONLY");
  assert.equal(record.historicalProvenanceApproved,false);
  assert.equal(record.releaseAuthorized,false);
 }
 assert.equal(mapping.rows.length,expectedCount);
 assert.deepEqual(mapping.rows.map(r=>r.original),[...sourceNames].sort());
 assert.deepEqual(mapping.rows.map(r=>r.localFile),[...localNames].sort());
 const byLocal=new Map();
 const firstRow=mapping.rows.find(r=>r.localFile===first.localFile);
 assert.ok(firstRow,"missing first overlay mapping");
 const overlays=[{...first,original:firstRow.original,localVersion:firstRow.localVersion},...additional.overlays];
 for(const record of overlays){
  assert.match(record.sourceBlob,/^[a-f0-9]{40}$/);
  assert.match(record.originalSha256,/^[a-f0-9]{64}$/);
  assert.match(record.overlaySha256,/^[a-f0-9]{64}$/);
  assert.notEqual(record.originalSha256,record.overlaySha256);
  assert.ok(!byLocal.has(record.localVersion),"duplicate overlay version");
  byLocal.set(record.localVersion,record);
 }
 const rows=mapping.rows.map((r,i)=>{
  assert.match(r.original,/^\d{4,}_[A-Za-z0-9_.-]+\.sql$/);
  assert.equal(r.originalVersion,r.original.split("_")[0]);
  assert.equal(r.localVersion,String(i+1).padStart(14,"0"));
  assert.equal(r.localFile,r.localVersion+"_"+r.original);
  const source=readSource(r.original),local=readLocal(r.localFile);
  const sourceSha256=sha(source),candidateSha256=sha(local);
  assert.equal(sourceSha256,r.sha256,"source drift: "+r.original);
  const overlay=byLocal.get(r.localVersion);
  if(overlay){
   assert.equal(overlay.original,r.original);
   assert.equal(blob(source),overlay.sourceBlob);
   assert.equal(sourceSha256,overlay.originalSha256);
   assert.equal(candidateSha256,overlay.overlaySha256,"overlay drift: "+r.original);
   byLocal.delete(r.localVersion);
  }else assert.equal(candidateSha256,sourceSha256,"undeclared modification: "+r.original);
  return {original:r.original,originalVersion:r.originalVersion,localVersion:r.localVersion,localFile:r.localFile,
   sourceSha256,candidateSha256,disposition:overlay?"DECLARED_LOCAL_OVERLAY":"SOURCE_BYTES_UNCHANGED"};
 });
 assert.equal(byLocal.size,0,"unconsumed overlay");
 const modified=rows.filter(r=>r.disposition==="DECLARED_LOCAL_OVERLAY").length;
 assert.equal(modified,overlays.length);
 return {format:"powerhub-cba-verified-local-input-v1",revision,counts:{total:rows.length,modified,unchanged:rows.length-modified},
  orderedInputSha256:sha(JSON.stringify(rows)),rows,historicalProvenanceApproved:false,ownershipApproved:false,releaseAuthorized:false};
}
if(process.argv[1]&&import.meta.url===pathToFileURL(process.argv[1]).href){
 assert.equal(process.argv.length,3);
 assert.equal(process.env.GITHUB_ACTIONS,"true");
 assert.equal(process.env.GITHUB_REF,"refs/heads/fix/cba-historical-source-repair-20261211");
 const tmp=process.env.RUNNER_TEMP,project=join(tmp,"pr359-cba-local-schema");
 assert.equal(realpathSync(project),project);
 assert.ok(!existsSync(join(project,"supabase",".temp","project-ref")));
 const source=join(process.env.GITHUB_WORKSPACE,"supabase","migrations"),local=join(project,"supabase","migrations");
 const readJson=name=>JSON.parse(readFileSync(join(tmp,name),"utf8"));
 const result=verifyCandidateInputs({mapping:readJson("cba-repaired-version-map.json"),first:readJson("cba-local-overlay-128.json"),additional:readJson("cba-local-overlay-additional.json"),
  sourceNames:readdirSync(source).filter(n=>n.endsWith(".sql")),localNames:readdirSync(local).filter(n=>n.endsWith(".sql")),
  readSource:n=>readFileSync(join(source,n)),readLocal:n=>readFileSync(join(local,n)),revision:process.env.GITHUB_SHA});
 const output=join(tmp,"cba-verified-local-input.json");
 if(process.argv[2]==="capture")writeFileSync(output,JSON.stringify(result,null,2)+"\n",{flag:"wx",mode:0o600});
 else if(process.argv[2]==="recheck")assert.deepEqual(result,readJson("cba-verified-local-input.json"));
 else throw Error("expected capture or recheck");
 console.log("PR359_CBA_EXACT_LOCAL_INPUT_PASS "+JSON.stringify(result.counts)+" digest="+result.orderedInputSha256+"; candidate only");
}
