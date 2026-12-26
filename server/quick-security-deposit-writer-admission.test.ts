import assert from "node:assert/strict";
import {test} from "vitest";
import {chooseQuickDepositWriter,runSelectedQuickDepositWriter} from "./quick-security-deposit-writer-admission.ts";

const scope={tenantId:1,siteId:2};
const revision="a".repeat(40);
const readiness={...scope,fenceRevision:revision,legacyReplayOnly:true,legacyWritersDrained:true,unresolvedLegacyReceipts:0};
test("admits only configured intent with exact server-side scope and readiness",()=>{
  assert.equal(chooseQuickDepositWriter(undefined,scope,revision,null),"blocked");
  assert.equal(chooseQuickDepositWriter("intent",scope,revision,readiness),"intent");
  for(const mode of ["legacy","", "other"])
    assert.equal(chooseQuickDepositWriter(mode,scope,revision,readiness),"blocked");
  for(const evidence of [null,{...readiness,siteId:3},{...readiness,tenantId:9},
    {...readiness,fenceRevision:"b".repeat(40)},{...readiness,legacyReplayOnly:false},
    {...readiness,legacyWritersDrained:false},{...readiness,unresolvedLegacyReceipts:1}])
    assert.equal(chooseQuickDepositWriter("intent",scope,revision,evidence),"blocked");
  assert.equal(chooseQuickDepositWriter(undefined,{...scope,siteId:0},revision,null),"blocked");
});
test("cannot reopen the old writer when configuration is missing, stale, or rolled back",()=>{
  const beforeFence={...readiness,legacyReplayOnly:false,legacyWritersDrained:false};
  assert.equal(chooseQuickDepositWriter("legacy",scope,revision,beforeFence),"legacy");
  for(const mode of [undefined,"legacy"]){
    assert.equal(chooseQuickDepositWriter(mode,scope,revision,null),"blocked");
    assert.equal(chooseQuickDepositWriter(mode,scope,revision,readiness),"blocked");
  }
  assert.equal(chooseQuickDepositWriter(undefined,scope,revision,beforeFence),"blocked");
  for(const snapshot of [
    {...beforeFence,legacyReplayOnly:true}, {...beforeFence,legacyWritersDrained:true},
    {...beforeFence,unresolvedLegacyReceipts:1}, {...beforeFence,siteId:3},
  ]) assert.equal(chooseQuickDepositWriter("legacy",scope,revision,snapshot),"blocked");
  const malformedRevision=revision+"\n";
  assert.equal(chooseQuickDepositWriter("intent",scope,malformedRevision,{...readiness,fenceRevision:malformedRevision}),"blocked");
});
test("never falls back to the other writer after an ambiguous outcome",async()=>{
  const unknown=new Error("receipt unconfirmed");
  const never=async()=>{throw Error("unexpected writer");};
  await assert.rejects(runSelectedQuickDepositWriter("intent",never,async()=>{throw unknown;}),e=>e===unknown);
  await assert.rejects(runSelectedQuickDepositWriter("legacy",async()=>{throw unknown;},never),e=>e===unknown);
  await assert.rejects(runSelectedQuickDepositWriter("blocked",never,never),/not admitted/);
  assert.equal(await runSelectedQuickDepositWriter("intent",never,async()=>"intent receipt"),"intent receipt");
});
