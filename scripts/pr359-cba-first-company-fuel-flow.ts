import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";

type OwnerCall = (route: string, bearer: string, input?: object, mutation?: boolean) =>
  Promise<{ status: number; data?: any; error?: unknown }>;

// Existing guarded disposable native owner continuation only. Reuse the
// synthetic generator created by the verified maintenance flow. No CLI entry,
// SQL writes, entitlement changes, provider dispatch, or real payments.
export async function verifyFirstCompanyFuelFlow(
  ownerCall: OwnerCall, bearer: string, siteId: number, tenantId: number,
  cloneSql: (query: string) => Promise<string>,
) {
  const id = (value: unknown) => {
    const n = Number(value);
    assert.ok(Number.isSafeInteger(n) && n > 0);
    return n;
  };
  [siteId,tenantId].forEach(id);
  const request=async(procedure:string,body:object,mutation=false)=>{
    const response=await ownerCall("powerhub.inventory."+procedure,bearer,body,mutation);
    assert.equal(response.status,200,"first-company fuel "+procedure);
    assert.ok(response.data!==undefined&&response.data!==null);
    return response.data;
  };
  const cashBoundary=()=>cloneSql(`SELECT concat_ws('|',
    (SELECT count(*) FROM public.account_transactions WHERE tenant_id=${tenantId}),
    (SELECT coalesce(sum(amount),0) FROM public.account_transactions WHERE tenant_id=${tenantId}),
    (SELECT count(*) FROM public.notification_messages WHERE tenant_id=${tenantId})
  )`);
  const before=await cashBoundary();
  const options=await request("fuelWorkspaceOptions",{siteId});
  assert.equal(options.canManageFuel,true);
  assert.equal(options.canViewFuelReports,true);
  assert.equal(options.generators.length,1,"requires exact preceding synthetic maintenance generator");
  const generatorId=id(options.generators[0].id);
  assert.equal(options.generators[0].fuelType,"diesel");
  assert.equal(options.generatorTanks.length,0);
  const tag=randomUUID().slice(0,8);
  const item=await request("createItem",{siteId,sku:"CBA-FUEL-"+tag,name:"CB-A Fixture Fuel "+tag,
    category:"fuel",accountingTreatment:"expense_on_issue",baseUnit:"liter",reorderPoint:0},true);
  const itemId=id(item.id);
  const supplier=await request("createSupplier",{siteId,supplierCode:"CBA-FUEL-SUP-"+tag,
    name:"CB-A Fixture Fuel Supplier "+tag,supplierType:"permanent",defaultPaymentTermsDays:30},true);
  const supplierId=id(supplier.id);
  const source=await request("createWarehouse",{siteId,code:"CBA-FUEL-SRC-"+tag,
    name:"CB-A Fixture Fuel Source "+tag,locationType:"branch_warehouse"},true);
  const sourceId=id(source.id);
  const destination=await request("createWarehouse",{siteId,code:"CBA-FUEL-TANK-"+tag,
    name:"CB-A Fixture Generator Tank "+tag,locationType:"generator_fuel_tank",generatorId},true);
  const destinationId=id(destination.id);
  const available=await request("fuelWorkspaceOptions",{siteId});
  assert.equal(available.fuelItems.filter((row:any)=>id(row.id)===itemId).length,1);
  assert.equal(available.sourceLocations.filter((row:any)=>id(row.id)===sourceId).length,1);
  assert.equal(available.generatorTanks.filter((row:any)=>id(row.id)===destinationId&&id(row.generatorId)===generatorId).length,1);
  const invoiceDate=new Date().toISOString().slice(0,10);
  const p={siteId,supplierId,warehouseId:sourceId,supplierInvoiceNo:"CBA-FUEL-INV-"+tag,invoiceDate,
    paymentMode:"deferred",paymentTermsDays:30,operationKey:"cba:owner:fuel-purchase:"+randomUUID(),
    lines:[{itemId,quantity:10,unit:"liter",unitsToBaseFactor:1,unitPrice:4,discountAmount:0,taxAmount:0}]};
  const created=await request("createPurchase",p,true);
  const purchaseId=id(created.purchase_id);
  assert.deepEqual([Number(created.total_amount),created.replayed],[40,false]);
  const replay=await request("createPurchase",p,true);
  assert.deepEqual([id(replay.purchase_id),replay.replayed],[purchaseId,true]);
  const draft=await request("getPurchase",{siteId,purchaseId});
  assert.equal(draft.lines.length,1);const lineId=id(draft.lines[0].id);
  const confirmed=await request("confirmPurchase",{siteId,purchaseId},true);
  assert.deepEqual([id(confirmed.purchase_id),confirmed.status,confirmed.replayed],[purchaseId,"confirmed",false]);
  const receiptInput={siteId,purchaseId,receiptDate:invoiceDate,operationKey:"cba:owner:fuel-receipt:"+randomUUID(),
    lines:[{purchaseLineId:lineId,quantity:10}]};
  const receipt=await request("receivePurchase",receiptInput,true);
  assert.deepEqual([receipt.purchase_status,receipt.replayed],["received",false]);
  const receiptReplay=await request("receivePurchase",receiptInput,true);
  assert.deepEqual([id(receiptReplay.receipt_id),receiptReplay.replayed],[id(receipt.receipt_id),true]);
  const stock=async(warehouseId:number)=>{
    const rows=(await request("stockOverview",{siteId})).filter((row:any)=>Number(row.item_id)===itemId&&Number(row.warehouse_id)===warehouseId);
    assert.ok(rows.length<=1);return Number(rows[0]?.on_hand_quantity??0);
  };
  assert.deepEqual([await stock(sourceId),await stock(destinationId)],[10,0]);
  const occurredAt=new Date().toISOString();
  const fillInput={siteId,generatorId,fuelItemId:itemId,sourceWarehouseId:sourceId,destinationWarehouseId:destinationId,
    litres:5,occurredAt,operationKey:"cba:owner:fuel-fill:"+randomUUID()};
  // No tank measurements/alert activation: this witness tests the actual
  // inventory cost of a generator fill, not inferred physical consumption.
  const fill=await request("recordFuelFill",fillInput,true);
  const eventId=id(fill.fuel_event_id);
  assert.deepEqual([fill.stock_transfer_id,Number(fill.litres),Number(fill.total_cost_amount),fill.replayed],[null,5,20,false]);
  const fillReplay=await request("recordFuelFill",fillInput,true);
  assert.deepEqual([id(fillReplay.fuel_event_id),fillReplay.replayed],[eventId,true]);
  assert.deepEqual([await stock(sourceId),await stock(destinationId)],[5,0]);
  const anchorParts=new Intl.DateTimeFormat("en-CA",{timeZone:"Asia/Gaza",year:"numeric",month:"2-digit",day:"2-digit"}).formatToParts(new Date(occurredAt));
  const part=(key:string)=>anchorParts.find(x=>x.type===key)?.value;
  const anchorDate=part("year")+"-"+part("month")+"-"+part("day");
  assert.match(anchorDate,/^\d{4}-\d{2}-\d{2}$/);
  const reports=(await request("fuelConsumptionCostReportPeriod",{siteId,periodType:"day",anchorDate,generatorId}))
    .filter((row:any)=>Number(row.generator_id)===generatorId);
  assert.equal(reports.length,1);
  assert.deepEqual([Number(reports[0].recorded_consumption_liters),Number(reports[0].recorded_consumption_cost),Number(reports[0].movement_count)],[5,20,1]);
  const detail=await request("getPurchase",{siteId,purchaseId});
  assert.deepEqual([detail.purchase.status,Number(detail.purchase.paidAmount),Number(detail.purchase.outstandingAmount)],["received",0,40]);
  assert.equal(await cloneSql(`SELECT concat_ws('|',
    (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=${tenantId} AND site_id=${siteId}
      AND generator_id=${generatorId} AND fuel_item_id=${itemId} AND id=${eventId} AND litres=5 AND total_cost_amount=20 AND stock_transfer_id IS NULL),
    (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=${tenantId} AND fuel_item_id=${itemId}),
    (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=${tenantId} AND site_id=${siteId}
      AND warehouse_id=${sourceId} AND item_id=${itemId} AND generator_id=${generatorId} AND movement_type='fuel_consumption' AND quantity=5 AND total_cost_amount=20),
    (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=${tenantId} AND item_id=${itemId}),
    (SELECT count(*) FROM public.inventory_stock_transfers WHERE tenant_id=${tenantId} AND item_id=${itemId}),
    (SELECT count(*) FROM public.supplier_ledger_entries WHERE tenant_id=${tenantId} AND purchase_id=${purchaseId} AND entry_type='purchase' AND credit_amount=40)
  )`),"1|1|1|2|0|1");
  assert.equal(await cashBoundary(),before,"deferred purchase and fuel fill may not move cash or enqueue messages");
  console.log("PR359_CBA_FIRST_COMPANY_FUEL_FLOW_PASS mounted_owner=true deferred_purchase=40 source_stock_10_to_5=true recorded_fill_liters=5 recorded_cost=20 exact_replay=true no_tank_transfer=true cash_unchanged=true measured_consumption_tested=false hosted=false release_authorized=false");
}
