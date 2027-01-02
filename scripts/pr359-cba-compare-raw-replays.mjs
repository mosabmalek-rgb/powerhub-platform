// Compare read-only catalogs from two local replays, before draft installation.
import assert from "node:assert/strict";
import {readFileSync,writeFileSync} from "node:fs";
import {isDeepStrictEqual} from "node:util";
import {pathToFileURL} from "node:url";
const scopes=["powerhub_private","private","public"];
export function compareRawReplays(cli,probe){
 function index(c){
  assert.deepEqual(c.schemas,scopes);
  assert.ok(Array.isArray(c.objects)&&c.objects.length>0);
  const m=new Map();
  for(const o of c.objects){
   assert.ok(scopes.includes(o.schema)&&["function","relation"].includes(o.kind)&&typeof o.id==="string"&&o.id.length>0);
   const k=JSON.stringify([o.schema,o.kind,o.id]);
   assert.ok(!m.has(k),"duplicate identity");m.set(k,o);
  }
  return m;
 }
 const a=index(cli),b=index(probe),rows=[];
 let exact=0,changed=0,cliOnly=0,probeOnly=0;
 for(const k of [...new Set([...a.keys(),...b.keys()])].sort()){
  const x=a.get(k),y=b.get(k),o=x??y;
  if(!x){probeOnly++;rows.push({schema:o.schema,kind:o.kind,id:o.id,status:"PROBE_ONLY"});continue;}
  if(!y){cliOnly++;rows.push({schema:o.schema,kind:o.kind,id:o.id,status:"CLI_ONLY"});continue;}
  const fields=[...new Set([...Object.keys(x),...Object.keys(y)])].sort().filter(f=>!isDeepStrictEqual(x[f],y[f]));
  if(!fields.length){exact++;continue;}
  changed++;rows.push({schema:o.schema,kind:o.kind,id:o.id,status:"CHANGED",fields});
 }
 assert.equal(exact+changed+cliOnly,a.size);assert.equal(exact+changed+probeOnly,b.size);
 const globals={};
 for(const k of [...new Set([...Object.keys(cli),...Object.keys(probe)])].sort()){
  if(k!=="objects")globals[k]=isDeepStrictEqual(cli[k],probe[k]);
 }
 return {format:"powerhub-cba-raw-replay-comparison-v1",counts:{cli:a.size,probe:b.size,exact,changed,cliOnly,probeOnly},globalMetadataEqual:globals,rows,
  exactCatalogEqual:changed===0&&cliOnly===0&&probeOnly===0&&Object.values(globals).every(Boolean),
  historicalProvenanceApproved:false,ownershipApproved:false,releaseAuthorized:false};
}
if(process.argv[1]&&import.meta.url===pathToFileURL(process.argv[1]).href){
 assert.equal(process.argv.length,5,"usage: compare CLI.json probe.json report.json");
 const [a,b,out]=process.argv.slice(2),read=p=>JSON.parse(readFileSync(p,"utf8"));
 const report=compareRawReplays(read(a),read(b));
 writeFileSync(out,JSON.stringify(report,null,2)+"\n",{flag:"wx",mode:0o600});
 console.log("PR359_CBA_RAW_REPLAY_COMPARISON "+JSON.stringify({counts:report.counts,exactCatalogEqual:report.exactCatalogEqual,releaseAuthorized:false}));
}
