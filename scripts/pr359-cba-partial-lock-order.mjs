import assert from "node:assert/strict";

const nodes={
 cash_key:"advisory:raw_company_account_id",
 cash_row:"row:company_accounts(tenant,account)",
 expense_cash_row:"row:company_accounts(tenant,account);ordinary-expense-only",
 supplier_refund_cash_row:"row:company_accounts(tenant,refund_account);supplier-return-refund-only",
 payroll_historical_month:"advisory:accrual-period(tenant,site,run_month);historical-payroll-only",
 inter_gl_period_lo:"advisory:accrual-period(tenant,lower_site_id,posting_month);inter-site-GL-only",
 inter_gl_period_hi:"advisory:accrual-period(tenant,higher_site_id,posting_month);inter-site-GL-only",
 inter_gl_period_pair:"held-set:both_inter_site_GL_close_keys",
 inter_gl_site_lo:"advisory:gl-site(tenant,lower_site_id);inter-site-GL-only",
 inter_gl_site_hi:"advisory:gl-site(tenant,higher_site_id);inter-site-GL-only",
 payroll_payout_run:"row:payroll_runs(tenant,site,run);payout-only",
 payroll_payout_allocation:"row:payroll_adjustment_allocations(tenant,run,adjustment);payout-only",
 payroll_payout_adjustment:"row:employee_adjustments(tenant,site,adjustment);payout-only",
 payroll_payout_cash:"row:company_accounts(tenant,account);payroll-payout-only",
 inter_gl_account_lo:"row:company_accounts(tenant,lower_account_id);inter-site-GL-posting-only",
 inter_gl_account_hi:"row:company_accounts(tenant,higher_account_id);inter-site-GL-posting-only",
 inter_transfer_calendar_lo:"advisory:accrual-period(tenant,lower_site_id,month);inter-site-transfer-creation-only",
 inter_transfer_calendar_hi:"advisory:accrual-period(tenant,higher_site_id,month);inter-site-transfer-creation-only",
 inter_transfer_calendar_pair:"held-set:two_accrual-period_keys(tenant,ordered-sites,month);inter-site-transfer-creation-only",
 inter_transfer_settlement_lo:"advisory:financial-settlement-site(tenant,lower_site_id);inter-site-transfer-creation-only",
 inter_transfer_settlement_hi:"advisory:financial-settlement-site(tenant,higher_site_id);inter-site-transfer-creation-only",
 stock_correction_inventory:"advisory:inventory-stock(tenant,warehouse,item);historical-correction-only",
 stock_correction_historical:"advisory:accrual-period(tenant,site,source_month);historical-correction-only",
 stock_correction_posting:"advisory:accrual-period(tenant,site,posting_month);historical-correction-only",
 account_site_link:"row:company_account_sites(tenant,account,site);link-update-only",
 stock_lo:"advisory:inventory-stock(tenant,warehouse,lower-item)",
 stock_hi:"advisory:inventory-stock(tenant,warehouse,higher-item)",
 stock_pair:"held-set:two_inventory-stock_keys(tenant,warehouse,ordered-items)",
 receipt_line:"row:supplier_purchase_lines(tenant,purchase,line);manual-only",
 month:"advisory:accrual-period(tenant,site,month)",
 fuel_generator_row:"row:generators(tenant,site,generator);fuel-fill-and-maintenance-part-only",
 settlement:"advisory:financial-settlement-site(tenant,site)",
 receipt_delta:"row:sync_scope_state(tenant,site,inventory_purchase_receipt_headers)",
 transfer_stock_lo:"advisory:inventory-stock(tenant,lower-warehouse,item);transfer-only",
 transfer_stock_hi:"advisory:inventory-stock(tenant,higher-warehouse,item);transfer-only",
 transfer_stock_pair:"held-set:two_inventory-stock_keys(tenant,ordered-warehouses,item);transfer-only",
 stock_delta:"row:sync_scope_state(tenant,site,inventory_stock_movements)",
 transfer_source_fk:"row:inventory_warehouses(tenant,source_warehouse);transfer-only",
 transfer_destination_fk:"row:inventory_warehouses(tenant,destination_warehouse);transfer-only",
 transfer_item_fk:"row:inventory_items(tenant,item);transfer-only",
 transfer_parents:"held-set:source_warehouse,destination_warehouse,item;transfer-only",
};
const cashEdges=[["cash_key","cash_row"],["cash_row","stock_lo"]];
const specs={
 account_parent_before_site_link:[["cash_row","account_site_link"]],
 supplier_calendar_before_settlement:[["month","settlement"]],
 transfer_parents_at_stock_delta:[["transfer_stock_pair","stock_delta"],["transfer_parents","stock_delta"]],
 payroll_calendar_before_settlement:[["month","settlement"]],
 receipt_stocks_before_receipt_delta:[["stock_lo","stock_hi"],["stock_pair","receipt_delta"]],
 manual_receipt_lines_before_stock:[["receipt_line","stock_lo"]],
 registered_immediate_cash_before_stocks:cashEdges,
 walkin_immediate_cash_before_stocks:cashEdges,
 receipt_stocks_before_month:[["stock_pair","month"]],
 fuel_maintenance_month_before_generator:[["month","fuel_generator_row"]],
};
export const restoredLockWitnessOrder=Object.freeze(Object.keys(specs));

