import {test} from "node:test";
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {verifyCandidateInputs} from "./pr359-cba-verify-local-input.mjs";
const sha=b=>createHash("sha256").update(b).digest("hex");
const blob=b=>createHash("sha1").update("blob "+b.length+"\0").update(b).digest("hex");
function fixture(){
 const source=["0001_first.sql","0002_second.sql"],bytes=[Buffer.from("first"),Buffer.from("second")],patched=Buffer.from("first candidate");
 const rows=source.map((original,i)=>({original,originalVersion:original.split("_")[0],localVersion:String(i+1).padStart(14,"0"),localFile:String(i+1).padStart(14,"0")+"_"+original,sha256:sha(bytes[i])}));
 const local=rows.map(r=>r.localFile),localBytes=[patched,bytes[1]];
 const status={status:"CANDIDATE_ONLY",historicalProvenanceApproved:false,releaseAuthorized:false};
 return {mapping:{format:"powerhub-local-replay-version-map-v1",order:"lexical-candidate-not-historical-provenance",releaseAuthorized:false,rows},first:{...status,localFile:local[0],sourceBlob:blob(bytes[0]),originalSha256:sha(bytes[0]),overlaySha256:sha(patched)},additional:{...status,overlays:[]},sourceNames:source,localNames:local,readSource:n=>bytes[source.indexOf(n)],readLocal:n=>localBytes[local.indexOf(n)],localBytes,revision:"a".repeat(40),expectedCount:2};
}
test("binds changed and unchanged files exactly",()=>{const r=verifyCandidateInputs(fixture());assert.deepEqual(r.counts,{total:2,modified:1,unchanged:1});assert.equal(r.releaseAuthorized,false);assert.match(r.orderedInputSha256,/^[a-f0-9]{64}$/);});
test("rejects undeclared local change",()=>{const f=fixture();f.localBytes[1]=Buffer.from("drift");assert.throws(()=>verifyCandidateInputs(f),/undeclared modification/);});
test("rejects modified declared overlay",()=>{const f=fixture();f.localBytes[0]=Buffer.from("drift");assert.throws(()=>verifyCandidateInputs(f),/overlay drift/);});
test("rejects incomplete mapping and extra overlay",()=>{const f=fixture();f.localNames.pop();assert.throws(()=>verifyCandidateInputs(f));const g=fixture();g.additional.overlays.push({...g.first,original:g.mapping.rows[0].original,localVersion:g.mapping.rows[0].localVersion});assert.throws(()=>verifyCandidateInputs(g),/duplicate overlay/);});
