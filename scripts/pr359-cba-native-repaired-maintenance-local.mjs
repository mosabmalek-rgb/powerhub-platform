// Native, isolated maintenance proof; existing ordinary mounted route helpers only.
import fs from "node:fs";
import path from "node:path";
import assert from "node:assert/strict";
import {request} from "node:http";
import {createHash} from "node:crypto";
import superjson from "superjson";
import {verifyFirstCompanyInventoryFlow} from "./pr359-cba-first-company-inventory-flow.ts";
import {verifyFirstCompanyMaintenanceFlow} from "./pr359-cba-first-company-maintenance-flow.ts";
import {verifyFirstCompanyFuelFlow} from "./pr359-cba-first-company-fuel-flow.ts";
import {verifyPeerCatalog} from "./pr359-cba-verify-repaired-peer.mjs";
const temp=process.env.RUNNER_TEMP||"",revision=process.env.GITHUB_SHA||"";
const base={format:"powerhub-cba-native-local-repaired-maintenance-v1",revision,syntheticOnly:true,hosted:false,releaseAuthorized:false};
const read=p=>JSON.parse(fs.readFileSync(p,"utf8"));
const pins=["93533732e26a85a37fb0cfcf0a9b33ee8cf0c6d12c7f74e872f85dbb55dd88b6","725f11f91c58955ca72affdf3f8ac63b2635bdf3a87578cf09419b650e8a3c11"];
const identity="powerhub_maintenance_transition_work_order(bigint,bigint,bigint,bigint,text,text,numeric,integer,numeric,numeric,text,text)";
const pinQuery=`SELECT concat_ws('|',encode(sha256(convert_to(pg_get_functiondef(p.oid),'UTF8')),'hex'),encode(sha256(convert_to(p.prosrc,'UTF8')),'hex'),md5(jsonb_build_array(p.proowner,p.proacl,p.prosecdef,p.proconfig,p.provolatile,p.proparallel)::text),NOT p.prosecdef,has_table_privilege('service_role','public.generator_maintenance_audit_events','SELECT'),has_table_privilege('service_role','public.generator_maintenance_audit_events','INSERT'),NOT has_table_privilege('service_role','public.generator_maintenance_audit_events','UPDATE'),NOT has_table_privilege('service_role','public.generator_maintenance_audit_events','DELETE')) FROM pg_proc p WHERE p.oid=to_regprocedure('public.${identity}');`;
let invoked=false;
export async function verifyNativeRepairedMaintenance(ctx, lane="maintenance"){
  const fuel=lane==="fuel";
  const out=path.join(temp,fuel?"cba-native-local-fuel-evidence.json":"cba-native-local-repaired-maintenance-evidence.json");
  const laneBase=fuel?{...base,format:"powerhub-cba-native-local-fuel-v1"}:base;
  let stage="scope";
  try{
    assert.ok(!invoked);invoked=true;
    assert.ok(lane==="maintenance"||lane==="fuel");
    assert.equal(process.env[fuel?"POWERHUB_CBA_NATIVE_FUEL_FIXTURE":"POWERHUB_CBA_NATIVE_MAINTENANCE_FIXTURE"],"1");
    assert.ok(!process.env[fuel?"POWERHUB_CBA_NATIVE_MAINTENANCE_FIXTURE":"POWERHUB_CBA_NATIVE_FUEL_FIXTURE"]);
    for(const flag of ["POWERHUB_CBA_NATIVE_PAYMENT_RECEIPT_FIXTURE","POWERHUB_CBA_NATIVE_MESSAGE_CONFIG","POWERHUB_CBA_NATIVE_STAFF_RECOVERY","POWERHUB_CBA_NATIVE_STAFF_BROWSER","POWERHUB_CBA_NATIVE_SUBSCRIBER_LIFECYCLE"]) assert.ok(!process.env[flag], "mutually exclusive synthetic fixture");
    assert.equal(process.env.POWERHUB_CBA_NATIVE_STAFF_FIXTURE,"1");
    assert.equal(process.env.POWERHUB_CBA_NATIVE_TENANT_OWNER_FIXTURE,"1");
    assert.equal(process.env.POWERHUB_CBA_REPAIRED_STORAGE_PREP,"1");
    assert.equal(process.env.GITHUB_ACTIONS,"true");
    assert.equal(process.env.GITHUB_REF,"refs/heads/test/cba-runtime-integration-20261207");
    assert.match(revision,/^[a-f0-9]{40}$/);assert.ok(path.isAbsolute(temp)&&!process.env.VERCEL&&!process.env.VERCEL_ENV);
    const {binding,api,anonKey,catalogSql,before,seed,projSql,tenantId,siteId,ownerId,ownerSubject,ownerDevice,ownerBearer}=ctx;
    const {sql}=binding;
    assert.ok(binding.revision===revision&&binding.temp===temp&&binding.localProject===path.join(temp,"pr359-cba-independent-restore")&&fs.realpathSync(binding.localProject)===binding.localProject&&!fs.lstatSync(path.join(binding.localProject,"supabase/.temp/project-ref"),{throwIfNoEntry:false}));
    assert.ok(api.protocol==="http:"&&["127.0.0.1","localhost"].includes(api.hostname)&&api.port===binding.port&&api.origin===process.env.SUPABASE_URL&&api.origin===process.env.VITE_SUPABASE_URL&&anonKey===process.env.VITE_SUPABASE_PUBLISHABLE_KEY&&anonKey!==process.env.SUPABASE_SERVICE_ROLE_KEY);
    assert.ok([tenantId,siteId,ownerId].every(n=>Number.isSafeInteger(n)&&n>0));
    assert.match(ownerSubject,/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i);
    assert.ok(typeof ownerDevice==="string"&&/^[0-9a-f-]{36}$/i.test(ownerDevice));
    assert.ok(typeof ownerBearer==="string"&&ownerBearer.length>20);
    const staff=read(path.join(temp,"cba-native-local-staff-fixture-evidence.json"));
    assert.ok(staff.revision===revision&&staff.syntheticOnly&&staff.staffCreationVerified&&staff.defaultRightsVerified&&staff.customRightsVerified&&staff.exactPersistedAssignments&&!staff.hosted&&!staff.releaseAuthorized);
    assert.deepEqual(JSON.parse(sql(catalogSql)),before);assert.deepEqual(JSON.parse(sql(projSql)),seed);
    assert.equal(sql(`SELECT current_database()='postgres' AND current_user='postgres' AND session_user='postgres' AND inet_server_addr() IS NULL AND NOT pg_is_in_recovery()
      AND current_setting('cron.launch_active_jobs',true)='off' AND current_setting('cron.database_name',true)='pr359_cba_cron_idle' AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle'
      AND (SELECT count(*) FROM public.tenants)=1 AND (SELECT count(*) FROM public.sites)=1
      AND EXISTS(SELECT FROM public.users WHERE id=${ownerId} AND auth_user_id='${ownerSubject}' AND email='cba-native-first-tenant-owner@example.invalid' AND NOT must_change_password)
      AND EXISTS(SELECT FROM public.tenant_members WHERE tenant_id=${tenantId} AND user_id=${ownerId} AND role='owner' AND is_active)
      AND EXISTS(SELECT FROM public.sites WHERE id=${siteId} AND tenant_id=${tenantId})
      AND NOT EXISTS(SELECT FROM public.subscribers) AND NOT EXISTS(SELECT FROM public.invoices)
      AND NOT EXISTS(SELECT FROM public.payments) AND NOT EXISTS(SELECT FROM public.company_accounts)
      AND NOT EXISTS(SELECT FROM public.notification_messages)
      AND NOT EXISTS(SELECT FROM public.generators) AND NOT EXISTS(SELECT FROM public.supplier_purchases)
      AND NOT EXISTS(SELECT FROM public.inventory_stock_movements) AND NOT EXISTS(SELECT FROM public.generator_maintenance_work_orders);`),"t");
    const beforePin=sql(pinQuery);assert.deepEqual(beforePin.split("|").slice(0,2),pins);
    assert.deepEqual(beforePin.split("|").slice(3),Array(5).fill("t"));
    const joined=path.join(temp,"cba-parked-schema-join"),join=read(path.join(joined,"parked-schema-join-receipt.json"));
    assert.equal(join.revision,revision);
    const archivePath=path.join(temp,"cba-verified-baseline-candidate","verified-import.sql");
    const archiveHash=()=>createHash("sha256").update(fs.readFileSync(archivePath)).digest("hex");
    assert.equal(archiveHash(),join.archiveSha256);
    const deltas=verifyPeerCatalog(read(path.join(joined,"parked-original-catalog.json")),before);
    assert.deepEqual(deltas,join.deltas);
    assert.deepEqual(deltas.filter(d=>d.identity===identity),[{identity,before:"9d5f2f29f61c255751d3c06e491065b56c65e43d1ff715cdecb69b32372a76ed",after:pins[0]}]);
    assert.equal(process.env.POWERHUB_BLOCK_REAL_SMS,"true");
    const [{default:express},{createExpressMiddleware},{appRouter},{createContext}]=await Promise.all([import("express"),import("@trpc/server/adapters/express"),import("../server/routers.ts"),import("../server/_core/context.ts")]);
    const getRoutes=["auth.me","powerhub.sites.list","powerhub.inventory.getPurchase","powerhub.inventory.stockOverview","powerhub.maintenance.listGenerators","powerhub.maintenance.listWorkOrders","powerhub.maintenance.listParts"];
    const postRoutes=["powerhub.inventory.createItem","powerhub.inventory.createSupplier","powerhub.inventory.createWarehouse","powerhub.inventory.createPurchase","powerhub.inventory.confirmPurchase","powerhub.inventory.receivePurchase","powerhub.generators.create","powerhub.maintenance.createWorkOrder","powerhub.maintenance.transitionWorkOrder","powerhub.maintenance.addPart"];
    if(fuel){getRoutes.push("powerhub.inventory.fuelWorkspaceOptions","powerhub.inventory.fuelConsumptionCostReportPeriod","powerhub.inventory.listPurchaseHeaders","powerhub.inventory.listPurchaseReceiptHeaders","powerhub.inventory.supplierLedgerStatement","powerhub.inventory.listStockMovementReport","powerhub.inventory.supplierPayablesAging","powerhub.inventory.phaseDFinancialSummary","powerhub.inventory.phaseDFinancialDetails","powerhub.inventory.listFuelReadings","powerhub.inventory.fuelConsumptionReportPeriod","powerhub.inventory.listFuelAlertSettings","powerhub.inventory.listFuelAlertDispatches");postRoutes.push("powerhub.inventory.recordFuelFill","powerhub.inventory.recordFuelReading","powerhub.inventory.upsertFuelAlertSettings");}
    const permitted=(method,pathname)=>pathname.startsWith("/api/trpc/")&&(method==="GET"?getRoutes:method==="POST"?postRoutes:[]).includes(pathname.slice(10));
    const app=express();app.use((req,res,next)=>permitted(req.method,req.url.split("?")[0])?next():res.sendStatus(404));app.use(express.json({limit:"64kb"}));app.use("/api/trpc",createExpressMiddleware({router:appRouter,createContext}));
    const server=app.listen(0,"127.0.0.1");
    try{
      await new Promise((resolve,reject)=>{if(server.listening)resolve();else{server.once("listening",resolve);server.once("error",reject);}});
      const address=server.address();assert.ok(address&&typeof address==="object"&&address.address==="127.0.0.1");
      const call=(route,bearer,device,input,mutation=false)=>new Promise((resolve,reject)=>{
        const pathname="/api/trpc/"+route,method=mutation?"POST":"GET";assert.ok(permitted(method,pathname));
        const query=!mutation&&input?"?"+new URLSearchParams({input:JSON.stringify(superjson.serialize(input))}).toString():"";
        const body=mutation?JSON.stringify(superjson.serialize(input)):undefined;
        const req=request({host:"127.0.0.1",port:address.port,path:pathname+query,method,headers:{accept:"application/json","content-type":"application/json",...(bearer?{authorization:"Bearer "+bearer,"x-powerhub-device-id":device}:{})}},res=>{
          let bytes="";res.setEncoding("utf8");res.on("data",chunk=>{bytes+=chunk;if(bytes.length>100000)req.destroy(Error("app bound"));});
          res.on("end",()=>{try{const envelope=JSON.parse(bytes);resolve({status:res.statusCode,data:envelope?.result?.data?.json,code:envelope?.error?.json?.data?.code});}catch{reject(Error("app json"));}});res.on("error",reject);
        });req.setTimeout(30000,()=>req.destroy(Error("app deadline")));req.on("error",reject);req.end(body);
      });
      const ownerCall=(route,bearer,input,mutation=false)=>{assert.equal(bearer,ownerBearer);return call(route,bearer,ownerDevice,input,mutation);};
      stage="ordinary-owner-confirmation";
      const owner=await ownerCall("auth.me",ownerBearer);
      assert.equal(owner.status,200);assert.equal(owner.data?.id,ownerId);assert.equal(owner.data?.openId,ownerSubject);
      const sites=await ownerCall("powerhub.sites.list",ownerBearer);
      assert.equal(sites.status,200);assert.ok(Array.isArray(sites.data)&&sites.data.length===1&&sites.data[0]?.id===siteId&&sites.data[0]?.tenantId===tenantId);
      stage="ordinary-inventory-receipt";
      const {itemId,warehouseId}=await verifyFirstCompanyInventoryFlow(ownerCall,ownerBearer,siteId,tenantId,sql,fuel,value=>{stage=value;});
      stage="ordinary-repaired-maintenance";
      await verifyFirstCompanyMaintenanceFlow(ownerCall,ownerBearer,siteId,tenantId,itemId,warehouseId,sql,true);
      if(fuel){stage="ordinary-fuel";await verifyFirstCompanyFuelFlow(ownerCall,ownerBearer,siteId,tenantId,sql,value=>{stage=value;});}
    }finally{server.closeAllConnections();await new Promise(resolve=>server.close(resolve));}
    stage="final-catalog";
    assert.equal(archiveHash(),join.archiveSha256);
    assert.deepEqual(JSON.parse(sql(catalogSql)),before);assert.deepEqual(JSON.parse(sql(projSql)),seed);assert.equal(sql(pinQuery),beforePin);
    fs.writeFileSync(out,JSON.stringify({...laneBase,ordinaryMaintenance:true,...(fuel?{ordinaryFuel:true,inventoryReportsVerified:true,measuredConsumptionTested:true,syntheticInternalAlertsVerified:true,alertSettingDisabled:true}:{}),oneStockIssue:true,exactReplay:true,cashUnchanged:true,providerStarted:0,catalogUnchanged:true})+"\n",{flag:"wx",mode:0o600});
    if(fuel)console.log("PR359_CBA_NATIVE_LOCAL_FUEL_PASS mounted_owner=true recorded_fill=true inventory_reports=true stock_and_cost_reconciled=true exact_replay=true cash_unchanged=true measured_consumption_tested=true synthetic_internal_alerts=2 alert_setting_disabled=true catalog_unchanged=true provider_started=0 hosted=false release_authorized=false");
    else console.log("PR359_CBA_NATIVE_LOCAL_REPAIRED_MAINTENANCE_PASS mounted_owner=true work_order_completed=true stock_2_to_1=true cost_10=true exact_replay=true cash_unchanged=true catalog_unchanged=true provider_started=0 hosted=false release_authorized=false");
  }catch{
    if(temp&&path.isAbsolute(temp))fs.writeFileSync(out,JSON.stringify({...laneBase,stage})+"\n",{flag:"wx",mode:0o600});
    console.log((fuel?"PR359_CBA_NATIVE_LOCAL_FUEL_PENDING":"PR359_CBA_NATIVE_LOCAL_REPAIRED_MAINTENANCE_PENDING")+" stage="+stage+" hosted=false");process.exitCode=1;
  }
}