// Resource classes from selected disposable observations, not an exhaustive
// wait graph, and not proof that PostgreSQL advisory key namespaces disjoin.
export function buildObservedPartialLockOrder(ids) {
 assert.deepEqual(ids,restoredLockWitnessOrder,"missing, duplicated, or unknown lock witnesses");
 return buildGraph(ids,false);
}

// Collector-only edges come from exact, distinct witnessed procedures.
// Do not infer a universal order or conflate transfer creation and GL posting.
export function buildValidatedCollectorLockOrder(collector) {
 assert.deepEqual(collector?.orderedLockWitnesses,restoredLockWitnessOrder,"missing, duplicated, or unknown lock witnesses");
 assert.equal(collector?.scopedLockChecks?.interSiteGlAccountOrderAndReplay,true,"missing actual inter-site GL account order and replay");
 assert.equal(collector?.scopedLockChecks?.interSiteTransferCalendarBeforeSettlement,true,"missing actual inter-site transfer calendar order");
 assert.equal(collector?.scopedLockChecks?.interSiteGlBothCloseKeysBeforeGlSites,true,"missing actual inter-site GL close-key boundary");
 assert.equal(collector?.scopedLockChecks?.payrollRunBeforeAllocationAndCash,true,"missing actual payroll payout boundary");
 assert.equal(collector?.scopedLockChecks?.interSiteSettlementLowerScopeFirstAndExactReplay,true,"missing actual inter-site settlement site rank");
 assert.equal(collector?.scopedLockChecks?.stockCorrectionBeforeHistoricalCloseAndExactReplay,true,"missing actual stock correction wait and replay");
 assert.equal(collector?.scopedLockChecks?.historicalCloseWaitsOnCorrectionAndBothRollBack,true,"missing reverse close-versus-correction witness");
 assert.equal(collector?.scopedLockChecks?.immediateReceiptExpenseBothStartOrders,true,"missing immediate receipt-expense account witness");
 assert.equal(collector?.scopedLockChecks?.receiptModesTransferBothStartOrders,true,"missing receipt-transfer reverse witness");
 assert.equal(collector?.scopedLockChecks?.transferLowerRowFirstAndExactReplay,true,"missing actual warehouse transfer stock-key order");
 assert.deepEqual(collector?.warehouseForeignKeyObservedEdges,["fk","destination_fk","item_fk"],"missing exact transfer FK wait witnesses");
 assert.deepEqual(collector?.stockParentsHeldAtDelta,{source:"held",destination:"held",item:"held"},"missing transfer parent union during Delta wait");
 assert.equal(collector?.scopedLockChecks?.expenseAccountBeforeCalendar,true,"missing actual expense account-to-calendar wait");
 assert.equal(collector?.scopedLockChecks?.supplierRefundAccountBeforeCalendar,true,"missing actual supplier refund account-to-calendar wait");
 assert.equal(collector?.scopedLockChecks?.payrollAccountBeforeHistoricalCalendar,true,"missing actual payroll account-to-historical-calendar wait");
 assert.equal(collector?.globalLockOrderApproved,false,"collector does not authorize global order");
 return buildGraph(collector.orderedLockWitnesses,true);
}

