import assert from "node:assert/strict";
import { test } from "vitest";
import { decodeQuickDepositIntent as decode } from "./quick-security-deposit-intent-result.ts";

const operationId = "cba00000-0000-4000-a000-000000000001";
const otherId = "cba00000-0000-4000-a000-000000000002";
const pending = { action: "pending" };
const status = { action: "status", operationId };
const row = (outcome, id=operationId, payment=null) => ({outcome, operation_id:id, payment_id:payment});

test("only explicit exact empty pending is none", () => {
  assert.deepEqual(decode([row("none", null)], pending), { outcome:"none" });
  for (const x of [null, [], [row("none")], [row("none", null, 1)], [row("none", null), row("none", null)]]) {
    assert.equal(decode(x, pending), null);
  }
  assert.equal(decode([row("none",null)], status), null);
});

test("posted findings retain original reference for response-lost reconciliation", () => {
  const expected = { outcome:"posted", operationId, paymentId:42, paymentNo:"DEP-"+operationId };
  assert.deepEqual(decode([row("posted",operationId,"42")], status), expected);
  assert.deepEqual(decode([row("posted",operationId,42)], pending), expected);
});

test("wrong operation, conflicting inputs and unrecognized outcomes fail closed", () => {
  for (const bad of [row("posted",otherId,42), row("posted","baduuid",42), row("POSTED",operationId,42), row("cancelled",operationId,42), row("enrolled",operationId,42)]) {
    assert.equal(decode([bad],status),null);
  }
  for (const bad of [true,null,"0","1e0","01",0,-4,1.1,Infinity,"9007199254740992"]) {
    assert.equal(decode([row("posted",operationId,bad)],status),null);
  }
});

test("status and acknowledgement boundaries are not mistaken for mutation success", () => {
  assert.deepEqual(decode([row("cancelled")], {action:"cancel",operationId}), {outcome:"cancelled",operationId});
  assert.equal(decode([row("enrolled")], {action:"submit",operationId}), null);
  assert.equal(decode([row("cancelled")], pending), null);
  assert.equal(decode([row("cancelled")], {action:"ack",operationId}), null);
  assert.equal(decode([row("posted", operationId, 42)], {action:"ack",operationId})?.paymentId, 42);
});
