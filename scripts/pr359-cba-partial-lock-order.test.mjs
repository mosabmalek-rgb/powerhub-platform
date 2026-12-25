import assert from "node:assert/strict";
import test from "node:test";
import {buildObservedPartialLockOrder,buildValidatedCollectorLockOrder,restoredLockWitnessOrder} from "./pr359-cba-partial-lock-order.mjs";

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

test("inter-site row rank is bound to the actual posting witness and never certifies a global order",()=>{
 const collector={orderedLockWitnesses:[...restoredLockWitnessOrder],scopedLockChecks:{interSiteGlAccountOrderAndReplay:true,interSiteTransferCalendarBeforeSettlement:true},globalLockOrderApproved:false};
 const result=buildValidatedCollectorLockOrder(collector);
 assert.deepEqual(result.edges.filter(e=>e.from.startsWith("inter_gl_")||e.to.startsWith("inter_gl_")),[{
  from:"inter_gl_account_lo",to:"inter_gl_account_hi",witnesses:["inter_site_gl_lower_before_higher"]
 }]);
 assert.equal(result.globalOrderApproved,false);
 assert.equal(result.hostedCompatibilityApproved,false);
 assert.equal(buildObservedPartialLockOrder(collector.orderedLockWitnesses).nodes.inter_gl_account_lo,undefined);
 assert.throws(()=>buildValidatedCollectorLockOrder({...collector,scopedLockChecks:{}}),/missing actual inter-site/);
 assert.throws(()=>buildValidatedCollectorLockOrder({...collector,scopedLockChecks:{interSiteGlAccountOrderAndReplay:false}}),/missing actual inter-site/);
 assert.throws(()=>buildValidatedCollectorLockOrder({...collector,globalLockOrderApproved:true}),/does not authorize global/);
 assert.throws(()=>buildValidatedCollectorLockOrder({...collector,orderedLockWitnesses:[]}),/lock witnesses/);
});

test("both transfer calendar locks precede either settlement lock without asserting settlement or GL rank",()=>{
 const scopedLockChecks={interSiteGlAccountOrderAndReplay:true,interSiteTransferCalendarBeforeSettlement:true};
 const collector={orderedLockWitnesses:[...restoredLockWitnessOrder],scopedLockChecks,globalLockOrderApproved:false};
 const r=buildValidatedCollectorLockOrder(collector);
 const witness="inter_site_transfer_calendar_before_settlement";
 assert.deepEqual(r.edges.filter(e=>e.witnesses.includes(witness)),[
  {from:"inter_transfer_calendar_lo",to:"inter_transfer_calendar_hi",witnesses:[witness]},
  {from:"inter_transfer_calendar_pair",to:"inter_transfer_settlement_lo",witnesses:[witness]},
  {from:"inter_transfer_calendar_pair",to:"inter_transfer_settlement_hi",witnesses:[witness]},
 ]);
 assert.deepEqual(r.heldSetDependencies.inter_transfer_calendar_pair,["inter_transfer_calendar_lo","inter_transfer_calendar_hi"]);
 assert.ok(!r.edges.some(e=>e.from.startsWith("inter_transfer_")&&e.to.startsWith("inter_gl_")));
 assert.equal(buildObservedPartialLockOrder(collector.orderedLockWitnesses).nodes.inter_transfer_calendar_lo,undefined);
 for(const value of [undefined,false]){
  assert.throws(()=>buildValidatedCollectorLockOrder({...collector,scopedLockChecks:{
   ...scopedLockChecks,interSiteTransferCalendarBeforeSettlement:value
  }}),/missing actual inter-site transfer calendar order/);
 }
 assert.equal(r.globalOrderApproved,false);
});
