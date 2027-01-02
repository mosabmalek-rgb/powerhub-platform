// Native synthetic messaging config continuation after verified tenant provisioning.
// No provider, scheduler or real delivery; run after staff verification, before invoice/financial continuations.
import fs from "node:fs";
import path from "node:path";
import {request} from "node:http";
import {isDeepStrictEqual} from "node:util";
const temp=process.env.RUNNER_TEMP||"",revision=process.env.GITHUB_SHA||"";
const base={format:"powerhub-cba-native-local-message-config-v1",revision,syntheticOnly:true,hosted:false,
 realOwnerAuthorized:false,releaseAuthorized:false,wholeStackTeardownRequired:true,deliveryVerified:false,schedulerVerified:false};
const require=v=>{if(!v)throw Error("guard");};
const uuid=x=>typeof x==="string"&&/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(x);
const positive=x=>Number.isSafeInteger(x)&&x>0;
const read=p=>fs.readFileSync(p,"utf8"),json=JSON.parse;
let invoked=false;
export async function verifyNativeMessageConfig(ctx){
 const out=path.join(temp,"cba-native-local-message-config-evidence.json");
 let stage="scope",templatesVerified=false,automationVerified=false,zeroDispatch=false;
 const observations={};
 try{
  require(!invoked);invoked=true;
  require(process.env.POWERHUB_CBA_NATIVE_MESSAGE_CONFIG==="1"&&!process.env.POWERHUB_CBA_NATIVE_PAYMENT_RECEIPT_FIXTURE&&
   process.env.POWERHUB_CBA_NATIVE_STAFF_FIXTURE==="1"&&process.env.POWERHUB_CBA_NATIVE_TENANT_OWNER_FIXTURE==="1"&&process.env.POWERHUB_CBA_NATIVE_FIRST_OWNER_FIXTURE==="1"&&
   process.env.POWERHUB_CBA_NATIVE_REFERENCE_APP_PROOF==="1"&&process.env.POWERHUB_CBA_NATIVE_AUTH_LINKAGE_PROOF==="1"&&
   process.env.POWERHUB_CBA_NATIVE_REST_PROOF==="1"&&process.env.POWERHUB_CBA_REPAIRED_STORAGE_PREP==="1"&&
   process.env.GITHUB_ACTIONS==="true"&&process.env.GITHUB_REF==="refs/heads/test/cba-runtime-integration-20261207"&&
   /^[a-f0-9]{40}$/.test(revision)&&path.isAbsolute(temp)&&!process.env.VERCEL&&!process.env.VERCEL_ENV);
  const {binding,api,anonKey,catalogSql,before,seed,projSql,inventorySql,tenantId,siteId,ownerId,ownerSubject,ownerDevice,ownerBearer}=ctx;
  const {sql}=binding;
  require(binding.revision===revision&&binding.temp===temp&&binding.localProject===path.join(temp,"pr359-cba-independent-restore")&&
   fs.realpathSync(binding.localProject)===binding.localProject&&!fs.lstatSync(path.join(binding.localProject,"supabase/.temp/project-ref"),{throwIfNoEntry:false})&&
   api.protocol==="http:"&&["127.0.0.1","localhost"].includes(api.hostname)&&api.port===binding.port&&
   api.origin===process.env.SUPABASE_URL&&api.origin===process.env.VITE_SUPABASE_URL&&
   anonKey===process.env.VITE_SUPABASE_PUBLISHABLE_KEY&&anonKey!==process.env.SUPABASE_SERVICE_ROLE_KEY&&
   [tenantId,siteId,ownerId].every(positive)&&uuid(ownerSubject)&&uuid(ownerDevice)&&typeof ownerBearer==="string");
  stage="same-revision-tenant-owner-receipt";
  const prior=json(read(path.join(temp,"cba-native-local-tenant-owner-fixture-evidence.json")));
  require(prior.format==="powerhub-cba-native-local-tenant-owner-fixture-v1"&&prior.revision===revision&&prior.syntheticOnly===true&&
   prior.companyCreated===true&&prior.sameOperationReplay===true&&prior.ownerPasswordHandoff===true&&prior.ownerBranchVerified===true&&
   prior.realOwnerAuthorized===false&&prior.staffCreationVerified===false&&prior.hosted===false&&prior.releaseAuthorized===false);
  const staff=json(read(path.join(temp,"cba-native-local-staff-fixture-evidence.json")));
  require(staff.format==="powerhub-cba-native-local-staff-fixture-v1"&&staff.revision===revision&&staff.syntheticOnly===true&&staff.staffCreationVerified===true&&staff.defaultRightsVerified===true&&staff.customRightsVerified===true&&staff.exactPersistedAssignments===true&&staff.hosted===false&&staff.releaseAuthorized===false);
  const inv=json(sql(inventorySql));
  require(inv.result==="ONE_OWNER_REQUIRES_IDENTITY_AND_LOGIN_PROOF"&&inv.retained_privileged_profiles===1&&inv.eligible_owner_profile_shape===1&&
   inv.historical_trial_admin_routines_with_nonowner_access===0&&inv.release_authorized===false&&
   isDeepStrictEqual(json(sql(catalogSql)),before)&&isDeepStrictEqual(json(sql(projSql)),seed));
  require(sql(`SELECT current_database()='postgres' AND current_user='postgres' AND session_user='postgres' AND inet_server_addr() IS NULL
   AND NOT pg_is_in_recovery() AND current_setting('cron.launch_active_jobs',true)='off'
   AND current_setting('cron.database_name',true)='pr359_cba_cron_idle' AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle'
   AND (SELECT count(*) FROM auth.users)=4 AND (SELECT count(*) FROM public.users)=4
   AND EXISTS(SELECT FROM public.users WHERE id=${ownerId} AND auth_user_id='${ownerSubject}' AND email='cba-native-first-tenant-owner@example.invalid'
    AND role='user' AND platform_role IS NULL AND NOT must_change_password)
   AND (SELECT count(*) FROM public.tenants)=1 AND (SELECT count(*) FROM public.sites)=1
   AND EXISTS(SELECT FROM public.tenant_members WHERE tenant_id=${tenantId} AND user_id=${ownerId} AND role='owner' AND is_active)
   AND EXISTS(SELECT FROM public.sites WHERE id=${siteId} AND tenant_id=${tenantId})
   AND (SELECT count(*) FROM public.staff_profiles WHERE tenant_id=${tenantId} AND role<>'owner')=2
   AND NOT EXISTS(SELECT FROM public.notification_messages) AND NOT EXISTS(SELECT FROM public.invoices) AND NOT EXISTS(SELECT FROM public.powerhub_message_automations WHERE enabled);`)==="t");
  stage="mounted-ordinary-message-config";
  process.env.POWERHUB_BLOCK_REAL_SMS="true";
  const [{default:express},{createExpressMiddleware},{appRouter},{createContext}]=await Promise.all([
   import("express"),import("@trpc/server/adapters/express"),import("../server/routers.ts"),import("../server/_core/context.ts"),
  ]);
  const getRoutes=["auth.me","powerhub.sites.list","powerhub.unifiedMessaging.templates","powerhub.unifiedMessaging.automations"];
  const postRoutes=["powerhub.unifiedMessaging.saveTemplate","powerhub.unifiedMessaging.saveAutomation","powerhub.unifiedMessaging.setAutomationState"];
  const permitted=(method,pathname)=>(method==="GET"?getRoutes:method==="POST"?postRoutes:[]).includes(pathname.replace(/^\/api\/trpc\//,""))&&pathname.startsWith("/api/trpc/");
  const app=express();
  app.use((req,res,next)=>{if(!permitted(req.method,req.url.split("?")[0]))return res.sendStatus(404);next();});
  app.use(express.json({limit:"64kb"}));
  app.use("/api/trpc",createExpressMiddleware({router:appRouter,createContext}));
  const server=app.listen(0,"127.0.0.1");
  try{
   await new Promise((resolve,reject)=>{if(server.listening)resolve();else{server.once("listening",resolve);server.once("error",reject);}});
   const address=server.address();require(address&&typeof address==="object"&&address.address==="127.0.0.1");
   const call=(route,bearer,device,input,mutation=false)=>new Promise((resolve,reject)=>{
    const pathname="/api/trpc/"+route,method=mutation?"POST":"GET";
    require(permitted(method,pathname));
    const query=!mutation&&input?"?"+new URLSearchParams({input:JSON.stringify({json:input})}).toString():"";
    const body=mutation?JSON.stringify({json:input}):undefined;
    const req=request({host:"127.0.0.1",port:address.port,path:pathname+query,method,
     headers:{accept:"application/json","content-type":"application/json",authorization:"Bearer "+bearer,"x-powerhub-device-id":device}},res=>{
     let bytes="";res.setEncoding("utf8");res.on("data",chunk=>{bytes+=chunk;if(bytes.length>100000)req.destroy(Error("app bound"));});
     res.on("end",()=>{try{const envelope=json(bytes);resolve({status:res.statusCode,data:envelope?.result?.data?.json,code:envelope?.error?.json?.data?.code});}catch{reject(Error("app json"));}});
     res.on("error",reject);
    });req.setTimeout(30000,()=>req.destroy(Error("app deadline")));req.on("error",reject);req.end(body);
   });
   const ownerCall=(route,input,mutation=false)=>call(route,ownerBearer,ownerDevice,input,mutation);
   const ownSite=r=>r.status===200&&Array.isArray(r.data)&&r.data.length===1&&r.data[0]?.id===siteId&&r.data[0]?.tenantId===tenantId;
   const owner=await ownerCall("auth.me");
   require(owner.status===200&&owner.data?.id===ownerId&&owner.data?.openId===ownerSubject&&owner.data?.email==="cba-native-first-tenant-owner@example.invalid"&&
    owner.data?.role==="user"&&owner.data?.platformRole===null&&owner.data?.mustChangePassword===false);
   require(ownSite(await ownerCall("powerhub.sites.list")));

   stage="ordinary-template-creation";
   const events=["invoice_issued","invoice_overdue","payment_received","subscriber_created","service_alert"];
   const templates=[];
   for(const eventType of events){
    const name="CBA synthetic "+eventType,body="Synthetic message fixture only.";
    const result=await ownerCall("powerhub.unifiedMessaging.saveTemplate",{siteId,name,channel:"sms",eventType,body,variables:[],isActive:true},true);
    observations[eventType]=result.status;
    require(result.status===200&&positive(result.data?.id));
    templates.push({id:result.data.id,eventType,name,body});
   }
   stage="ordinary-template-readback";
   const listed=await ownerCall("powerhub.unifiedMessaging.templates",{siteId,channel:"sms"});
   require(listed.status===200&&Array.isArray(listed.data)&&templates.every(t=>listed.data.some(x=>x.id===t.id&&x.tenantId===tenantId&&x.eventType===t.eventType&&x.name===t.name&&x.body===t.body&&x.isActive===true)));
   templatesVerified=true;
   stage="ordinary-disabled-invoice-automation";
   const templateId=templates[0].id;
   const name="CBA synthetic disabled invoice rule";
   const automationInput={siteId,templateId,name,eventType:"invoice_issued",sendType:"automatic",scheduleType:"none",timezone:"Asia/Gaza",audience:{},triggerConfig:{},enabled:false};
   const saved=await ownerCall("powerhub.unifiedMessaging.saveAutomation",automationInput,true);
   observations.automation=saved.status;
   require(saved.status===200&&positive(saved.data?.id));
   const automationId=saved.data.id;
   const disabled=await ownerCall("powerhub.unifiedMessaging.setAutomationState",{siteId,automationId,enabled:false,archived:false},true);
   require(disabled.status===200&&disabled.data?.id===automationId&&disabled.data?.enabled===false&&disabled.data?.archived===false);
   const automations=await ownerCall("powerhub.unifiedMessaging.automations",{siteId});
   require(automations.status===200&&Array.isArray(automations.data)&&automations.data.filter(x=>x.id===automationId).length===1&&automations.data.some(x=>x.id===automationId&&x.tenantId===tenantId&&x.siteId===siteId&&x.templateId===templateId&&x.eventType==="invoice_issued"&&x.sendType==="automatic"&&x.enabled===false&&x.name===name));
   automationVerified=true;
   stage="durable-no-dispatch";
   require(sql(`SELECT NOT EXISTS(SELECT FROM public.notification_messages) AND NOT EXISTS(SELECT FROM public.invoices) AND NOT EXISTS(SELECT FROM public.powerhub_message_automations WHERE enabled) AND (SELECT count(*) FROM public.powerhub_message_templates WHERE tenant_id=${tenantId} AND name LIKE 'CBA synthetic %')=5 AND (SELECT count(*) FROM public.powerhub_message_automations WHERE tenant_id=${tenantId} AND site_id=${siteId} AND id=${automationId} AND NOT enabled)=1 AND current_setting('cron.launch_active_jobs',true)='off' AND current_setting('cron.database_name',true)='pr359_cba_cron_idle' AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle';`)==="t");
   zeroDispatch=true;
   // Native negative ingress only. All state is the already-verified synthetic fixture.
   // No usable scheduler credential is configured, so even a regression cannot authorize execution.
   stage="native-preparation-snapshot-before";
   const snapshot=()=>json(sql(`SELECT jsonb_build_object(
    'messages',(SELECT count(*) FROM public.notification_messages),
    'invoices',(SELECT count(*) FROM public.invoices),
    'templates',(SELECT md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY t.id)::text,'[]')) FROM public.powerhub_message_templates t),
    'automations',(SELECT md5(coalesce(jsonb_agg(to_jsonb(a) ORDER BY a.id)::text,'[]')) FROM public.powerhub_message_automations a),
    'runs',(SELECT count(*) FROM public.powerhub_message_automation_runs),
    'parked',current_setting('cron.launch_active_jobs',true)='off' AND current_setting('cron.database_name',true)='pr359_cba_cron_idle' AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle',
    'workerExtensions',(SELECT count(*) FROM pg_extension WHERE extname IN ('pg_cron','pg_net')),
    'cronNamespaceAbsent',to_regnamespace('cron') IS NULL,
    'netQueueAbsent',to_regclass('net.http_request_queue') IS NULL
   )::text;`));
   const priorState=snapshot();
   stage="native-preparation-state-before";
   const countsOk=[priorState.messages,priorState.invoices,priorState.runs,priorState.workerExtensions].every(n=>Number.isSafeInteger(n)&&n>=0);
   observations.nativePreparationBaseline=countsOk?{messages:priorState.messages,invoices:priorState.invoices,runs:priorState.runs,workerExtensions:priorState.workerExtensions,parked:priorState.parked===true,cronNamespaceAbsent:priorState.cronNamespaceAbsent===true,netQueueAbsent:priorState.netQueueAbsent===true}:null;
   console.log("PR359_CBA_NATIVE_LOCAL_SCHEDULER_PREPARATION_BASELINE "+JSON.stringify(observations.nativePreparationBaseline));
   require(countsOk&&priorState.messages===0&&priorState.invoices===0&&priorState.runs===0&&priorState.parked===true&&
    priorState.workerExtensions===0&&priorState.cronNamespaceAbsent===true&&priorState.netQueueAbsent===true);
   const localEnv={POWERHUB_CLEAN_LAUNCH_PHASE:"synthetic-local-preparation",POWERHUB_CLOUDFLARE_PAGES:"1",CRON_SECRET:""};
   const priorEnv=Object.fromEntries(Object.keys(localEnv).map(key=>[key,process.env[key]]));
   let guardedServer;
   try{
    Object.assign(process.env,localEnv);
    stage="native-preparation-admission-import";
    const {cleanLaunchMessagingBlocked}=await import("../server/launch-messaging-admission.ts");
    stage="native-preparation-admission-guard";
    require(cleanLaunchMessagingBlocked()&&process.env.CRON_SECRET===""&&process.env.POWERHUB_BLOCK_REAL_SMS==="true");
    stage="native-preparation-app-import";
    const {createPowerHubApp}=await import("../server/_core/index.ts");
    // Pages flag prevents index.ts from auto-starting the normal server.
    require(process.env.POWERHUB_CLOUDFLARE_PAGES==="1"&&process.env.CRON_SECRET==="");
    stage="native-preparation-app-listen";
    guardedServer=createPowerHubApp().listen(0,"127.0.0.1");
    await new Promise((resolve,reject)=>{if(guardedServer.listening)resolve();else{guardedServer.once("listening",resolve);guardedServer.once("error",reject);}});
    const addr=guardedServer.address();require(addr&&typeof addr==="object"&&addr.address==="127.0.0.1"&&Number.isInteger(addr.port)&&addr.port>0&&addr.port<=65535);
    // The global fetch guard is intentionally bound to the local Supabase origin.
    // Keep it unchanged. This one listener uses the same exact loopback node:http
    // transport as normal fixture requests, with no redirects, credentials or body.
    const scheduledRoutes=["process-invoice-notifications","subscriber-retention","payment-documentation-retention"];
    const requestDenial=route=>new Promise((resolve,reject)=>{
     require(scheduledRoutes.includes(route));
     const req=request({host:"127.0.0.1",port:addr.port,path:"/api/scheduled/"+route,method:"POST",agent:false},res=>{
      let bytes="";res.setEncoding("utf8");res.on("data",chunk=>{bytes+=chunk;if(bytes.length>1024)req.destroy(Error("response bound"));});
      res.on("end",()=>{try{resolve({status:res.statusCode,body:json(bytes)});}catch{reject(Error("response json"));}});
      res.on("error",reject);
     });
     req.setTimeout(5000,()=>req.destroy(Error("loopback deadline")));req.on("error",reject);req.end();
    });
    observations.nativePreparationStatuses=[];
    for(const [index,route] of scheduledRoutes.entries()){
     stage="native-preparation-request-"+(index+1);
     const res=await requestDenial(route);
     observations.nativePreparationStatuses.push(res.status);
     console.log("PR359_CBA_NATIVE_LOCAL_SCHEDULER_PREPARATION_RESPONSE index="+(index+1)+" http="+res.status);
     stage="native-preparation-response-"+(index+1);
     require(res.status===410&&isDeepStrictEqual(res.body,{error:"scheduled_jobs_disabled"}));
     stage="native-preparation-snapshot-after-"+(index+1);
     require(isDeepStrictEqual(snapshot(),priorState));
    }
    stage="native-preparation-receipt";
    observations.nativePreparationIngressDenied=true;
    observations.durableStateUnchanged=true;
    observations.nativeSchedulerExecutionVerified=false;
   }finally{
    if(guardedServer){guardedServer.closeAllConnections();await new Promise(resolve=>guardedServer.close(resolve));}
    for(const [key,value] of Object.entries(priorEnv)){if(value===undefined)delete process.env[key];else process.env[key]=value;}
   }
   console.log("PR359_CBA_NATIVE_LOCAL_SCHEDULER_PREPARATION_DENIAL_PASS ingress_410=3 unchanged_empty_queue=true durable_config_unchanged=true valid_credential_not_tested=true bounded_execution_verified=false hosted=false release_authorized=false");
  }finally{server.closeAllConnections();await new Promise(resolve=>server.close(resolve));}
  stage="final-catalog";
  require(isDeepStrictEqual(json(sql(catalogSql)),before)&&isDeepStrictEqual(json(sql(projSql)),seed));
  fs.writeFileSync(out,JSON.stringify({...base,templatesVerified,automationVerified,zeroDispatch,observations})+"\n",{flag:"wx",mode:0o600});
  console.log("PR359_CBA_NATIVE_LOCAL_MESSAGE_CONFIG_PASS synthetic_only=true five_templates=true disabled_invoice_automation=true durable_readback=true messages=0 provider_started=0 hosted=false release_authorized=false");
 }catch(error){
  // Record only an allowlisted error category; never emit raw exceptions or SQL.
  const safeName=["Error","TypeError","SyntaxError","ReferenceError","AbortError","TimeoutError"].includes(error?.name)?error.name:"other";
  observations.failureKind=safeName;
  if(temp&&path.isAbsolute(temp))fs.writeFileSync(out,JSON.stringify({...base,stage,templatesVerified,automationVerified,zeroDispatch,observations})+"\n",{flag:"wx",mode:0o600});
  console.log("PR359_CBA_NATIVE_LOCAL_MESSAGE_CONFIG_PENDING stage="+stage+" kind="+safeName+" hosted=false");process.exitCode=1;
 }
}
