// Compare two immutable, independently generated local candidate catalogs.
import assert from "node:assert/strict";
import {readFileSync,writeFileSync} from "node:fs";
import {isDeepStrictEqual} from "node:util";
import {pathToFileURL} from "node:url";
import {createHash} from "node:crypto";
const emptyDigest=createHash("sha256").update("").digest("hex");
const index=(rows,key)=>{assert.ok(Array.isArray(rows));const out=new Map();for(const row of rows){assert.ok(typeof row[key]==="string"&&row[key]);assert.ok(!out.has(row[key]),"duplicate identity");out.set(row[key],row);}return out;};
function prepare(c,e){
 assert.deepEqual(c.schemas,["powerhub_private","private","public"]);
 assert.ok(["cba-raw-incoming-dependency-evidence-v1","cba-raw-incoming-dependency-evidence-v2"].includes(e.format));
 assert.equal(e.releaseAuthorized,false);
 const objects=index(c.objects,"id"),deps=index(c.archivedAlgorithmRootDependencies,"identity"),observed=index(e.rows,"identity");
 assert.ok(objects.size>0);
 assert.deepEqual([...objects.keys()].sort(),[...deps.keys()].sort());
 for(const id of observed.keys())assert.ok(objects.has(id),"unknown dependency root");
 for(const [id,d] of deps){
  let row=observed.get(id);
  if(!row&&e.format.endsWith("-v1")){
   assert.equal(d.incoming_edges,0,id);assert.equal(d.incoming_sha256,emptyDigest,id);
   row={identity:id,edge_count:0,verified_toast_edges:0,raw_sha256:emptyDigest,structural_sha256:emptyDigest};
   observed.set(id,row);
  }
  assert.ok(row,"missing dependency root "+id);
  assert.equal(row.edge_count,d.incoming_edges,id);assert.equal(row.raw_sha256,d.incoming_sha256,id);
  assert.match(row.structural_sha256,/^[a-f0-9]{64}$/);
  assert.ok(Number.isSafeInteger(row.verified_toast_edges)&&row.verified_toast_edges>=0&&row.verified_toast_edges<=row.edge_count);
  if(row.verified_toast_edges===0)assert.equal(row.raw_sha256,row.structural_sha256);
 }
 return {objects,deps,observed};
}
export function compare(cli,cliEvidence,probe,probeEvidence){
 const a=prepare(cli,cliEvidence),b=prepare(probe,probeEvidence),rows=[];
 const ids=[...new Set([...a.objects.keys(),...b.objects.keys()])].sort();
 for(const id of ids){
  const x=a.objects.get(id),y=b.objects.get(id);
  if(!x||!y){rows.push({id,schema:(x??y).schema,kind:(x??y).kind,status:x?"CLI_ONLY":"PROBE_ONLY"});continue;}
  const d=a.deps.get(id),e=b.deps.get(id),m=a.observed.get(id),n=b.observed.get(id);
  const metadataFields=[...new Set([...Object.keys(x),...Object.keys(y)])].sort().filter(k=>!isDeepStrictEqual(x[k],y[k]));
  const dependencyFields=[...new Set([...Object.keys(d),...Object.keys(e)])].sort().filter(k=>!isDeepStrictEqual(d[k],e[k]));
  // Only verified TOAST identity normalization is permitted. All other differences remain open.
  const toastOnly=dependencyFields.length===1&&dependencyFields[0]==="incoming_sha256"&&m.verified_toast_edges>0&&m.verified_toast_edges===n.verified_toast_edges&&m.structural_sha256===n.structural_sha256;
  const status=metadataFields.length===0&&dependencyFields.length===0?"EXACT":metadataFields.length===0&&toastOnly?"VERIFIED_TOAST_ONLY":"REVIEW_REQUIRED";
  rows.push({id,schema:x.schema,kind:x.kind,status,metadataFields,dependencyFields,verifiedToastNormalization:toastOnly});
 }
 const counts={total:ids.length,cli:a.objects.size,probe:b.objects.size};
 for(const status of ["EXACT","VERIFIED_TOAST_ONLY","REVIEW_REQUIRED","CLI_ONLY","PROBE_ONLY"])counts[status]=rows.filter(r=>r.status===status).length;
 assert.equal(counts.EXACT+counts.VERIFIED_TOAST_ONLY+counts.REVIEW_REQUIRED+counts.CLI_ONLY+counts.PROBE_ONLY,counts.total);
 const globalEqual=Object.fromEntries([...new Set([...Object.keys(cli),...Object.keys(probe)])].filter(k=>!["objects","archivedAlgorithmRootDependencies"].includes(k)).sort().map(k=>[k,isDeepStrictEqual(cli[k],probe[k])]));
 return {format:"powerhub-cba-cross-replay-reconciliation-v1",counts,globalEqual,rows,
  rawCatalogEqual:counts.EXACT===counts.total&&Object.values(globalEqual).every(Boolean),
  normalizedRootParity:counts.EXACT+counts.VERIFIED_TOAST_ONLY===counts.total&&Object.values(globalEqual).every(Boolean),
  historicalProvenanceApproved:false,ownershipApproved:false,releaseAuthorized:false};
}
if(process.argv[1]&&import.meta.url===pathToFileURL(process.argv[1]).href){
 assert.equal(process.argv.length,9);
 const [cli,ce,cr,probe,pe,pr,out]=process.argv.slice(2);
 const read=p=>JSON.parse(readFileSync(p,"utf8"));
 assert.equal(readFileSync(cr,"utf8").trim(),"57d4421b224777cb334f6e7ca8111e0c90fb38bf");
 assert.equal(readFileSync(pr,"utf8").trim(),"a23924811d39d2d2cb6c5b954be66b7164c4fda1");
 const r=compare(read(cli),read(ce),read(probe),read(pe));
 const report={...r,sources:{cli:{run:49024283436,revision:readFileSync(cr,"utf8").trim()},probe:{run:49022590885,revision:readFileSync(pr,"utf8").trim()}}};
 writeFileSync(out,JSON.stringify(report,null,2)+"\n",{flag:"wx",mode:0o600});
 console.log("PR359_CBA_CROSS_REPLAY_RECONCILIATION "+JSON.stringify({counts:r.counts,globalEqual:r.globalEqual,normalizedRootParity:r.normalizedRootParity,releaseAuthorized:false}));
}
