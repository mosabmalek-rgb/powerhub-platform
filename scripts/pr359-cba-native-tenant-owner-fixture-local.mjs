// Same-process continuation of successful native synthetic first-owner proof.
// No credential files, no production initializer or service-role extension.
import fs from "node:fs";
import path from "node:path";
import {randomBytes,randomUUID} from "node:crypto";
import {request} from "node:http";
import {isDeepStrictEqual} from "node:util";
const temp=process.env.RUNNER_TEMP||"",revision=process.env.GITHUB_SHA||"";
const base={format:"powerhub-cba-native-local-tenant-owner-fixture-v1",revision,syntheticOnly:true,hosted:false,
 realOwnerAuthorized:false,staffCreationVerified:false,releaseAuthorized:false,wholeStackTeardownRequired:true};
const require=v=>{if(!v)throw Error("guard");};
const uuid=x=>typeof x==="string"&&/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(x);
const positive=x=>Number.isSafeInteger(x)&&x>0;
const read=p=>fs.readFileSync(p,"utf8"),json=JSON.parse;
let invoked=false;
export async function verifyNativeTenantOwnerFixture(ctx){
 const out=path.join(temp,"cba-native-local-tenant-owner-fixture-evidence.json");
 let stage="scope",companyCreated=false,sameOperationReplay=false,ownerPasswordHandoff=false,ownerBranchVerified=false;
 let staffContext,tenantReceiptWritten=false;
 const observations={createStatus:null,replayStatus:null,temporaryLoginStatus:null,passwordUpdateStatus:null,replacementLoginStatus:null};
 try{
  require(!invoked);invoked=true;
  require(process.env.POWERHUB_CBA_NATIVE_TENANT_OWNER_FIXTURE==="1"&&
   process.env.POWERHUB_CBA_NATIVE_FIRST_OWNER_FIXTURE==="1"&&process.env.POWERHUB_CBA_NATIVE_REFERENCE_APP_PROOF==="1"&&
   process.env.POWERHUB_CBA_NATIVE_AUTH_LINKAGE_PROOF==="1"&&process.env.POWERHUB_CBA_NATIVE_REST_PROOF==="1"&&
   process.env.POWERHUB_CBA_REPAIRED_STORAGE_PREP==="1"&&process.env.GITHUB_ACTIONS==="true"&&
   process.env.GITHUB_REF==="refs/heads/test/cba-runtime-integration-20261207"&&
   /^[a-f0-9]{40}$/.test(revision)&&path.isAbsolute(temp)&&!process.env.VERCEL&&!process.env.VERCEL_ENV);
  const {subject,device,binding,api,anonKey,platformBearer,catalogSql,before,seed,projSql,inventorySql}=ctx;
  const {sql}=binding;
  require(binding.revision===revision&&binding.temp===temp&&binding.localProject===path.join(temp,"pr359-cba-independent-restore")&&
   fs.realpathSync(binding.localProject)===binding.localProject&&
   !fs.lstatSync(path.join(binding.localProject,"supabase/.temp/project-ref"),{throwIfNoEntry:false})&&
   api.protocol==="http:"&&["127.0.0.1","localhost"].includes(api.hostname)&&api.port===binding.port&&
   api.origin===process.env.SUPABASE_URL&&api.origin===process.env.VITE_SUPABASE_URL&&
   anonKey===process.env.VITE_SUPABASE_PUBLISHABLE_KEY&&anonKey!==process.env.SUPABASE_SERVICE_ROLE_KEY&&
   uuid(subject)&&uuid(device)&&typeof platformBearer==="string");
  stage="same-revision-first-owner-receipt";
  const prior=json(read(path.join(temp,"cba-native-local-first-owner-fixture-evidence.json")));
  require(prior.format==="powerhub-cba-native-local-first-owner-fixture-v1"&&prior.revision===revision&&
   prior.syntheticOnly===true&&prior.nativeAuthVerified===true&&prior.oneTimeFixtureCommitted===true&&prior.normalOwnerLogin===true&&
   prior.ownerAccessVerified===true&&prior.productionInitializer===false&&prior.realOwnerAuthorized===false&&
   prior.staffCreationVerified===false&&prior.hosted===false&&prior.releaseAuthorized===false);
  const inv=json(sql(inventorySql));
  require(inv.result==="ONE_OWNER_REQUIRES_IDENTITY_AND_LOGIN_PROOF"&&inv.retained_privileged_profiles===1&&inv.eligible_owner_profile_shape===1&&
   inv.historical_trial_admin_routines_with_nonowner_access===0&&inv.release_authorized===false&&
   isDeepStrictEqual(json(sql(catalogSql)),before)&&isDeepStrictEqual(json(sql(projSql)),seed));
  const ownerEmail="cba-native-first-tenant-owner@example.invalid";
  require(sql(`SELECT current_database()='postgres' AND current_user='postgres' AND session_user='postgres' AND inet_server_addr() IS NULL
   AND NOT pg_is_in_recovery() AND current_setting('cron.launch_active_jobs',true)='off'
   AND current_setting('cron.database_name',true)='pr359_cba_cron_idle' AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle'
   AND (SELECT count(*) FROM auth.users)=1 AND (SELECT count(*) FROM public.users)=1
   AND EXISTS(SELECT FROM public.users WHERE auth_user_id='${subject}' AND email='cba-native-first-platform-owner@example.invalid'
     AND role='admin' AND platform_role='platform_owner' AND account_status='active')
   AND NOT EXISTS(SELECT FROM auth.users WHERE email='${ownerEmail}') AND NOT EXISTS(SELECT FROM public.tenants)
   AND NOT EXISTS(SELECT FROM public.tenant_subscriptions) AND NOT EXISTS(SELECT FROM public.tenant_members)
   AND NOT EXISTS(SELECT FROM public.sites) AND NOT EXISTS(SELECT FROM public.notification_messages);`)==="t");
  stage="mounted-ordinary-provisioning";
  // A bound local fetch is already exact native origin only. This extra
  // existing dispatch guard ensures no real SMS even inside the fixture.
  process.env.POWERHUB_BLOCK_REAL_SMS="true";
  // Exact disposable-only key for registration fingerprint and identity encryption.
  // Stable in this process for replay; never inherited, persisted or logged.
  process.env.JWT_SECRET=randomBytes(48).toString("base64url");
  const [{default:express},{createExpressMiddleware},{appRouter},{createContext}]=await Promise.all([
   import("express"),import("@trpc/server/adapters/express"),import("../server/routers.ts"),import("../server/_core/context.ts"),
  ]);
  const permitted=new Map([
   ["GET /api/trpc/auth.me",true],["GET /api/trpc/admin.ownerAccessCheck",true],
   ["POST /api/trpc/admin.createGeneratorOwnerSubscription",true],["POST /api/trpc/auth.updatePassword",true],
   ["GET /api/trpc/powerhub.sites.list",true],
  ]);
  const app=express();
  app.use((req,res,next)=>{if(!permitted.has(req.method+" "+req.url))return res.sendStatus(404);next();});
  app.use(express.json({limit:"64kb"}));
  app.use("/api/trpc",createExpressMiddleware({router:appRouter,createContext}));
  const server=app.listen(0,"127.0.0.1");
  try{
   await new Promise((resolve,reject)=>{if(server.listening)resolve();else{server.once("listening",resolve);server.once("error",reject);}});
   const address=server.address();require(address&&typeof address==="object"&&address.address==="127.0.0.1");
   const call=(route,bearer,deviceId,input,mutation=false)=>new Promise((resolve,reject)=>{
    const pathname="/api/trpc/"+route,method=mutation?"POST":"GET";
    require(permitted.has(method+" "+pathname));
    const body=mutation?JSON.stringify({json:input}):undefined;
    const req=request({host:"127.0.0.1",port:address.port,path:pathname,method,
     headers:{accept:"application/json","content-type":"application/json",authorization:"Bearer "+bearer,"x-powerhub-device-id":deviceId}},res=>{
     let bytes="";res.setEncoding("utf8");res.on("data",chunk=>{bytes+=chunk;if(bytes.length>100000)req.destroy(Error("app bound"));});
     res.on("end",()=>{try{const envelope=json(bytes);resolve({status:res.statusCode,data:envelope?.result?.data?.json,code:envelope?.error?.json?.data?.code});}catch{reject(Error("app json"));}});
     res.on("error",reject);
    });req.setTimeout(30000,()=>req.destroy(Error("app deadline")));req.on("error",reject);req.end(body);
   });
   const platform=await call("auth.me",platformBearer,device);
   require(platform.status===200&&platform.data?.openId===subject&&platform.data?.role==="admin"&&platform.data?.platformRole==="platform_owner");
   const access=await call("admin.ownerAccessCheck",platformBearer,device);
   require(access.status===200&&isDeepStrictEqual(access.data,{ownerAccess:true}));
   const temporaryPassword=randomBytes(36).toString("base64url"),replacementPassword=randomBytes(36).toString("base64url");
   const input={clientOperationId:randomUUID(),companyName:"CB-A Native Synthetic Company",ownerName:"Synthetic Native Tenant Owner",
    identityNumber:"0000927",ownerPhone:"0000000927",ownerEmail,temporaryPassword,packageCode:"advanced",
    billingCycle:"monthly",subscriptionDuration:1,trialEnabled:false};
   stage="ordinary-company-create";
   const created=await call("admin.createGeneratorOwnerSubscription",platformBearer,device,input,true);
   observations.createStatus=created.status;
   require(created.status===200&&created.data?.replayed===false);
   const keys=["tenant_id","owner_user_id","site_id","subscription_id"];
   require(keys.every(k=>positive(created.data[k])));
   const [tenantId,ownerId,siteId,subId]=keys.map(k=>created.data[k]);
   const ownerSubject=sql(`SELECT auth_user_id FROM public.users WHERE id=${ownerId} AND email='${ownerEmail}'
    AND role='user' AND platform_role IS NULL AND must_change_password;`);
   require(uuid(ownerSubject)&&ownerSubject!==subject);
   const companyCounts=()=>sql(`SELECT concat_ws('|',
    (SELECT count(*) FROM public.tenants),(SELECT count(*) FROM public.tenants WHERE id=${tenantId} AND package_code='advanced'),
    (SELECT count(*) FROM public.tenant_subscriptions),(SELECT count(*) FROM public.tenant_subscriptions WHERE id=${subId} AND tenant_id=${tenantId} AND package_code='advanced'),
    (SELECT count(*) FROM public.tenant_members WHERE user_id=${ownerId} AND tenant_id=${tenantId} AND role='owner' AND is_active),
    (SELECT count(*) FROM public.sites),(SELECT count(*) FROM public.sites WHERE id=${siteId} AND tenant_id=${tenantId}),
    (SELECT count(*) FROM auth.users WHERE id='${ownerSubject}' AND email='${ownerEmail}'),
    (SELECT count(*) FROM auth.users),(SELECT count(*) FROM public.users),
    (SELECT count(*) FROM public.audit_logs WHERE tenant_id=${tenantId} AND action='platform_admin_create_generator_owner_subscription'),
    (SELECT count(*) FROM public.notification_messages)
   );`);
   const expected="1|1|1|1|1|1|1|1|2|2|1|0";
   require(companyCounts()===expected);companyCreated=true;
   // Retry only after the proven committed successful response and exact
   // scoped rows; never retry an uncertain create or change the payload.
   stage="ordinary-company-exact-replay";
   const replay=await call("admin.createGeneratorOwnerSubscription",platformBearer,device,input,true);
   observations.replayStatus=replay.status;
   require(replay.status===200&&replay.data?.replayed===true&&keys.every(k=>replay.data[k]===created.data[k])&&companyCounts()===expected);
   sameOperationReplay=true;
   const ownerDevice=randomUUID();
   const signIn=secret=>fetch(new URL("/auth/v1/token?grant_type=password",api.origin),{
    method:"POST",redirect:"error",signal:AbortSignal.timeout(10000),headers:{apikey:anonKey,"content-type":"application/json"},
    body:JSON.stringify({email:ownerEmail,password:secret}),
   });
   stage="ordinary-tenant-owner-temporary-login";
   const initial=await signIn(temporaryPassword);
   observations.temporaryLoginStatus=initial.status;
   require(initial.status===200);
   const first=await initial.json();
   require(first.user?.id===ownerSubject&&typeof first.access_token==="string");
   const pending=await call("auth.me",first.access_token,ownerDevice);
   require(pending.status===200&&pending.data?.id===ownerId&&pending.data?.openId===ownerSubject&&pending.data?.mustChangePassword===true);
   const gated=await call("powerhub.sites.list",first.access_token,ownerDevice);
   require(gated.status!==200&&gated.code==="PRECONDITION_FAILED");
   stage="ordinary-tenant-owner-password-handoff";
   const changed=await call("auth.updatePassword",first.access_token,ownerDevice,{password:replacementPassword},true);
   observations.passwordUpdateStatus=changed.status;
   require(changed.status===200&&isDeepStrictEqual(changed.data,{success:true}));
   const old=await signIn(temporaryPassword);
   require(old.status===400);await old.body?.cancel();
   const ready=await signIn(replacementPassword);
   observations.replacementLoginStatus=ready.status;
   require(ready.status===200);
   const next=await ready.json();
   require(next.user?.id===ownerSubject&&typeof next.access_token==="string");
   const me=await call("auth.me",next.access_token,ownerDevice);
   require(me.status===200&&me.data?.id===ownerId&&me.data?.openId===ownerSubject&&me.data?.role==="user"&&me.data?.platformRole===null&&me.data?.mustChangePassword===false);
   ownerPasswordHandoff=true;
   stage="ordinary-tenant-owner-branch";
   const sites=await call("powerhub.sites.list",next.access_token,ownerDevice);
   require(sites.status===200&&Array.isArray(sites.data)&&sites.data.length===1&&sites.data[0]?.id===siteId&&sites.data[0]?.tenantId===tenantId);
   require(companyCounts()===expected&&sql(`SELECT count(*) FROM public.users WHERE id=${ownerId} AND auth_user_id='${ownerSubject}' AND must_change_password=false;`)==="1");
   ownerBranchVerified=true;
   if(process.env.POWERHUB_CBA_NATIVE_STAFF_FIXTURE==="1"){
    // Elected normal tenant owner session in memory only; no persisted bearer.
    staffContext={binding,api,anonKey,catalogSql,before,seed,projSql,inventorySql,
      tenantId,siteId,ownerId,ownerSubject,ownerDevice,ownerBearer:next.access_token,platformBearer,platformDevice:device};
   }
   // Synthetic stack is deliberately discarded; never output the reusable
   // temporary/replacement passwords, bearer, or Auth subject.
  }finally{server.closeAllConnections();await new Promise(resolve=>server.close(resolve));}
  stage="final-catalog";
  require(isDeepStrictEqual(json(sql(catalogSql)),before)&&isDeepStrictEqual(json(sql(projSql)),seed));
  fs.writeFileSync(out,JSON.stringify({...base,companyCreated,sameOperationReplay,ownerPasswordHandoff,ownerBranchVerified,observations})+"\n",{flag:"wx",mode:0o600});
  tenantReceiptWritten=true;
  console.log("PR359_CBA_NATIVE_LOCAL_TENANT_OWNER_FIXTURE_PASS synthetic_only=true ordinary_company=true package_both=true exact_replay=true native_password_handoff=true own_branch=true staff_creation=false hosted=false release_authorized=false");
 }catch{
  if(temp&&path.isAbsolute(temp))fs.writeFileSync(out,JSON.stringify({...base,stage,companyCreated,sameOperationReplay,ownerPasswordHandoff,ownerBranchVerified,observations})+"\n",{flag:"wx",mode:0o600});
  console.log("PR359_CBA_NATIVE_LOCAL_TENANT_OWNER_FIXTURE_PENDING stage="+stage+" create_status="+(observations.createStatus??"unobserved")+" replay_status="+(observations.replayStatus??"unobserved")+" hosted=false");
  process.exitCode=1;
 }
 if(tenantReceiptWritten&&process.env.POWERHUB_CBA_NATIVE_STAFF_FIXTURE){
  try{
   require(process.env.POWERHUB_CBA_NATIVE_STAFF_FIXTURE==="1"&&staffContext);
   const approvalFlags=[process.env.POWERHUB_CBA_NATIVE_PAYROLL_APPROVAL,process.env.POWERHUB_CBA_NATIVE_SETTLEMENT_APPROVAL].filter(Boolean);
   require(!process.env.POWERHUB_CBA_NATIVE_SETTLEMENT_LOCK||(process.env.POWERHUB_CBA_NATIVE_SETTLEMENT_LOCK==="1"&&process.env.POWERHUB_CBA_NATIVE_SETTLEMENT_APPROVAL==="1"&&process.env.POWERHUB_CBA_NATIVE_PAYMENT_RECEIPT_FIXTURE==="1"&&!process.env.POWERHUB_CBA_NATIVE_PAYROLL_APPROVAL));
   require(approvalFlags.length<=1&&(!approvalFlags.length||(approvalFlags[0]==="1"&&process.env.POWERHUB_CBA_NATIVE_PAYMENT_RECEIPT_FIXTURE==="1"&&["POWERHUB_CBA_NATIVE_STAFF_BROWSER","POWERHUB_CBA_NATIVE_STAFF_RECOVERY","POWERHUB_CBA_NATIVE_MESSAGE_CONFIG","POWERHUB_CBA_NATIVE_MAINTENANCE_FIXTURE","POWERHUB_CBA_NATIVE_SUBSCRIBER_LIFECYCLE","POWERHUB_CBA_NATIVE_FUEL_FIXTURE"].every(flag=>!process.env[flag]))));
   require(!(process.env.POWERHUB_CBA_NATIVE_MESSAGE_CONFIG&&process.env.POWERHUB_CBA_NATIVE_PAYMENT_RECEIPT_FIXTURE));
   require(!process.env.POWERHUB_CBA_NATIVE_STAFF_RECOVERY||(process.env.POWERHUB_CBA_NATIVE_STAFF_RECOVERY==="1"&&!(process.env.POWERHUB_CBA_NATIVE_STAFF_BROWSER||process.env.POWERHUB_CBA_NATIVE_PAYMENT_RECEIPT_FIXTURE||process.env.POWERHUB_CBA_NATIVE_MESSAGE_CONFIG||process.env.POWERHUB_CBA_NATIVE_MAINTENANCE_FIXTURE)));
   require(!process.env.POWERHUB_CBA_NATIVE_MAINTENANCE_FIXTURE||(process.env.POWERHUB_CBA_NATIVE_MAINTENANCE_FIXTURE==="1"&&!(process.env.POWERHUB_CBA_NATIVE_STAFF_BROWSER||process.env.POWERHUB_CBA_NATIVE_PAYMENT_RECEIPT_FIXTURE||process.env.POWERHUB_CBA_NATIVE_MESSAGE_CONFIG||process.env.POWERHUB_CBA_NATIVE_STAFF_RECOVERY)));
   for(const flag of ["POWERHUB_CBA_NATIVE_SUBSCRIBER_LIFECYCLE","POWERHUB_CBA_NATIVE_FUEL_FIXTURE"]){
    require(!process.env[flag]||(process.env[flag]==="1"&&["POWERHUB_CBA_NATIVE_SUBSCRIBER_LIFECYCLE","POWERHUB_CBA_NATIVE_FUEL_FIXTURE","POWERHUB_CBA_NATIVE_STAFF_BROWSER","POWERHUB_CBA_NATIVE_STAFF_RECOVERY","POWERHUB_CBA_NATIVE_PAYMENT_RECEIPT_FIXTURE","POWERHUB_CBA_NATIVE_MESSAGE_CONFIG","POWERHUB_CBA_NATIVE_MAINTENANCE_FIXTURE"].filter(other=>other!==flag).every(other=>!process.env[other])));
   }
   const {verifyNativeStaffFixture}=await import("./pr359-cba-native-staff-fixture-local.mjs");
   const approvalActor=await verifyNativeStaffFixture(staffContext);
   // Each continuation independently validates the completed same-revision staff
   // receipt. Browser failure is not a substitute for either result.
   if(process.env.POWERHUB_CBA_NATIVE_PAYMENT_RECEIPT_FIXTURE){
    require(process.env.POWERHUB_CBA_NATIVE_PAYMENT_RECEIPT_FIXTURE==="1");
    const {verifyNativeRepairedPaymentReceipt}=await import("./pr359-cba-native-repaired-payment-receipt-local.mjs");
    await verifyNativeRepairedPaymentReceipt(staffContext,approvalActor);
   }else if(process.env.POWERHUB_CBA_NATIVE_MESSAGE_CONFIG){
    require(process.env.POWERHUB_CBA_NATIVE_MESSAGE_CONFIG==="1");
    const {verifyNativeMessageConfig}=await import("./pr359-cba-native-message-config-local.mjs");
    await verifyNativeMessageConfig(staffContext);
   }else if(process.env.POWERHUB_CBA_NATIVE_MAINTENANCE_FIXTURE){
    const {verifyNativeRepairedMaintenance}=await import("./pr359-cba-native-repaired-maintenance-local.mjs");
    await verifyNativeRepairedMaintenance(staffContext);
   }else if(process.env.POWERHUB_CBA_NATIVE_SUBSCRIBER_LIFECYCLE){
    const {verifyNativeSubscriberLifecycle}=await import("./pr359-cba-native-subscriber-lifecycle-local.mjs");
    await verifyNativeSubscriberLifecycle(staffContext);
   }else if(process.env.POWERHUB_CBA_NATIVE_FUEL_FIXTURE){
    const {verifyNativeRepairedMaintenance}=await import("./pr359-cba-native-repaired-maintenance-local.mjs");
    await verifyNativeRepairedMaintenance(staffContext,"fuel");
   }
  }catch{
   console.log("PR359_CBA_NATIVE_LOCAL_STAFF_FIXTURE_PENDING stage=continuation hosted=false");
   process.exitCode=1;
  }
 }
}
