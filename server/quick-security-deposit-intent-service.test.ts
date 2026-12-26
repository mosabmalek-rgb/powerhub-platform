import assert from "node:assert/strict";
import { test } from "vitest";
import { runQuickDepositIntent, QuickDepositIntentUnconfirmed } from "./quick-security-deposit-intent-service.ts";

const id = "cba00000-0000-4000-a000-000000000001";
const posted = { operation_id: id, payment_id: "24", outcome: "posted" };
const authorized = async (actor,site) => {
  assert.deepEqual([actor,site], [7,9]);
  return { tenantId: 12 };
};
test("authorizes before using the privileged transport", async () => {
  const denial = new Error("role denied");
  let calls = 0;
  await assert.rejects(runQuickDepositIntent(7,9,{action:"pending"}, async () => { throw denial; },
    async () => { calls++; throw Error("must not call"); }), error => error === denial);
  assert.equal(calls,0);
});
test("recovery sees unacknowledged posting without submitting a new receipt", async () => {
  const result = await runQuickDepositIntent(7,9,{action:"pending"},authorized,async args=>{
    assert.deepEqual(args,{p_tenant_id:12,p_site_id:9,p_user_id:7,p_operation_id:null,p_action:"pending",p_receipt_input:null});
    return {data:[posted],error:null};
  });
  assert.deepEqual(result,{operationId:id,outcome:"posted",paymentId:24,paymentNo:"DEP-"+id});
});
test("acknowledges the exact receipt with no forwarded financial payload", async () => {
  await runQuickDepositIntent(7,9,{action:"ack",operationId:id,input:{amount:99}} as Parameters<typeof runQuickDepositIntent>[2],authorized,async args=>{
    assert.equal(args.p_operation_id,id);
    assert.equal(args.p_action,"ack");
    assert.equal(args.p_receipt_input,null);
    return {data:[posted],error:null};
  });
});
test("connection loss or a mismatched receipt never creates a retry or an empty result", async () => {
  let requests=0;
  await assert.rejects(runQuickDepositIntent(7,9,{action:"submit",operationId:id},authorized,async ()=>{
    requests++; throw Error("connection dropped");
  }),QuickDepositIntentUnconfirmed);
  assert.equal(requests,1);
  await assert.rejects(runQuickDepositIntent(7,9,{action:"status",operationId:id},authorized,async () => ({
    data:[{...posted,operation_id:"cba00000-0000-4000-a000-000000000002"}],error:null
  })),QuickDepositIntentUnconfirmed);
});

test("validates enrollment before reserving the slot and forwards exact decimal input", async () => {
  const valid = {subscriberId:10, accountId:11, amount:1.13, method:"cash" as const, reference:"  local  "};
  type Command = Parameters<typeof runQuickDepositIntent>[2];
  const commands = [
    ...[
      {...valid, amount:1.131}, {...valid, amount:NaN}, {...valid, amount:100000001},
      {...valid, accountId:0}, {...valid, subscriberId:Number.MAX_SAFE_INTEGER+1},
      {...valid, method:"unsupported"}, {...valid, reference:"x".repeat(121)},
    ].map(input=>({action:"enroll",operationId:id,input})),
    {action:"write",operationId:id},
    {action:"submit",operationId:id+"\n"},
  ];
  for (const command of commands) {
    await assert.rejects(runQuickDepositIntent(7,9,command as Command,
      async()=>{throw Error("invalid input checked scope");},
      async()=>{throw Error("invalid input reached transport");}), QuickDepositIntentUnconfirmed);
  }
  await runQuickDepositIntent(7,9,{action:"enroll",operationId:id,input:valid},authorized,async args=>{
    assert.deepEqual(args.p_receipt_input,{...valid,reference:"local"});
    return {data:[{operation_id:id,payment_id:null,outcome:"enrolled"}],error:null};
  });
});

test("binds the validated intent and amount before waiting on site authorization", async () => {
  const command = {action:"enroll" as const, operationId:id,
    input:{subscriberId:10, accountId:11, amount:1.13, method:"cash" as const, reference:"  original  "}};
  let authorize!: (value:{tenantId:number})=>void;
  const scope = new Promise<{tenantId:number}>(resolve=>{ authorize=resolve; });
  const work = runQuickDepositIntent(7,9,command,()=>scope,async args=>{
    assert.equal(args.p_action,"enroll");
    assert.equal(args.p_operation_id,id);
    assert.deepEqual(args.p_receipt_input,{subscriberId:10,accountId:11,amount:1.13,method:"cash",reference:"original"});
    return {data:[{operation_id:id,payment_id:null,outcome:"enrolled"}],error:null};
  });
  Object.assign(command,{action:"submit",operationId:"cba00000-0000-4000-a000-000000000002"});
  Object.assign(command.input,{amount:1000,accountId:12});
  authorize({tenantId:12});
  assert.equal((await work).outcome,"enrolled");
});

test("does not trust an SDK response missing the explicit successful error field", async () => {
  await assert.rejects(runQuickDepositIntent(7,9,{action:"status",operationId:id},authorized,
    async()=>({data:[posted],error:undefined})),QuickDepositIntentUnconfirmed);
});
