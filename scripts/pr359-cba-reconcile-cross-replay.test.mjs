import {test} from "node:test";
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {compare} from "./pr359-cba-reconcile-cross-replay.mjs";
const sha=x=>createHash("sha256").update(x).digest("hex");
const mk=(raw="",structural=raw,toast=0,owner="postgres")=>[
 {schemas:["powerhub_private","private","public"],objects:[{id:"f()",kind:"function",schema:"public",owner}],archivedAlgorithmRootDependencies:[{identity:"f()",incoming_edges:raw?1:0,incoming_sha256:sha(raw),outgoing_sha256:sha("")}],creationDefaults:[]},
 {format:"cba-raw-incoming-dependency-evidence-v2",releaseAuthorized:false,rows:[{identity:"f()",edge_count:raw?1:0,raw_sha256:sha(raw),structural_sha256:sha(structural),verified_toast_edges:toast}]}
];
test("v1 omits only a verified empty dependency root",()=>{const a=mk(),b=mk();b[1].format="cba-raw-incoming-dependency-evidence-v1";b[1].rows=[];assert.equal(compare(...a,...b).rawCatalogEqual,true);});
test("verified toast-only difference is not raw equality",()=>{const r=compare(...mk("a","same",1),...mk("b","same",1));assert.equal(r.counts.VERIFIED_TOAST_ONLY,1);assert.equal(r.normalizedRootParity,true);assert.equal(r.rawCatalogEqual,false);assert.equal(r.releaseAuthorized,false);});
test("different metadata remains review required even with verified toast",()=>assert.equal(compare(...mk("a","same",1),...mk("b","same",1,"other")).counts.REVIEW_REQUIRED,1));
test("nonempty missing evidence fails",()=>{const b=mk("a");b[1].format="cba-raw-incoming-dependency-evidence-v1";b[1].rows=[];assert.throws(()=>compare(...mk("a"),...b));});
test("unknown raw dependency remains review required",()=>assert.equal(compare(...mk("a"),...mk("b")).counts.REVIEW_REQUIRED,1));
test("global changes remain separate",()=>{const b=mk();b[0].creationDefaults=[{role:"postgres"}];const r=compare(...mk(),...b);assert.equal(r.normalizedRootParity,false);assert.equal(r.globalEqual.creationDefaults,false);});
