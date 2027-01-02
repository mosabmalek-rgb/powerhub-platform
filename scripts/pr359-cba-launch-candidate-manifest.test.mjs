import test from "node:test";
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {createHash} from "node:crypto";
import {extractLaunchLanePins,bindLaunchCandidate,validatePreparedBoundary} from "./pr359-cba-launch-candidate-manifest.mjs";
import {reviewedLaunchOrigin} from "./pr359-cba-clean-launch-origin-check.mjs";
const path="supabase/tests/pr359_cba_repaired_peer_prepare_kernel.sql",kernel=readFileSync(new URL("../"+path,import.meta.url),"utf8");
const revision="a".repeat(40),hash=createHash("sha256").update(kernel).digest("hex");
const input={revision,kernel,origin:reviewedLaunchOrigin,sourceInventory:{revision,candidateOnly:true,releaseAuthorized:false,candidateInputs:[{path,sha256:hash,bytes:Buffer.byteLength(kernel)}]}};
test("exact 12 + 3 scoped writers and four snapshot readers",()=>{
 const rows=extractLaunchLanePins(kernel);assert.equal(rows.length,15);assert.equal(rows.filter(x=>x.original).length,12);assert.equal(rows.filter(x=>!x.locked).length,4);
 assert.equal(rows.find(x=>x.signature.startsWith("powerhub_refund_subscriber_security_deposit(")).before,"3b91661ac04adcdaacdcb17b5b441b0453b73174b446244417176cb7fbaaa9c8");
 assert.deepEqual(rows.filter(x=>!x.locked).map(x=>x.signature.split("(")[0]).sort(),["powerhub_cba_deposit_application_correction_preview","powerhub_cba_deposit_application_reversal_payload","powerhub_cba_deposit_receipt_lot_balance","powerhub_cba_deposit_unused_receipt_source"].sort());
});
test("reject signature/body source inventory drift",()=>{
 assert.throws(()=>extractLaunchLanePins(kernel.replace("'finance'),","'other'),")));
 assert.throws(()=>bindLaunchCandidate({...input,kernel:kernel+"\n-- drift"}));
 assert.throws(()=>bindLaunchCandidate({...input,revision:"b".repeat(40)}));
});
test("canonical selected origin only, not previous trial, fake, suffix or slash",()=>{
 for(const origin of [undefined,"https://iyuryuhaylhisjfcrwkz.supabase.co","https://vvcdiqcyhaloxesvpppc.supabase.co","https://"+"c".repeat(20)+".supabase.co",reviewedLaunchOrigin+"/",reviewedLaunchOrigin+".evil.example"])assert.throws(()=>bindLaunchCandidate({...input,origin}));
});
test("prepared inventory cannot authorize any of the three lanes",()=>{
 const digest="b".repeat(64),prepared={format:"powerhub-prepared-lane-inventory-v1",revision,draftSha256:digest,schemaEpoch:2,hosted:false,activationAuthorized:false,installAuthorized:false,releaseAuthorized:false,decisions:["finance","offline","queue"].map(lane=>({lane,approved:false})),routines:Array.from({length:15},(_,i)=>({identity:"synthetic_"+i}))};
 assert.doesNotThrow(()=>validatePreparedBoundary(prepared,revision,digest));
 for(const flag of ["hosted","activationAuthorized","installAuthorized","releaseAuthorized"])assert.throws(()=>validatePreparedBoundary({...prepared,[flag]:true},revision,digest));
 for(const v of [{...prepared,decisions:[{lane:"finance",approved:true},...prepared.decisions.slice(1)]},{...prepared,routines:prepared.routines.slice(1)},{...prepared,routines:[prepared.routines[1],...prepared.routines.slice(1)]},{...prepared,schemaEpoch:3},{...prepared,draftSha256:"c".repeat(64)}])assert.throws(()=>validatePreparedBoundary(v,revision,digest));
});
