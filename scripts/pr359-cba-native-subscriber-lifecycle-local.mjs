// Native, isolated subscriber lifecycle proof; ordinary mounted route helper only.
import fs from "node:fs";
import path from "node:path";
import assert from "node:assert/strict";
import {request} from "node:http";
import {createHash,randomUUID} from "node:crypto";
import superjson from "superjson";
import {verifyFirstCompanySubscriberLifecycle} from "./pr359-cba-first-company-subscriber-lifecycle.ts";
import {verifyPeerCatalog} from "./pr359-cba-verify-repaired-peer.mjs";
const temp=process.env.RUNNER_TEMP||"",revision=process.env.GITHUB_SHA||"";
const base={format:"powerhub-cba-native-local-subscriber-lifecycle-v1",revision,syntheticOnly:true,hosted:false,releaseAuthorized:false};
const read=p=>JSON.parse(fs.readFileSync(p,"utf8"));
let invoked=false;
export async function verifyNativeSubscriberLifecycle(ctx){
  const out=path.join(temp,"cba-native-local-subscriber-lifecycle-evidence.json");
  let stage="scope";
  try{
    assert.ok(!invoked);invoked=true;
    assert.equal(process.env.POWERHUB_CBA_NATIVE_SUBSCRIBER_LIFECYCLE,"1");
    for(const flag of ["POWERHUB_CBA_NATIVE_PAYMENT_RECEIPT_FIXTURE","POWERHUB_CBA_NATIVE_MESSAGE_CONFIG","POWERHUB_CBA_NATIVE_STAFF_RECOVERY","POWERHUB_CBA_NATIVE_STAFF_BROWSER","POWERHUB_CBA_NATIVE_MAINTENANCE_FIXTURE","POWERHUB_CBA_NATIVE_FUEL_FIXTURE"]) assert.ok(!process.env[flag], "mutually exclusive synthetic fixture");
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
    const joined=path.join(temp,"cba-parked-schema-join"),join=read(path.join(joined,"parked-schema-join-receipt.json"));
    assert.equal(join.revision,revision);
    const archivePath=path.join(temp,"cba-verified-baseline-candidate","verified-import.sql");
    const archiveHash=()=>createHash("sha256").update(fs.readFileSync(archivePath)).digest("hex");
    assert.equal(archiveHash(),join.archiveSha256);
    const deltas=verifyPeerCatalog(read(path.join(joined,"parked-original-catalog.json")),before);
    assert.deepEqual(deltas,join.deltas);
    assert.equal(process.env.POWERHUB_BLOCK_REAL_SMS,"true");
    const [{default:express},{createExpressMiddleware},{appRouter},{createContext}]=await Promise.all([import("express"),import("@trpc/server/adapters/express"),import("../server/routers.ts"),import("../server/_core/context.ts")]);
    const getRoutes=["auth.me","powerhub.sites.list","powerhub.subscribers.list","powerhub.subscribers.archived"];
    const postRoutes=["powerhub.subscribers.create","powerhub.subscribers.lifecycle"];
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
      stage="ordinary-subscriber-create";
      const input={siteId,fullName:"CB-A Fixture Lifecycle Subscriber",phone:"0590000927",subscriptionType:"residential",clientOperationId:randomUUID()};
      const first=await ownerCall("powerhub.subscribers.create",ownerBearer,input,true);
      assert.equal(first.status,200);const subscriberId=Number(first.data?.id);
      assert.ok(Number.isSafeInteger(subscriberId)&&subscriberId>0);
      const repeat=await ownerCall("powerhub.subscribers.create",ownerBearer,input,true);
      assert.equal(repeat.status,200);assert.equal(Number(repeat.data?.id),subscriberId);assert.equal(repeat.data?.replayed,true);
      assert.equal(sql(`SELECT (SELECT count(*) FROM public.subscribers)=1 AND EXISTS(SELECT FROM public.subscribers WHERE id=${subscriberId} AND site_id=${siteId} AND tenant_id=${tenantId} AND service_status='active' AND archived_at IS NULL) AND NOT EXISTS(SELECT FROM public.invoices) AND NOT EXISTS(SELECT FROM public.payments) AND NOT EXISTS(SELECT FROM public.account_transactions) AND NOT EXISTS(SELECT FROM public.notification_messages);`),"t");
      stage="ordinary-subscriber-lifecycle";
      await verifyFirstCompanySubscriberLifecycle(ownerCall,ownerBearer,siteId,tenantId,subscriberId,sql);
    }finally{server.closeAllConnections();await new Promise(resolve=>server.close(resolve));}
    stage="final-catalog";
    assert.equal(archiveHash(),join.archiveSha256);
    assert.deepEqual(JSON.parse(sql(catalogSql)),before);assert.deepEqual(JSON.parse(sql(projSql)),seed);
    fs.writeFileSync(out,JSON.stringify({...base,ordinarySubscriberLifecycle:true,exactReplay:true,quotaUsage:true,ledgerUnchanged:true,purgeStarted:false,providerStarted:0,catalogUnchanged:true})+"\n",{flag:"wx",mode:0o600});
    console.log("PR359_CBA_NATIVE_LOCAL_SUBSCRIBER_LIFECYCLE_PASS mounted_owner=true subscriber_create_replay=true suspend_activate_archive_restore=true exact_replays=4 quota_usage=true ledger_unchanged=true purge_started=false catalog_unchanged=true provider_started=0 hosted=false release_authorized=false");
  }catch{
    if(temp&&path.isAbsolute(temp))fs.writeFileSync(out,JSON.stringify({...base,stage})+"\n",{flag:"wx",mode:0o600});
    console.log("PR359_CBA_NATIVE_LOCAL_SUBSCRIBER_LIFECYCLE_PENDING stage="+stage+" hosted=false");process.exitCode=1;
  }
}
