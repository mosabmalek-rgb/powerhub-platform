// Compare independently extracted candidate packages; never execute or rewrite SQL.
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {readFileSync, readdirSync, lstatSync} from "node:fs";
import {join, resolve} from "node:path";
import {pathToFileURL} from "node:url";
const names=["application-schema.sql","candidate-catalog.json","candidate-identity-comparison.json","manifest.txt","public-schema.sql","source-inventory.json"];
const hash=x=>createHash("sha256").update(x).digest("hex");
const sha=/^[a-f0-9]{40}$/;
// Only the pg_dump transport wrapper may differ. Keep original bytes on disk,
// reject any extra marker, and do not normalize SQL body, ACL, or whitespace.
export function schemaComparisonDigest(bytes) {
  const sql=bytes.toString("utf8");
  assert.ok(Buffer.from(sql,"utf8").equals(bytes),"invalid UTF-8 dump");
  const lines=sql.split("\n");
  const starts=[],ends=[];
  for(let i=0;i<lines.length;i++){
    if(lines[i].startsWith("\\restrict ")) starts.push(i);
    if(lines[i].startsWith("\\unrestrict ")) ends.push(i);
  }
  assert.deepEqual(starts,[4],"unexpected pg_dump restriction header");
  assert.equal(ends.length,1,"unexpected pg_dump restriction footer");
  const end=ends[0];
  assert.ok(end>4 && lines.slice(end+1).every(x=>x===""),"nonempty footer");
  assert.equal(lines[0],"--");
  assert.equal(lines[1],"-- PostgreSQL database dump");
  assert.ok(lines.slice(Math.max(0,end-6),end).includes("-- PostgreSQL database dump complete"),"missing dump completion");
  const m=/^\\restrict ([A-Za-z0-9]+)$/.exec(lines[4]);
  assert.ok(m && lines[end]==="\\unrestrict "+m[1],"mismatched restriction key");
  lines[4]="\\restrict <comparison-only>";
  lines[end]="\\unrestrict <comparison-only>";
  return hash(Buffer.from(lines.join("\n"),"utf8"));
}
function load(dir){
  assert.deepEqual(readdirSync(dir).sort(),["SHA256SUMS",...names].sort(),"unexpected package files");
  for(const n of ["SHA256SUMS",...names]) assert.ok(lstatSync(join(dir,n)).isFile(),"non-regular package entry");
  const files=Object.fromEntries(names.map(n=>[n,readFileSync(join(dir,n))]));
  const entries=new Map();
  for(const line of readFileSync(join(dir,"SHA256SUMS"),"utf8").trimEnd().split("\n")){
    const m=/^([a-f0-9]{64})  ([a-zA-Z0-9.-]+)$/.exec(line);
    assert.ok(m && names.includes(m[2]) && !entries.has(m[2]),"invalid checksum entry");
    entries.set(m[2],m[1]);
  }
  assert.equal(entries.size,names.length);
  for(const n of names)assert.equal(hash(files[n]),entries.get(n),"package checksum mismatch: "+n);
  const json=n=>JSON.parse(files[n].toString("utf8"));
  const source=json("source-inventory.json"), identities=json("candidate-identity-comparison.json");
  assert.match(source.revision,sha);
  assert.equal(source.releaseAuthorized,false);
  assert.equal(source.candidateOnly,true);
  assert.equal(identities.revision,source.revision);
  assert.equal(identities.ownershipApproved,false);
  assert.equal(identities.releaseAuthorized,false);
  const manifest=files["manifest.txt"].toString("utf8").split("\n");
  for(const line of ["commit="+source.revision,"release_authorized=false","historical_replay_accepted=false"])assert.ok(manifest.includes(line));
  assert.equal(source.migrations.length,700);
  assert.equal(source.counts.datedMigrationFiles,624);
  assert.equal(source.candidateInputs.length,source.counts.candidateInputs);
  return {files,source,identities};
}
export function comparePackages(first,second){
  assert.notEqual(resolve(first),resolve(second),"two package directories required");
  const a=load(first),b=load(second);
  assert.deepEqual(a.source.migrations,b.source.migrations,"migration provenance differs");
  assert.deepEqual(a.source.candidateInputs,b.source.candidateInputs,"build provenance differs");
  const digests={};
  for(const n of ["public-schema.sql","application-schema.sql"]){
    const x=schemaComparisonDigest(a.files[n]),y=schemaComparisonDigest(b.files[n]);
    assert.equal(x,y,"schema body differs: "+n);
    digests[n]=x;
  }
  assert.ok(a.files["candidate-catalog.json"].equals(b.files["candidate-catalog.json"]),"catalog differs");
  const {revision:ra,sourceReview:sa,...ia}=a.identities,{revision:rb,sourceReview:sb,...ib}=b.identities;
  assert.deepEqual(ia,ib,"identity comparison differs");
  return {format:"powerhub-cba-extraction-comparison-v1",revisions:[ra,rb],digests,catalogSha256:hash(a.files["candidate-catalog.json"]),counts:a.identities.counts,matchingInputs:a.source.candidateInputs.length,extractionParity:true,sourceReferenceParity:JSON.stringify(sa)===JSON.stringify(sb),independentRestoreProven:false,ownershipApproved:false,releaseAuthorized:false};
}
if(process.argv[1] && import.meta.url===pathToFileURL(resolve(process.argv[1])).href){
  assert.equal(process.argv.length,4,"two extracted package directories required");
  console.log(JSON.stringify(comparePackages(process.argv[2],process.argv[3]),null,2));
}
