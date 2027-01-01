import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";

type OwnerCall = (route: string, bearer: string, input?: object, mutation?: boolean) =>
  Promise<{ status: number; data?: any; error?: unknown }>;

// Continuation only of the ordinary first-company disposable clone inventory
// fixture. Reuse the verified 2 filters at 10 each; no fixture SQL writes.
export async function verifyFirstCompanyMaintenanceFlow(
  ownerCall: OwnerCall, bearer: string, siteId: number, tenantId: number,
  itemId: number, warehouseId: number, cloneSql: (query: string, options?: {rollback?: boolean}) => Promise<string>, repaired = false,
) {
  const positive = (value: unknown) => {
    const n = Number(value);
    assert.ok(Number.isSafeInteger(n) && n > 0);
    return n;
  };
  [siteId,tenantId,itemId,warehouseId].forEach(positive);
  const request = async (route: string, body: object, mutation = false) => {
    const response = await ownerCall("powerhub."+route,bearer,body,mutation);
    assert.equal(response.status,200,"first-company maintenance "+route);
    assert.ok(response.data !== undefined && response.data !== null);
    return response.data;
  };
  const one = (rows: any) => {
    assert.ok(Array.isArray(rows) && rows.length === 1);
    return rows[0];
  };
  const stock = async () => one((await request("inventory.stockOverview",{siteId})).filter(
    (row: any) => Number(row.item_id) === itemId && Number(row.warehouse_id) === warehouseId));
  const financialBoundary = () => cloneSql(`SELECT concat_ws('|',
    (SELECT count(*) FROM public.account_transactions WHERE tenant_id=${tenantId}),
    (SELECT coalesce(sum(amount),0) FROM public.account_transactions WHERE tenant_id=${tenantId}),
    (SELECT count(*) FROM public.notification_messages WHERE tenant_id=${tenantId})
  )`);
  const cashBefore = await financialBoundary();
  assert.equal(Number((await stock()).on_hand_quantity),2);
  const tag=randomUUID().slice(0,8);
  const generatorName="CB-A Fixture Generator "+tag;
  const generator = await request("generators.create",{siteId,code:"CBA-GEN-"+tag,name:generatorName,fuelType:"diesel",ratedCapacityKw:"25"},true);
  const generatorId=positive(generator.id);
  const generators = await request("maintenance.listGenerators",{siteId});
  assert.equal(one(generators.filter((row:any)=>Number(row.id)===generatorId)).name,generatorName);
  const create={siteId,generatorId,orderType:"repair",priority:"normal",title:"CB-A fixture maintenance "+tag,
    reportedAt:new Date().toISOString(),operationKey:"cba:owner:maintenance:create:"+randomUUID()};
  const first=one(await request("maintenance.createWorkOrder",create,true));
  const orderId=positive(first.work_order_id);
  assert.deepEqual([first.status,first.replayed],["new",false]);
  const replay=one(await request("maintenance.createWorkOrder",create,true));
  assert.deepEqual([positive(replay.work_order_id),replay.replayed],[orderId,true]);
  const start={siteId,workOrderId:orderId,action:"start",operationKey:"cba:owner:maintenance:start:"+randomUUID()};
  if (!repaired) {
    // Original historical archive is not accepted for this operation. Pin the
    // exact candidate body and proposed one-clause correction without installing it.
    const pin = await cloneSql(`WITH f AS (
      SELECT prosrc,pg_get_functiondef(oid) AS definition,prosecdef FROM pg_proc
      WHERE oid=to_regprocedure('public.powerhub_maintenance_transition_work_order(bigint,bigint,bigint,bigint,text,text,numeric,integer,numeric,numeric,text,text)')
    ), p AS (SELECT *, E'and a.action=''transition_operation''\\n    for update;' AS anchor FROM f)
    SELECT concat_ws('|',encode(sha256(convert_to(prosrc,'UTF8')),'hex'),
      encode(sha256(convert_to(replace(prosrc,anchor,'and a.action=''transition_operation'';'),'UTF8')),'hex'),
      encode(sha256(convert_to(definition,'UTF8')),'hex'),
      encode(sha256(convert_to(replace(definition,anchor,'and a.action=''transition_operation'';'),'UTF8')),'hex'),
      ((length(prosrc)-length(replace(prosrc,anchor,'')))/length(anchor)=1),
      ((length(definition)-length(replace(definition,anchor,'')))/length(anchor)=1),
      NOT prosecdef,has_table_privilege('service_role','public.generator_maintenance_audit_events','SELECT'),
      has_table_privilege('service_role','public.generator_maintenance_audit_events','INSERT'),
      NOT has_table_privilege('service_role','public.generator_maintenance_audit_events','UPDATE'),
      NOT has_table_privilege('service_role','public.generator_maintenance_audit_events','DELETE'),
      position('pg_advisory_xact_lock(hashtextextended(p_tenant_id::text||' IN prosrc)>0) FROM p`);
    const values=pin.split("|");
    assert.equal(values.length,12);
    assert.ok(values.slice(0,4).every(v=>/^[0-9a-f]{64}$/.test(v)));
    assert.deepEqual(values.slice(4),Array(8).fill("t"));
    const actor=await cloneSql(`SELECT CASE WHEN count(*)=1 THEN min(user_id) END FROM public.tenant_members WHERE tenant_id=${tenantId} AND role='owner' AND is_active;`);
    const actorId=positive(actor);
    const denied=await ownerCall("powerhub.maintenance.transitionWorkOrder",bearer,start,true);
    assert.equal(denied.status,500,"original ordinary transition must retain its observed denial");
    // A 500 alone is not proof of rollback. Verify committed state before
    // performing the local role-bound, rollback-only diagnostic.
    const unchanged=`SELECT ((SELECT count(*) FROM public.generator_maintenance_work_orders WHERE tenant_id=${tenantId} AND site_id=${siteId} AND id=${orderId} AND status='new')=1 AND
      NOT EXISTS(SELECT FROM public.generator_maintenance_audit_events WHERE tenant_id=${tenantId} AND operation_key='${start.operationKey}'))`;
    assert.equal(await cloneSql(unchanged),"t");
    assert.equal(Number((await stock()).on_hand_quantity),2);
    assert.equal(await financialBoundary(),cashBefore);
    assert.equal(await cloneSql(`SET LOCAL ROLE service_role;
      DO $witness$ DECLARE msg text; BEGIN
        IF current_user <> 'service_role' THEN RAISE EXCEPTION 'role mismatch'; END IF;
        BEGIN
          PERFORM * FROM public.powerhub_maintenance_transition_work_order(${tenantId},${siteId},${actorId},${orderId},'start',null,null,null,0,0,null,'${start.operationKey}');
          RAISE EXCEPTION 'ORIGINAL_MAINTENANCE_UNEXPECTED_SUCCESS';
        EXCEPTION WHEN insufficient_privilege THEN
          GET STACKED DIAGNOSTICS msg=MESSAGE_TEXT;
          IF msg <> 'permission denied for table generator_maintenance_audit_events' THEN RAISE; END IF;
        END;
      END $witness$; RESET ROLE;
      ${unchanged}`,{rollback:true}),"t");
    assert.equal(await cloneSql(unchanged),"t");
    assert.equal(Number((await stock()).on_hand_quantity),2);
    assert.equal(await financialBoundary(),cashBefore);
    console.log("PR359_CBA_MAINTENANCE_ORIGINAL_PENDING sqlstate=42501 immutable_audit_row_lock=true ordinary_denial=true no_transition=true repair_installed=false hosted=false release_authorized=false pins="+values.slice(0,4).join("|"));
    return;
  }
  const started=one(await request("maintenance.transitionWorkOrder",start,true));
  assert.equal(started.status,"in_progress");
  const issue={siteId,workOrderId:orderId,itemId,warehouseId,quantity:1,notes:"CB-A fixture filter",
    operationKey:"cba:owner:maintenance:issue:"+randomUUID()};
  const part=one(await request("maintenance.addPart",issue,true));
  const partId=positive(part.part_id),movementId=positive(part.stock_movement_id);
  assert.deepEqual([Number(part.quantity),Number(part.unit_cost),Number(part.total_cost_amount),part.replayed],[1,10,10,false]);
  const issueReplay=one(await request("maintenance.addPart",issue,true));
  assert.deepEqual([positive(issueReplay.part_id),positive(issueReplay.stock_movement_id),issueReplay.replayed],[partId,movementId,true]);
  assert.equal(Number((await stock()).on_hand_quantity),1);
  const complete={siteId,workOrderId:orderId,action:"complete",workSummary:"Fixture filter replaced and tested",
    downtimeMinutes:15,laborCost:0,externalServiceCost:0,operationKey:"cba:owner:maintenance:complete:"+randomUUID()};
  const closed=one(await request("maintenance.transitionWorkOrder",complete,true));
  assert.deepEqual([positive(closed.work_order_id),closed.status,Number(closed.total_cost_amount),closed.replayed],[orderId,"completed",10,false]);
  const closeReplay=one(await request("maintenance.transitionWorkOrder",complete,true));
  assert.deepEqual([positive(closeReplay.work_order_id),closeReplay.status,Number(closeReplay.total_cost_amount),closeReplay.replayed],[orderId,"completed",10,true]);
  const listed=one((await request("maintenance.listWorkOrders",{siteId,generatorId})).filter((row:any)=>Number(row.work_order_id)===orderId));
  assert.deepEqual([listed.status,Number(listed.parts_cost),Number(listed.total_cost_amount),Number(listed.downtime_minutes)],["completed",10,10,15]);
  const parts=one(await request("maintenance.listParts",{siteId,workOrderId:orderId}));
  assert.deepEqual([positive(parts.part_id),positive(parts.stock_movement_id),Number(parts.quantity)],[partId,movementId,1]);
  assert.equal(Number((await stock()).on_hand_quantity),1);
  assert.equal(await cloneSql(`SELECT concat_ws('|',
    (SELECT count(*) FROM public.generators WHERE tenant_id=${tenantId} AND site_id=${siteId} AND id=${generatorId}),
    (SELECT count(*) FROM public.generator_maintenance_work_orders WHERE tenant_id=${tenantId} AND site_id=${siteId} AND id=${orderId} AND generator_id=${generatorId} AND status='completed' AND parts_cost=10 AND total_cost_amount=10),
    (SELECT count(*) FROM public.generator_maintenance_work_order_parts WHERE tenant_id=${tenantId} AND work_order_id=${orderId}),
    (SELECT count(*) FROM public.generator_maintenance_work_order_parts WHERE tenant_id=${tenantId} AND work_order_id=${orderId} AND id=${partId} AND item_id=${itemId} AND warehouse_id=${warehouseId} AND stock_movement_id=${movementId} AND quantity=1 AND total_cost_amount=10),
    (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=${tenantId} AND site_id=${siteId} AND id=${movementId} AND item_id=${itemId} AND warehouse_id=${warehouseId} AND movement_type='issue' AND quantity=1),
    (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=${tenantId} AND site_id=${siteId} AND item_id=${itemId} AND warehouse_id=${warehouseId})
  )`),"1|1|1|1|1|2");
  assert.equal(await financialBoundary(),cashBefore,"maintenance part consumption must not move cash or send a notification");
  console.log("PR359_CBA_FIRST_COMPANY_MAINTENANCE_FLOW_PASS mounted_owner=true generator=true work_order_completed=true stock_2_to_1=true cost_10=true exact_replay=true cash_unchanged=true hosted=false release_authorized=false");
}
