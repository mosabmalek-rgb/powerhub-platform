import assert from "node:assert/strict";
import test from "node:test";
import {buildObservedPartialLockOrder,buildValidatedCollectorLockOrder,restoredLockWitnessOrder} from "./pr359-cba-partial-lock-order.mjs";

const financeWaitChecks={
 expenseAccountBeforeCalendar:true,supplierRefundAccountBeforeCalendar:true,payrollAccountBeforeHistoricalCalendar:true,
};

const transferFkEvidence={
 warehouseForeignKeyObservedEdges:["fk","destination_fk","item_fk"],
 stockParentsHeldAtDelta:{source:"held",destination:"held",item:"held"},
};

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
 const collector={...transferFkEvidence,orderedLockWitnesses:[...restoredLockWitnessOrder],scopedLockChecks:{...financeWaitChecks,immediateReceiptExpenseBothStartOrders:true,receiptModesTransferBothStartOrders:true,transferLowerRowFirstAndExactReplay:true,interSiteGlAccountOrderAndReplay:true,interSiteTransferCalendarBeforeSettlement:true,interSiteGlBothCloseKeysBeforeGlSites:true,payrollRunBeforeAllocationAndCash:true,interSiteSettlementLowerScopeFirstAndExactReplay:true,stockCorrectionBeforeHistoricalCloseAndExactReplay:true,historicalCloseWaitsOnCorrectionAndBothRollBack:true},globalLockOrderApproved:false};
 const result=buildValidatedCollectorLockOrder(collector);
 assert.deepEqual(result.edges.filter(e=>e.from.startsWith("inter_gl_account_")||e.to.startsWith("inter_gl_account_")),[{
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

test("both transfer calendar locks precede either settlement lock without asserting a GL rank",()=>{
 const scopedLockChecks={...financeWaitChecks,immediateReceiptExpenseBothStartOrders:true,receiptModesTransferBothStartOrders:true,transferLowerRowFirstAndExactReplay:true,interSiteGlAccountOrderAndReplay:true,interSiteTransferCalendarBeforeSettlement:true,interSiteGlBothCloseKeysBeforeGlSites:true,payrollRunBeforeAllocationAndCash:true,interSiteSettlementLowerScopeFirstAndExactReplay:true,stockCorrectionBeforeHistoricalCloseAndExactReplay:true,historicalCloseWaitsOnCorrectionAndBothRollBack:true};
 const collector={...transferFkEvidence,orderedLockWitnesses:[...restoredLockWitnessOrder],scopedLockChecks,globalLockOrderApproved:false};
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


test("binds GL close keys and payroll waits without inferring unobserved relative ranks",()=>{
 const scopedLockChecks={...financeWaitChecks,immediateReceiptExpenseBothStartOrders:true,receiptModesTransferBothStartOrders:true,transferLowerRowFirstAndExactReplay:true,interSiteGlAccountOrderAndReplay:true,interSiteTransferCalendarBeforeSettlement:true,
  interSiteGlBothCloseKeysBeforeGlSites:true,payrollRunBeforeAllocationAndCash:true,interSiteSettlementLowerScopeFirstAndExactReplay:true,stockCorrectionBeforeHistoricalCloseAndExactReplay:true,historicalCloseWaitsOnCorrectionAndBothRollBack:true};
 const collector={...transferFkEvidence,orderedLockWitnesses:[...restoredLockWitnessOrder],scopedLockChecks,globalLockOrderApproved:false};
 const r=buildValidatedCollectorLockOrder(collector);
 const edges=r.edges.map(e=>[e.from,e.to]);
 for(const pair of [
  ["inter_gl_period_lo","inter_gl_period_hi"],["inter_gl_period_pair","inter_gl_site_lo"],["inter_gl_period_pair","inter_gl_site_hi"],
  ["payroll_payout_run","payroll_payout_allocation"],["payroll_payout_run","payroll_payout_adjustment"],
  ["payroll_payout_allocation","payroll_payout_cash"],["payroll_payout_adjustment","payroll_payout_cash"],
 ]) assert.ok(edges.some(edge=>edge[0]===pair[0]&&edge[1]===pair[1]));
 assert.deepEqual(r.heldSetDependencies.inter_gl_period_pair,["inter_gl_period_lo","inter_gl_period_hi"]);
 assert.ok(!edges.some(([a,b])=>a.startsWith("inter_gl_site_")&&b.startsWith("inter_gl_site_")));
 assert.ok(!edges.some(([a,b])=>[a,b].includes("payroll_payout_allocation")&&[a,b].includes("payroll_payout_adjustment")));
 assert.equal(r.globalOrderApproved,false);
 for(const [key,message] of [["interSiteGlBothCloseKeysBeforeGlSites",/GL close-key/],["payrollRunBeforeAllocationAndCash",/payroll payout/]])
   assert.throws(()=>buildValidatedCollectorLockOrder({...collector,scopedLockChecks:{...scopedLockChecks,[key]:false}}),message);
});

test("adds only the exact witnessed settlement site and historical correction order",()=>{
 const scopedLockChecks={...financeWaitChecks,immediateReceiptExpenseBothStartOrders:true,receiptModesTransferBothStartOrders:true,transferLowerRowFirstAndExactReplay:true,interSiteGlAccountOrderAndReplay:true,interSiteTransferCalendarBeforeSettlement:true,
  interSiteGlBothCloseKeysBeforeGlSites:true,payrollRunBeforeAllocationAndCash:true,
  interSiteSettlementLowerScopeFirstAndExactReplay:true,stockCorrectionBeforeHistoricalCloseAndExactReplay:true,
  historicalCloseWaitsOnCorrectionAndBothRollBack:true};
 const collector={...transferFkEvidence,orderedLockWitnesses:[...restoredLockWitnessOrder],scopedLockChecks,globalLockOrderApproved:false};
 const r=buildValidatedCollectorLockOrder(collector);
 const layer=id=>r.topologicalLayers.findIndex(group=>group.includes(id));
 assert.ok(layer("inter_transfer_settlement_lo")<layer("inter_transfer_settlement_hi"));
 assert.ok(layer("stock_correction_inventory")<layer("stock_correction_historical"));
 assert.ok(layer("stock_correction_historical")<layer("stock_correction_posting"));
 assert.ok(!r.edges.some(e=>e.witnesses.some(w=>w.startsWith("stock_correction"))&&
  (!e.from.startsWith("stock_correction")||!e.to.startsWith("stock_correction"))));
 assert.equal(buildObservedPartialLockOrder(collector.orderedLockWitnesses).nodes.stock_correction_inventory,undefined);
 for(const [key,message] of [
  ["interSiteSettlementLowerScopeFirstAndExactReplay",/settlement site rank/],
  ["stockCorrectionBeforeHistoricalCloseAndExactReplay",/stock correction wait/],
  ["historicalCloseWaitsOnCorrectionAndBothRollBack",/reverse close-versus-correction/],
 ])assert.throws(()=>buildValidatedCollectorLockOrder({...collector,scopedLockChecks:{...scopedLockChecks,[key]:false}}),message);
 assert.equal(r.globalOrderApproved,false);
});

test("warehouse rank and transfer Delta do not borrow the receipt item rank",()=>{
 const base=buildObservedPartialLockOrder([...restoredLockWitnessOrder]);
 assert.deepEqual(base.heldSetDependencies.transfer_stock_pair,["transfer_stock_lo","transfer_stock_hi"]);
 assert.deepEqual(base.heldSetDependencies.stock_pair,["stock_lo","stock_hi"]);
 assert.ok(base.edges.some(e=>e.from==="transfer_stock_pair"&&e.to==="stock_delta"));
 assert.ok(!base.edges.some(e=>e.from==="stock_pair"&&e.to==="stock_delta"));
 assert.ok(!base.edges.some(e=>e.from==="transfer_stock_lo"&&e.to==="transfer_stock_hi"));
 const checked={
  ...transferFkEvidence,orderedLockWitnesses:[...restoredLockWitnessOrder],globalLockOrderApproved:false,
  scopedLockChecks:{...financeWaitChecks,immediateReceiptExpenseBothStartOrders:true,receiptModesTransferBothStartOrders:true,transferLowerRowFirstAndExactReplay:true,interSiteGlAccountOrderAndReplay:true,
   interSiteTransferCalendarBeforeSettlement:true,interSiteGlBothCloseKeysBeforeGlSites:true,
   payrollRunBeforeAllocationAndCash:true,interSiteSettlementLowerScopeFirstAndExactReplay:true,
   stockCorrectionBeforeHistoricalCloseAndExactReplay:true,historicalCloseWaitsOnCorrectionAndBothRollBack:true},
 };
 const result=buildValidatedCollectorLockOrder(checked);
 assert.deepEqual(result.edges.find(e=>e.from==="transfer_stock_lo"),{
  from:"transfer_stock_lo",to:"transfer_stock_hi",witnesses:["warehouse_transfer_lower_stock_key_first"],
 });
 assert.ok(!result.edges.some(e=>e.from.startsWith("transfer_stock_")&&e.to==="month"));
 assert.deepEqual(result.heldSetDependencies.transfer_parents,[
  "transfer_source_fk","transfer_destination_fk","transfer_item_fk",
 ]);
 assert.equal(base.nodes.transfer_item_fk,undefined);
 for(const parent of result.heldSetDependencies.transfer_parents){
  assert.ok(result.edges.some(e=>e.from==="transfer_stock_pair"&&e.to===parent));
  assert.ok(!result.edges.some(e=>e.from===parent&&e.to.endsWith("_fk")));
 }
 assert.throws(()=>buildValidatedCollectorLockOrder({...checked,warehouseForeignKeyObservedEdges:["fk","fk","item_fk"]}),/exact transfer FK/);
 assert.throws(()=>buildValidatedCollectorLockOrder({...checked,stockParentsHeldAtDelta:{source:"held",destination:"free",item:"held"}}),/transfer parent union/);
 assert.equal(result.globalOrderApproved,false);
 assert.throws(()=>buildValidatedCollectorLockOrder({...checked,scopedLockChecks:{
  ...checked.scopedLockChecks,immediateReceiptExpenseBothStartOrders:false,
 }}),/missing immediate receipt-expense account witness/);
 assert.throws(()=>buildValidatedCollectorLockOrder({...checked,scopedLockChecks:{
  ...checked.scopedLockChecks,receiptModesTransferBothStartOrders:false,
 }}),/receipt-transfer reverse witness/);
 assert.throws(()=>buildValidatedCollectorLockOrder({...checked,scopedLockChecks:{
  ...checked.scopedLockChecks,transferLowerRowFirstAndExactReplay:false,
 }}),/warehouse transfer stock-key order/);
});

test("requires all real account-to-calendar waits without declaring a universal account rank",()=>{
 const scopedLockChecks={
  ...financeWaitChecks,immediateReceiptExpenseBothStartOrders:true,receiptModesTransferBothStartOrders:true,transferLowerRowFirstAndExactReplay:true,interSiteGlAccountOrderAndReplay:true,
  interSiteTransferCalendarBeforeSettlement:true,interSiteGlBothCloseKeysBeforeGlSites:true,
  payrollRunBeforeAllocationAndCash:true,interSiteSettlementLowerScopeFirstAndExactReplay:true,
  stockCorrectionBeforeHistoricalCloseAndExactReplay:true,historicalCloseWaitsOnCorrectionAndBothRollBack:true,
 };
 const evidence={...transferFkEvidence,orderedLockWitnesses:[...restoredLockWitnessOrder],globalLockOrderApproved:false,scopedLockChecks};
 const result=buildValidatedCollectorLockOrder(evidence);
 for(const [from,to] of [["expense_cash_row","month"],["supplier_refund_cash_row","month"],
   ["payroll_payout_cash","payroll_historical_month"]])
  assert.ok(result.edges.some(e=>e.from===from&&e.to===to));
 assert.ok(!result.edges.some(e=>e.from==="cash_row"&&e.to==="month"));
 assert.ok(!result.edges.some(e=>e.from==="payroll_historical_month"&&e.to==="month"));
 for(const key of Object.keys(financeWaitChecks))
  assert.throws(()=>buildValidatedCollectorLockOrder({...evidence,scopedLockChecks:{...scopedLockChecks,[key]:false}}),/account-to-/);
 assert.equal(result.globalOrderApproved,false);
});
