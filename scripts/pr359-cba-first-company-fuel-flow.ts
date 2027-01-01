import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";

type OwnerCall = (route: string, bearer: string, input?: object, mutation?: boolean) =>
  Promise<{ status: number; data?: any; error?: unknown }>;

// Existing guarded disposable native owner continuation only. Reuse the
// synthetic generator created by the verified maintenance flow. No CLI entry,
// SQL writes, entitlement changes, provider dispatch, or real payments.
export async function verifyFirstCompanyFuelFlow(
  ownerCall: OwnerCall, bearer: string, siteId: number, tenantId: number,
  cloneSql: (query: string) => Promise<string>, setStage: (stage: string) => void = () => {},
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

  // The recorded fill above remains an independent cost witness. Use a
  // separate prior-day measurement window with no fill/inventory movement
  // to observe physical consumption, hour meter, and internal alert behavior.
  // This is the same guarded synthetic owner and parked local project.
  let measurementStage="ordinary-fuel-measure";
  const mark=(value:string)=>{measurementStage=value;setStage(value);};
  const measuredRequest=async(procedure:string,body:object,mutation=false)=>{
    mark("ordinary-fuel-measure-"+procedure+"-request");
    const response=await ownerCall("powerhub.inventory."+procedure,bearer,body,mutation);
    console.log("PR359_CBA_FUEL_MEASURE_ROUTE route="+procedure+" http="+response.status);
    mark("ordinary-fuel-measure-"+procedure+"-response");
    assert.equal(response.status,200,"ordinary measured fuel "+procedure);
    assert.ok(response.data!==undefined&&response.data!==null);
    return response.data;
  };
  assert.equal(process.env.POWERHUB_BLOCK_REAL_SMS,"true");
  const measuredDay=(offset:number)=>new Date(Date.parse(anchorDate+"T12:00:00.000Z")+offset*86400000).toISOString().slice(0,10);
  const reportDay=measuredDay(-1), openingAt=measuredDay(-2)+"T12:00:00.000Z", endingAt=reportDay+"T12:00:00.000Z";
  assert.ok(Date.parse(endingAt)<Date.parse(occurredAt));
  mark("ordinary-fuel-measure-local-custody-before");
  const measurementBaseline=await cloneSql(`SELECT concat_ws('|',
    (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=${tenantId} AND site_id=${siteId} AND generator_id=${generatorId}),
    (SELECT count(*) FROM public.generator_fuel_alert_settings WHERE tenant_id=${tenantId} AND site_id=${siteId}),
    (SELECT count(*) FROM public.powerhub_fuel_alert_dispatches WHERE tenant_id=${tenantId} AND site_id=${siteId}),
    (SELECT count(*) FROM public.powerhub_user_notifications WHERE tenant_id=${tenantId} AND entity_type='generator_fuel_alert')
  )`);
  assert.equal(measurementBaseline,"0|0|0|0");
  const latestOptions=await measuredRequest("fuelWorkspaceOptions",{siteId});
  const generator=latestOptions.generators.find((r:any)=>Number(r.id)===generatorId);
  assert.ok(generator);
  const baseHours=Number(generator.operatingHours);
  assert.ok(generator.operatingHours!==null&&generator.operatingHours!==undefined&&Number.isFinite(baseHours)&&baseHours>=0&&baseHours<1000000);
  const openHours=Math.ceil(baseHours)+100;
  const dispatches=()=>measuredRequest("listFuelAlertDispatches",{siteId,generatorId,tankWarehouseId:destinationId});
  const alertSettings=()=>measuredRequest("listFuelAlertSettings",{siteId});
  const settingInput={siteId,generatorId,tankWarehouseId:destinationId,lowLevelThresholdLiters:5,
    abnormalLitresPerHourThreshold:1.5,minimumHoursDelta:1,isEnabled:true,operationKey:"cba:owner:local-fuel-alert:"+randomUUID()};
  let settingId:number|undefined, measurementComplete=false;
  const readingIds:number[]=[];
  try{
    const setting=await measuredRequest("upsertFuelAlertSettings",settingInput,true);
    settingId=id(setting.setting_id);
    assert.deepEqual([setting.is_enabled,setting.replayed],[true,false]);
    const settingReplay=await measuredRequest("upsertFuelAlertSettings",settingInput,true);
    assert.deepEqual([id(settingReplay.setting_id),settingReplay.replayed],[settingId,true]);
    assert.deepEqual(await dispatches(),[],"no internal alert without physical measurements");
    const record=async(readingType:"tank_level"|"operating_hours", readingValue:number, recordedAt:string)=>{
      const body={siteId,generatorId,readingType,readingValue,recordedAt,
        ...(readingType==="tank_level"?{tankWarehouseId:destinationId}:{}),
        operationKey:"cba:owner:local-fuel-measure:"+randomUUID()};
      const result=await measuredRequest("recordFuelReading",body,true);
      const readingId=id(result.reading_id);
      assert.deepEqual([result.reading_type,Number(result.reading_value),result.replayed],[readingType,readingValue,false]);
      const replayed=await measuredRequest("recordFuelReading",body,true);
      assert.deepEqual([id(replayed.reading_id),replayed.replayed],[readingId,true]);
      readingIds.push(readingId);
    };
    await record("tank_level",10,openingAt);
    await record("operating_hours",openHours,openingAt);
    await record("operating_hours",openHours+3,endingAt);
    assert.deepEqual(await dispatches(),[],"half-written measurement pair must not trigger alert");
    await record("tank_level",4,endingAt);
    const stored=await measuredRequest("listFuelReadings",{siteId,generatorId});
    assert.deepEqual(stored.map((r:any)=>id(r.reading_id)).sort((a:number,b:number)=>a-b),readingIds.slice().sort((a,b)=>a-b));
    assert.deepEqual(stored.filter((r:any)=>r.reading_type==="tank_level").map((r:any)=>[id(r.tank_warehouse_id),Number(r.reading_value)]),[[destinationId,4],[destinationId,10]]);
    assert.deepEqual(stored.filter((r:any)=>r.reading_type==="operating_hours").map((r:any)=>[r.tank_warehouse_id,Number(r.reading_value)]),[[null,openHours+3],[null,openHours]]);
    const measured=await measuredRequest("fuelConsumptionReportPeriod",{siteId,periodType:"day",anchorDate:reportDay,generatorId,tankWarehouseId:destinationId});
    assert.equal(measured.length,1);
    const m=measured[0];
    assert.equal(m.measurement_status,"measured");
    assert.deepEqual([id(m.generator_id),id(m.tank_warehouse_id),Number(m.fuel_filled_liters),Number(m.fuel_filled_cost),Number(m.opening_level_liters),Number(m.ending_level_liters),Number(m.actual_consumption_liters),Number(m.opening_operating_hours),Number(m.ending_operating_hours),Number(m.operating_hours_delta),Number(m.litres_per_hour)],
      [generatorId,destinationId,0,0,10,4,6,openHours,openHours+3,3,2]);
    const active=await alertSettings();
    assert.equal(active.length,1);
    assert.deepEqual([id(active[0].setting_id),active[0].is_enabled,active[0].low_level_alert_active,active[0].abnormal_alert_active],
      [settingId,true,true,true]);
    const alerted=await dispatches();
    assert.deepEqual(alerted.map((r:any)=>[r.alert_type,Number(r.measured_value),Number(r.threshold_value),Number(r.episode_no),Number(r.recipient_count)]).sort((x:any,y:any)=>String(x[0]).localeCompare(String(y[0]))),
      [["abnormal_consumption",2,1.5,1,1],["low_fuel_level",4,5,1,1]]);
    mark("ordinary-fuel-measure-alert-custody");
    assert.equal(await cloneSql(`SELECT concat_ws('|',
      (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=${tenantId} AND site_id=${siteId} AND generator_id=${generatorId}),
      (SELECT count(*) FROM public.powerhub_fuel_alert_dispatches WHERE tenant_id=${tenantId} AND site_id=${siteId} AND setting_id=${settingId}),
      (SELECT count(*) FROM public.powerhub_user_notifications n JOIN public.tenant_owner_profiles o ON o.tenant_id=n.tenant_id AND o.owner_user_id=n.user_id WHERE n.tenant_id=${tenantId} AND n.entity_type='generator_fuel_alert' AND n.entity_id='${settingId}')
    )`),"4|2|2");
    measurementComplete=true;
  }finally{
    const measurementFailedAt=measurementStage;
    // Disarm the known synthetic internal setting through the ordinary route.
    // If a response was uncertain before ID observation, do not retry it.
    // The independent local stack is destroyed by the enclosing lane on exit.
    if(settingId!==undefined){
      const lastStage=measurementComplete?"ordinary-fuel-measure-cleanup":"ordinary-fuel-measure-cleanup-after-pending";
      mark(lastStage);
      const disabled=await measuredRequest("upsertFuelAlertSettings",{...settingInput,isEnabled:false,operationKey:"cba:owner:local-fuel-alert-disabled:"+randomUUID()},true);
      assert.deepEqual([id(disabled.setting_id),disabled.is_enabled,disabled.replayed],[settingId,false,false]);
      const persisted=await alertSettings();
      assert.equal(persisted.length,1);
      assert.deepEqual([id(persisted[0].setting_id),persisted[0].is_enabled,persisted[0].low_level_alert_active,persisted[0].abnormal_alert_active],[settingId,false,false,false]);
    }
    if(!measurementComplete)mark(measurementFailedAt);
  }
  mark("ordinary-fuel-measure-final-custody");
  assert.equal(await cloneSql(`SELECT concat_ws('|',
    (SELECT count(*) FROM public.generator_fuel_alert_settings WHERE tenant_id=${tenantId} AND site_id=${siteId} AND is_enabled),
    (SELECT count(*) FROM public.powerhub_fuel_alert_dispatches WHERE tenant_id=${tenantId} AND site_id=${siteId} AND setting_id=${settingId}),
    (SELECT count(*) FROM public.powerhub_user_notifications WHERE tenant_id=${tenantId} AND entity_type='generator_fuel_alert' AND entity_id='${settingId}')
  )`),"0|2|2");
  assert.deepEqual([await stock(sourceId),await stock(destinationId)],[5,0]);
  assert.equal(await cashBoundary(),before,"measured fuel and internal alerts must not move cash or create provider queue rows");
  assert.equal(process.env.POWERHUB_BLOCK_REAL_SMS,"true");
  assert.ok(measurementComplete);
  console.log("PR359_CBA_FIRST_COMPANY_MEASURED_FUEL_PASS mounted_owner=true historical_no_fill=true actual_litres=6 hour_delta=3 litre_per_hour=2 four_readings_exact_replay=true synthetic_internal_alerts=2 no_duplicate=true setting_disabled=true external_queue_unchanged=true stock_cash_unchanged=true provider_started=0 hosted=false release_authorized=false");
}
