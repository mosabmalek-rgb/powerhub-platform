import assert from "node:assert/strict";
import test from "node:test";
import {buildObservedPartialLockOrder,restoredLockWitnessOrder} from "./pr359-cba-partial-lock-order.mjs";

test("only aggregates compatible scoped lock witnesses without merging Delta namespaces",()=>{
 const result=buildObservedPartialLockOrder([...restoredLockWitnessOrder]);
 const layer=id=>result.topologicalLayers.findIndex(group=>group.includes(id));
 assert.ok(layer("cash_key")<layer("cash_row")&&layer("cash_row")<layer("stock_lo"));
 assert.ok(layer("cash_row")<layer("account_site_link"));
 assert.deepEqual(result.edges.find(e=>e.to==="account_site_link"),{from:"cash_row",to:"account_site_link",witnesses:["account_parent_before_site_link"]});
 assert.ok(layer("stock_lo")<layer("stock_hi")&&layer("stock_hi")<layer("month"));
 assert.ok(layer("month")<layer("fuel_generator_row"));
 assert.deepEqual(result.edges.find(e=>e.to==="fuel_generator_row"),{from:"month",to:"fuel_generator_row",witnesses:["fuel_maintenance_month_before_generator"]});
 assert.ok(layer("month")<layer("settlement"));
 assert.notEqual(result.nodes.receipt_delta,result.nodes.stock_delta);
 assert.equal(result.edges.find(e=>e.from==="month"&&e.to==="settlement").witnesses.length,2);
 assert.equal(result.globalOrderApproved,false);
 assert.equal(result.hostedCompatibilityApproved,false);
});
test("rejects empty, truncated, repeated or invented witnesses",()=>{
 for(const ids of [[],restoredLockWitnessOrder.slice(1),[...restoredLockWitnessOrder,restoredLockWitnessOrder[0]],
   [...restoredLockWitnessOrder.slice(0,-1),"global_order_approved"],[...restoredLockWitnessOrder].reverse()])
  assert.throws(()=>buildObservedPartialLockOrder(ids),/lock witnesses/);
});
