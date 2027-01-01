import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";

type OwnerCall = (route: string, bearer: string, input?: object, mutation?: boolean) =>
  Promise<{ status: number; data?: any; error?: unknown }>;

// Called only by the existing disposable restored tRPC fixture with its
// ordinary newly provisioned, signed-in company owner and local clone reader.
// No independent CLI entrypoint, Auth setup, entitlement mutation or hosting.
export async function verifyFirstCompanyInventoryFlow(
  ownerCall: OwnerCall, bearer: string, siteId: number, tenantId: number,
  cloneSql: (query: string) => Promise<string>,
) {
  const id = (value: unknown) => {
    const n = Number(value);
    assert.ok(Number.isSafeInteger(n) && n > 0, "inventory fixture expected a valid identifier");
    return n;
  };
  id(siteId); id(tenantId);
  const request = async (procedure: string, body: object, mutation = false) => {
    const response = await ownerCall("powerhub.inventory." + procedure, bearer, body, mutation);
    assert.equal(response.status, 200, "first-company inventory " + procedure);
    assert.ok(response.data !== undefined && response.data !== null);
    return response.data;
  };
  const cashBoundary = () => cloneSql(`SELECT concat_ws('|',
    (SELECT count(*) FROM public.account_transactions WHERE tenant_id=${tenantId}),
    (SELECT coalesce(sum(amount),0) FROM public.account_transactions WHERE tenant_id=${tenantId}),
    (SELECT count(*) FROM public.notification_messages WHERE tenant_id=${tenantId})
  )`);
  const cashBefore = await cashBoundary();
  const tag = randomUUID().slice(0,8);
  const itemName = "CB-A Fixture Filter " + tag;
  const item = await request("createItem", {
    siteId, sku:"CBA-ITEM-" + tag, name:itemName, category:"filter",
    accountingTreatment:"expense_on_issue", baseUnit:"piece", reorderPoint:0,
  },true);
  const itemId = id(item.id);
  const supplier = await request("createSupplier", {
    siteId, supplierCode:"CBA-SUP-" + tag, name:"CB-A Fixture Supplier " + tag,
    supplierType:"permanent", defaultPaymentTermsDays:30,
  },true);
  const supplierId = id(supplier.id);
  const warehouse = await request("createWarehouse", {
    siteId, code:"CBA-WH-" + tag, name:"CB-A Fixture Warehouse " + tag,
    locationType:"branch_warehouse",
  },true);
  const warehouseId = id(warehouse.id);
  const invoiceDate = new Date().toISOString().slice(0,10);
  const purchaseInput = {
    siteId,supplierId,warehouseId,supplierInvoiceNo:"CBA-INV-" + tag,invoiceDate,
    paymentMode:"deferred",paymentTermsDays:30,operationKey:"cba:owner:purchase:" + randomUUID(),
    lines:[{itemId,quantity:2,unit:"piece",unitsToBaseFactor:1,unitPrice:10,discountAmount:0,taxAmount:0}],
  };
  const created = await request("createPurchase",purchaseInput,true);
  const purchaseId = id(created.purchase_id);
  assert.equal(created.replayed,false);
  assert.equal(Number(created.total_amount),20);
  const createdReplay = await request("createPurchase",purchaseInput,true);
  assert.equal(createdReplay.replayed,true);
  assert.equal(id(createdReplay.purchase_id),purchaseId);
  const detail = () => request("getPurchase",{siteId,purchaseId});
  const draft = await detail();
  assert.equal(draft.purchase.status,"draft");
  assert.equal(id(draft.purchase.supplier_id),supplierId);
  assert.equal(id(draft.purchase.warehouse_id),warehouseId);
  assert.equal(draft.lines.length,1);
  const lineId = id(draft.lines[0].id);
  assert.deepEqual([id(draft.lines[0].item_id),draft.lines[0].itemName,
    Number(draft.lines[0].quantity),Number(draft.lines[0].received_quantity)],
    [itemId,itemName,2,0]);
  assert.equal(draft.receipts.length,0);

  const stock = async () => {
    const rows = await request("stockOverview",{siteId});
    assert.ok(Array.isArray(rows));
    const scoped = rows.filter((row:{warehouse_id:unknown;item_id:unknown}) =>
      Number(row.warehouse_id)===warehouseId && Number(row.item_id)===itemId);
    assert.ok(scoped.length<=1);
    return scoped[0];
  };
  assert.equal(Number((await stock())?.on_hand_quantity??0),0);
  const confirmed = await request("confirmPurchase",{siteId,purchaseId},true);
  assert.deepEqual([id(confirmed.purchase_id),confirmed.status,confirmed.replayed],[purchaseId,"confirmed",false]);
  const confirmedReplay = await request("confirmPurchase",{siteId,purchaseId},true);
  assert.deepEqual([id(confirmedReplay.purchase_id),confirmedReplay.status,confirmedReplay.replayed],[purchaseId,"confirmed",true]);
  assert.equal(Number((await stock())?.on_hand_quantity??0),0);
  const receiptInput={siteId,purchaseId,receiptDate:invoiceDate,
    operationKey:"cba:owner:receipt:" + randomUUID(),lines:[{purchaseLineId:lineId,quantity:2}]};
  const receipt=await request("receivePurchase",receiptInput,true);
  const receiptId=id(receipt.receipt_id);
  assert.deepEqual([receipt.purchase_status,receipt.replayed],["received",false]);
  const receiptReplay=await request("receivePurchase",receiptInput,true);
  assert.deepEqual([id(receiptReplay.receipt_id),receiptReplay.purchase_status,receiptReplay.replayed],
    [receiptId,"received",true]);
  const final=await detail();
  assert.equal(final.purchase.status,"received");
  assert.equal(final.purchase.canViewFinancials,true);
  assert.deepEqual([Number(final.purchase.total_amount),Number(final.purchase.paidAmount),Number(final.purchase.outstandingAmount)],[20,0,20]);
  assert.deepEqual([final.lines.length,id(final.lines[0].id),Number(final.lines[0].received_quantity)],[1,lineId,2]);
  assert.deepEqual(final.receipts.map((row:{id:unknown})=>id(row.id)),[receiptId]);
  assert.equal(final.payments.length,0);
  assert.equal(Number((await stock())?.on_hand_quantity),2);

  // Read-only custody check in the existing isolated clone. Replaying any
  // of the three normal purchase steps must not double the ledger or stock.
  assert.equal(await cloneSql(`SELECT concat_ws('|',
    (SELECT count(*) FROM public.supplier_purchases WHERE tenant_id=${tenantId} AND site_id=${siteId} AND id=${purchaseId} AND status='received'),
    (SELECT count(*) FROM public.supplier_purchase_lines WHERE tenant_id=${tenantId} AND purchase_id=${purchaseId} AND item_id=${itemId} AND received_quantity=2),
    (SELECT count(*) FROM public.supplier_purchase_receipts WHERE tenant_id=${tenantId} AND purchase_id=${purchaseId}),
    (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=${tenantId} AND purchase_id=${purchaseId}),
    (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=${tenantId} AND purchase_id=${purchaseId} AND warehouse_id=${warehouseId} AND item_id=${itemId} AND movement_type='purchase_receipt' AND quantity=2),
    (SELECT count(*) FROM public.supplier_ledger_entries WHERE tenant_id=${tenantId} AND purchase_id=${purchaseId} AND entry_type='purchase'),
    (SELECT count(*) FROM public.supplier_ledger_entries WHERE tenant_id=${tenantId} AND purchase_id=${purchaseId} AND entry_type='purchase' AND supplier_id=${supplierId} AND credit_amount=20)
  )`),"1|1|1|1|1|1|1");
  assert.equal(await cashBoundary(),cashBefore,"deferred inventory purchase must not move cash or enqueue messages");
  console.log("PR359_CBA_FIRST_COMPANY_INVENTORY_FLOW_PASS mounted_owner=true deferred_purchase=20 receipt_quantity=2 stock=2 exact_replay=true supplier_ledger=1 cash_unchanged=true hosted=false release_authorized=false");
  return {itemId,warehouseId};
}
