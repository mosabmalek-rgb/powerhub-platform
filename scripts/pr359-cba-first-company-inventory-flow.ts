import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";

type OwnerCall = (route: string, bearer: string, input?: object, mutation?: boolean) =>
  Promise<{ status: number; data?: any; error?: unknown }>;

// Called only by the existing disposable restored tRPC fixture with its
// ordinary newly provisioned, signed-in company owner and local clone reader.
// No independent CLI entrypoint, Auth setup, entitlement mutation or hosting.
export async function verifyFirstCompanyInventoryFlow(
  ownerCall: OwnerCall, bearer: string, siteId: number, tenantId: number,
  cloneSql: (query: string) => Promise<string>, verifyReports = false, setReportStage: (stage: string) => void = () => {},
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

  // Optional read-only report witness on the ordinary native owner lane.
  // Reuse the actual committed deferred purchase, not seeded report rows or mocks.
  if (verifyReports) {
    const reportRead = async (procedure: string, body: object) => {
      setReportStage("ordinary-inventory-report-"+procedure+"-request");
      const response=await ownerCall("powerhub.inventory."+procedure,bearer,body,false);
      console.log("PR359_CBA_INVENTORY_REPORT_READ route="+procedure+" http="+response.status);
      setReportStage("ordinary-inventory-report-"+procedure+"-response");
      assert.equal(response.status,200,"first-company inventory report "+procedure);
      assert.ok(response.data!==undefined&&response.data!==null);
      return response.data;
    };
    setReportStage("ordinary-inventory-report-custody-before");
    const reportBoundary=()=>cloneSql(`SELECT concat_ws('|',
      (SELECT md5(coalesce(jsonb_agg(to_jsonb(p) ORDER BY p.id)::text,'[]')) FROM public.supplier_purchases p WHERE p.tenant_id=${tenantId} AND p.site_id=${siteId}),
      (SELECT md5(coalesce(jsonb_agg(to_jsonb(m) ORDER BY m.id)::text,'[]')) FROM public.inventory_stock_movements m WHERE m.tenant_id=${tenantId} AND m.site_id=${siteId}),
      (SELECT md5(coalesce(jsonb_agg(to_jsonb(e) ORDER BY e.id)::text,'[]')) FROM public.supplier_ledger_entries e WHERE e.tenant_id=${tenantId} AND e.site_id=${siteId})
    )`);
    const beforeReports=await reportBoundary();
    console.log("PR359_CBA_INVENTORY_REPORT_BASELINE format_verified="+/^[a-f0-9]{32}\|[a-f0-9]{32}\|[a-f0-9]{32}$/.test(beforeReports));
    assert.match(beforeReports,/^[a-f0-9]{32}\|[a-f0-9]{32}\|[a-f0-9]{32}$/);
    setReportStage("ordinary-inventory-report-movement-source");
    const movementId=id(await cloneSql(`SELECT id FROM public.inventory_stock_movements
      WHERE tenant_id=${tenantId} AND purchase_id=${purchaseId}
        AND warehouse_id=${warehouseId} AND item_id=${itemId} AND movement_type='purchase_receipt'`));
    const headers=await reportRead("listPurchaseHeaders",{siteId});
    console.log("PR359_CBA_INVENTORY_REPORT_SHAPE route=listPurchaseHeaders rows="+(Array.isArray(headers)?headers.length:-1)+" exact_scope="+(Array.isArray(headers)&&headers.every(r=>Number(r.purchase_id)===purchaseId&&Number(r.site_id)===siteId&&Number(r.supplier_id)===supplierId&&Number(r.warehouse_id)===warehouseId))+" status_received="+(Array.isArray(headers)&&headers.every(r=>r.status==="received")));
    assert.ok(Array.isArray(headers));
    assert.deepEqual(headers.map((r:any)=>[id(r.purchase_id),id(r.site_id),id(r.supplier_id),id(r.warehouse_id),r.status]),
      [[purchaseId,siteId,supplierId,warehouseId,"received"]]);
    const receipts=await reportRead("listPurchaseReceiptHeaders",{siteId});
    console.log("PR359_CBA_INVENTORY_REPORT_SHAPE route=listPurchaseReceiptHeaders rows="+(Array.isArray(receipts)?receipts.length:-1)+" exact_scope="+(Array.isArray(receipts)&&receipts.every(r=>Number(r.receipt_id)===receiptId&&Number(r.purchase_id)===purchaseId&&Number(r.site_id)===siteId&&Number(r.supplier_id)===supplierId&&Number(r.warehouse_id)===warehouseId))+" quantity_matches="+(Array.isArray(receipts)&&receipts.every(r=>Number(r.received_quantity)===2)));
    assert.ok(Array.isArray(receipts));
    assert.deepEqual(receipts.map((r:any)=>[id(r.receipt_id),id(r.purchase_id),id(r.site_id),id(r.supplier_id),id(r.warehouse_id),Number(r.received_quantity)]),
      [[receiptId,purchaseId,siteId,supplierId,warehouseId,2]]);
    const ledger=await reportRead("supplierLedgerStatement",{siteId,supplierId});
    console.log("PR359_CBA_INVENTORY_REPORT_SHAPE route=supplierLedgerStatement scope="+(Number(ledger.supplier?.id)===supplierId&&Number(ledger.site_id)===siteId)+" balance_matches="+(Number(ledger.balance)===20)+" entries_match="+(Number(ledger.entry_count)===1));
    assert.deepEqual([id(ledger.supplier.id),id(ledger.site_id),Number(ledger.balance),Number(ledger.entry_count)],
      [supplierId,siteId,20,1]);
    const movements=await reportRead("listStockMovementReport",{siteId,warehouseId,limit:10});
    console.log("PR359_CBA_INVENTORY_REPORT_SHAPE route=listStockMovementReport rows="+(Array.isArray(movements.items)?movements.items.length:-1)+" scope="+(Array.isArray(movements.items)&&movements.items.every((r:any)=>Number(r.movement_id)===movementId&&Number(r.item_id)===itemId&&Number(r.warehouse_id)===warehouseId))+" quantity_cost="+(Array.isArray(movements.items)&&movements.items.every((r:any)=>Number(r.quantity)===2&&Number(r.total_cost_amount)===20))+" category_type="+(Array.isArray(movements.items)&&movements.items.every((r:any)=>r.category==="filter"&&r.movement_type==="purchase_receipt"))+" no_more="+(movements.hasMore===false&&movements.nextCursor===null));
    assert.equal(movements.hasMore,false);
    assert.equal(movements.nextCursor,null);
    assert.deepEqual(movements.items.map((r:any)=>[id(r.movement_id),id(r.item_id),id(r.warehouse_id),r.category,r.movement_type,Number(r.quantity),Number(r.total_cost_amount)]),
      [[movementId,itemId,warehouseId,"filter","purchase_receipt",2,20]]);
    const aging=await reportRead("supplierPayablesAging",{siteId,asOfDate:invoiceDate});
    console.log("PR359_CBA_INVENTORY_REPORT_SHAPE route=supplierPayablesAging rows="+(Array.isArray(aging.rows)?aging.rows.length:-1)+" date="+(aging.as_of_date===invoiceDate)+" outstanding_matches="+(Number(aging.totals?.total_outstanding)===20)+" line_matches="+(Array.isArray(aging.rows)&&aging.rows.every((r:any)=>r.document_type==="purchase_invoice"&&Number(r.document_id)===purchaseId&&Number(r.supplier_id)===supplierId&&Number(r.gross_amount)===20&&Number(r.paid_amount)===0&&Number(r.credit_amount)===0&&Number(r.outstanding_amount)===20)));
    assert.equal(aging.as_of_date,invoiceDate);
    assert.equal(Number(aging.totals.total_outstanding),20);
    assert.deepEqual(aging.rows.map((r:any)=>[r.document_type,id(r.document_id),id(r.supplier_id),Number(r.gross_amount),Number(r.paid_amount),Number(r.credit_amount),Number(r.outstanding_amount)]),
      [["purchase_invoice",purchaseId,supplierId,20,0,0,20]]);
    const range={siteId,fromDate:invoiceDate,toDate:invoiceDate};
    const summary=await reportRead("phaseDFinancialSummary",range);
    console.log("PR359_CBA_INVENTORY_REPORT_SHAPE route=phaseDFinancialSummary purchase_matches="+(summary.purchaseInvoiceCount===1&&summary.purchaseInvoiceAmount===20)+" payment_matches="+(summary.supplierPaymentCount===0&&summary.supplierPaymentAmount===0)+" return_matches="+(summary.supplierReturnCount===0&&summary.supplierReturnCreditAmount===0));
    assert.deepEqual(summary,{purchaseInvoiceCount:1,purchaseInvoiceAmount:20,supplierPaymentCount:0,supplierPaymentAmount:0,supplierReturnCount:0,supplierReturnCreditAmount:0});
    const details=await reportRead("phaseDFinancialDetails",range);
    console.log("PR359_CBA_INVENTORY_REPORT_SHAPE route=phaseDFinancialDetails rows="+(Array.isArray(details.items)?details.items.length:-1)+" line_matches="+(Array.isArray(details.items)&&details.items.every((r:any)=>r.event_type==="purchase_invoice"&&Number(r.event_id)===purchaseId&&r.event_date===invoiceDate&&Number(r.amount)===20))+" no_more="+(details.hasMore===false&&details.nextCursor===null));
    assert.equal(details.hasMore,false);
    assert.equal(details.nextCursor,null);
    assert.deepEqual(details.items.map((r:any)=>[r.event_type,id(r.event_id),r.event_date,Number(r.amount)]),
      [["purchase_invoice",purchaseId,invoiceDate,20]]);
    setReportStage("ordinary-inventory-report-custody-after");
    assert.equal(await reportBoundary(),beforeReports,"inventory reports must preserve committed custody");
    assert.equal(await cashBoundary(),cashBefore,"inventory reports must not alter cash or enqueue messages");
    console.log("PR359_CBA_FIRST_COMPANY_INVENTORY_REPORTS_PASS mounted_owner=true seven_read_routes=true purchase_20=true supplier_outstanding_20=true stock_receipt_2=true exact_financial_details=true custody_unchanged=true cash_unchanged=true provider_started=0 hosted=false release_authorized=false");
  }
  return {itemId,warehouseId};
}