const collectorSpecs={
 ordinary_expense_account_before_calendar:[["expense_cash_row","month"]],
 supplier_refund_account_before_calendar:[["supplier_refund_cash_row","month"]],
 payroll_account_before_historical_calendar:[["payroll_payout_cash","payroll_historical_month"]],

 warehouse_transfer_stock_keys_before_parent_wait:[
  ["transfer_stock_pair","transfer_source_fk"],
  ["transfer_stock_pair","transfer_destination_fk"],
  ["transfer_stock_pair","transfer_item_fk"],
 ],
 warehouse_transfer_lower_stock_key_first:[["transfer_stock_lo","transfer_stock_hi"]],
 inter_site_gl_close_keys_before_site_locks:[
  ["inter_gl_period_lo","inter_gl_period_hi"],
  ["inter_gl_period_pair","inter_gl_site_lo"],
  ["inter_gl_period_pair","inter_gl_site_hi"],
 ],
 payroll_run_before_children_and_cash:[
  ["payroll_payout_run","payroll_payout_allocation"],
  ["payroll_payout_run","payroll_payout_adjustment"],
  ["payroll_payout_allocation","payroll_payout_cash"],
  ["payroll_payout_adjustment","payroll_payout_cash"],
 ],
 inter_site_gl_lower_before_higher:[["inter_gl_account_lo","inter_gl_account_hi"]],
 inter_site_transfer_settlement_lower_before_higher:[["inter_transfer_settlement_lo","inter_transfer_settlement_hi"]],
 stock_correction_stock_before_historical_before_posting:[
  ["stock_correction_inventory","stock_correction_historical"],
  ["stock_correction_historical","stock_correction_posting"],
 ],
 inter_site_transfer_calendar_before_settlement:[
  ["inter_transfer_calendar_lo","inter_transfer_calendar_hi"],
  ["inter_transfer_calendar_pair","inter_transfer_settlement_lo"],
  ["inter_transfer_calendar_pair","inter_transfer_settlement_hi"],
 ],
};
const baseHeldSets={stock_pair:["stock_lo","stock_hi"],transfer_stock_pair:["transfer_stock_lo","transfer_stock_hi"]};
const collectorHeldSets={
 transfer_parents:["transfer_source_fk","transfer_destination_fk","transfer_item_fk"],
 inter_transfer_calendar_pair:["inter_transfer_calendar_lo","inter_transfer_calendar_hi"],
 inter_gl_period_pair:["inter_gl_period_lo","inter_gl_period_hi"],
};

function buildGraph(ids,includeCollector) {
 const witnessed=includeCollector?{...specs,...collectorSpecs}:specs;
 const included=includeCollector?[...ids,...Object.keys(collectorSpecs)]:ids;
 const edges=new Map();
 for(const witness of included)for(const [from,to] of witnessed[witness]){
  const id=from+"->"+to;
  if(!edges.has(id))edges.set(id,{from,to,witnesses:[]});
  edges.get(id).witnesses.push(witness);
 }
 const reportedNodes=Object.fromEntries(Object.entries(nodes).filter(([key])=>includeCollector||(!["expense_cash_row","supplier_refund_cash_row","payroll_historical_month"].includes(key)&&!key.endsWith("_fk")&&!key.startsWith("inter_gl_")&&!key.startsWith("inter_transfer_")&&!key.startsWith("payroll_payout_")&&!key.startsWith("stock_correction_"))));
 const active=new Set(Object.keys(reportedNodes));
 // Model membership, separately from witnessed edges. The held-set node
 // becomes satisfied only once both component keys are reached.
 const heldSets=includeCollector?{...baseHeldSets,...collectorHeldSets}:baseHeldSets;
 const arcs=[...edges.values(),...Object.entries(heldSets).flatMap(([to,members])=>members.map(from=>({from,to})))];
 const layers=[];
 while(active.size){
  const ready=[...active].filter(node=>!arcs.some(arc=>arc.to===node&&active.has(arc.from))).sort();
  assert.ok(ready.length>0,"cycle in scoped observed lock order");
  layers.push(ready);
  for(const node of ready)active.delete(node);
 }
 return {scope:"selected restored witness resource classes only",nodes:reportedNodes,
  edges:[...edges.values()],heldSetDependencies:heldSets,
  topologicalLayers:layers,globalOrderApproved:false,hostedCompatibilityApproved:false};
}
