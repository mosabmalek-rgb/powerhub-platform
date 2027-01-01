// Native synthetic staff continuation, same process as successful tenant-owner
// fixture. The older guarded clone staff helper remains unchanged.
import fs from "node:fs";
import path from "node:path";
import {randomBytes,randomUUID} from "node:crypto";
import {request} from "node:http";
import {isDeepStrictEqual} from "node:util";
import {defaultStaffPermissionSelection} from "../shared/staff-permission-selection.ts";
import {powerCapabilityLabels} from "../shared/powerhub-rbac.ts";
import {tenantMenuRouteAllowed,firstPermittedTenantRoute} from "../client/src/lib/tenant-menu-access.ts";
const temp=process.env.RUNNER_TEMP||"",revision=process.env.GITHUB_SHA||"";
const base={format:"powerhub-cba-native-local-staff-fixture-v1",revision,syntheticOnly:true,hosted:false,
 realOwnerAuthorized:false,releaseAuthorized:false,wholeStackTeardownRequired:true,browserUiVerified:false};
const require=v=>{if(!v)throw Error("guard");};
const uuid=x=>typeof x==="string"&&/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(x);
const positive=x=>Number.isSafeInteger(x)&&x>0;
const read=p=>fs.readFileSync(p,"utf8"),json=JSON.parse;
const known=new Set(Object.keys(powerCapabilityLabels));
const rights=x=>Array.isArray(x)&&x.every(k=>typeof k==="string"&&known.has(k))&&new Set(x).size===x.length;
const sameRights=(a,b)=>rights(a)&&a.length===b.length&&a.every(k=>b.includes(k));
const fixtures=[
 ["cba-native-staff-default@example.invalid","Synthetic native default staff"],
 ["cba-native-staff-custom@example.invalid","Synthetic native custom staff"],
];
let invoked=false;
export async function verifyNativeStaffFixture(ctx){
 const out=path.join(temp,"cba-native-local-staff-fixture-evidence.json");
 let stage="scope",staffCreationVerified=false,defaultRightsVerified=false,customRightsVerified=false,exactPersistedAssignments=false;
 const observations=[{},{}];
 try{
  require(!invoked);invoked=true;
  require(process.env.POWERHUB_CBA_NATIVE_STAFF_FIXTURE==="1"&&
   process.env.POWERHUB_CBA_NATIVE_TENANT_OWNER_FIXTURE==="1"&&process.env.POWERHUB_CBA_NATIVE_FIRST_OWNER_FIXTURE==="1"&&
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
  const inv=json(sql(inventorySql));
  require(inv.result==="ONE_OWNER_REQUIRES_IDENTITY_AND_LOGIN_PROOF"&&inv.retained_privileged_profiles===1&&inv.eligible_owner_profile_shape===1&&
   inv.historical_trial_admin_routines_with_nonowner_access===0&&inv.release_authorized===false&&
   isDeepStrictEqual(json(sql(catalogSql)),before)&&isDeepStrictEqual(json(sql(projSql)),seed));
  require(sql(`SELECT current_database()='postgres' AND current_user='postgres' AND session_user='postgres' AND inet_server_addr() IS NULL
   AND NOT pg_is_in_recovery() AND current_setting('cron.launch_active_jobs',true)='off'
   AND current_setting('cron.database_name',true)='pr359_cba_cron_idle' AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle'
   AND (SELECT count(*) FROM auth.users)=2 AND (SELECT count(*) FROM public.users)=2
   AND EXISTS(SELECT FROM public.users WHERE id=${ownerId} AND auth_user_id='${ownerSubject}' AND email='cba-native-first-tenant-owner@example.invalid'
    AND role='user' AND platform_role IS NULL AND NOT must_change_password)
   AND (SELECT count(*) FROM public.tenants)=1 AND (SELECT count(*) FROM public.sites)=1
   AND EXISTS(SELECT FROM public.tenant_members WHERE tenant_id=${tenantId} AND user_id=${ownerId} AND role='owner' AND is_active)
   AND EXISTS(SELECT FROM public.sites WHERE id=${siteId} AND tenant_id=${tenantId})
   AND NOT EXISTS(SELECT FROM public.staff_profiles WHERE role<>'owner')
   AND NOT EXISTS(SELECT FROM public.notification_messages);`)==="t");
  stage="mounted-ordinary-staff";
  process.env.POWERHUB_BLOCK_REAL_SMS="true";
  const [{default:express},{createExpressMiddleware},{appRouter},{createContext}]=await Promise.all([
   import("express"),import("@trpc/server/adapters/express"),import("../server/routers.ts"),import("../server/_core/context.ts"),
  ]);
  const browserOpt=process.env.POWERHUB_CBA_NATIVE_STAFF_BROWSER==="1";
  const recoveryOpt=process.env.POWERHUB_CBA_NATIVE_STAFF_RECOVERY==="1";
  const payrollApprovalOpt=process.env.POWERHUB_CBA_NATIVE_PAYROLL_APPROVAL==="1",settlementApprovalOpt=process.env.POWERHUB_CBA_NATIVE_SETTLEMENT_APPROVAL==="1";
  const approvalOpt=payrollApprovalOpt||settlementApprovalOpt;
  require(!(payrollApprovalOpt&&settlementApprovalOpt)&&(!approvalOpt||(process.env.POWERHUB_CBA_NATIVE_PAYMENT_RECEIPT_FIXTURE==="1"&&!browserOpt&&!recoveryOpt&&!process.env.POWERHUB_CBA_NATIVE_MESSAGE_CONFIG&&!process.env.POWERHUB_CBA_NATIVE_MAINTENANCE_FIXTURE&&!process.env.POWERHUB_CBA_NATIVE_SUBSCRIBER_LIFECYCLE&&!process.env.POWERHUB_CBA_NATIVE_FUEL_FIXTURE)));
  require(!process.env.POWERHUB_CBA_NATIVE_STAFF_RECOVERY||(recoveryOpt&&!(process.env.POWERHUB_CBA_NATIVE_STAFF_BROWSER||process.env.POWERHUB_CBA_NATIVE_PAYMENT_RECEIPT_FIXTURE||process.env.POWERHUB_CBA_NATIVE_MESSAGE_CONFIG||process.env.POWERHUB_CBA_NATIVE_MAINTENANCE_FIXTURE||process.env.POWERHUB_CBA_NATIVE_SUBSCRIBER_LIFECYCLE||process.env.POWERHUB_CBA_NATIVE_FUEL_FIXTURE)));
  const browserReads=["powerhub.deltaSync.pull","powerhub.deltaSync.snapshot","powerhub.tariffs.list","powerhub.staff.myFeatureAccess","powerhub.sites.branchPolicy","powerhub.paymentDocumentation.access","platformAnnouncements.inbox.unreadCount","platformAnnouncements.inbox.list","powerhub.sites.anomalyAlert","powerhub.sites.multiBranchAccess","powerhub.subscribers.directoryPage","powerhub.subscribers.quota","powerhub.subscribers.securityDepositReceiptAccounts","powerhub.subscribers.securityDepositOverview","powerhub.dashboard.financialOverview","powerhub.dashboard.periodMetrics","powerhub.subscribers.list","powerhub.generators.list","powerhub.readings.page","powerhub.readingCycle.currentBounds","powerhub.dashboard.summary","powerhub.reportBranding.get"];
  const getRoutes=["auth.me","powerhub.sites.list","powerhub.staff.myAccess","powerhub.staff.allowedSubaccountRoles","powerhub.staff.permissionCatalog","powerhub.staff.list"];
  if(browserOpt)getRoutes.push(...browserReads);
  const postRoutes=["powerhub.staff.create","auth.updatePassword",...(browserOpt?["auth.releaseDevice","powerhub.offlineNumbering.reserve"]:[]),...(recoveryOpt?["powerhub.staff.resetPassword"]:[])];
  const permitted=(method,pathname)=>pathname.startsWith("/api/trpc/")&&pathname.slice(10).split(",").every(p=>(method==="GET"?getRoutes:method==="POST"?postRoutes:[]).includes(p));
  const app=express();
  if(browserOpt){const {healthHandler}=await import("../server/_core/health.ts");app.get("/api/health",healthHandler);}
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
   const ownerAccess=await ownerCall("powerhub.staff.myAccess",{siteId});
   require(ownerAccess.status===200&&ownerAccess.data?.role==="owner"&&ownerAccess.data?.tenantId===tenantId&&
    rights(ownerAccess.data?.permissions)&&ownerAccess.data.permissions.includes("manageTeam"));
   const allowed=await ownerCall("powerhub.staff.allowedSubaccountRoles",{siteId});
   const catalog=await ownerCall("powerhub.staff.permissionCatalog",{siteId});
   require(allowed.status===200&&catalog.status===200&&Array.isArray(allowed.data?.roles)&&allowed.data.roles.includes("accountant")&&
    Number.isSafeInteger(allowed.data.remaining)&&allowed.data.remaining>=2&&rights(catalog.data));
   const defaults=defaultStaffPermissionSelection("accountant",catalog.data),custom=["recordReadings"];
   require(["recordReadings","approveReadings","issueInvoices","collectPayments"].every(k=>defaults.includes(k))&&
    custom.every(k=>catalog.data.includes(k))&&!defaults.includes("manageTeam")&&!defaults.includes("manageMessaging"));
   const proof=[],browserStaff=[];
   let recoveryStaff,approvalStaff;
   for(let i=0;i<fixtures.length;i++){
    const [email,name]=fixtures[i],expected=i===0?defaults:custom,obs=observations[i];
    const temporaryPassword=randomBytes(36).toString("base64url"),replacementPassword=randomBytes(36).toString("base64url"),device=randomUUID();
    stage=i===0?"ordinary-default-create":"ordinary-custom-create";
    // The predefined-role UI actually submits its selected defaults explicitly.
    const created=await ownerCall("powerhub.staff.create",{siteId,email,name,temporaryPassword,role:"accountant",allBranches:false,permissions:expected},true);
    obs.createStatus=created.status;
    require(created.status===200&&created.data?.success===true&&positive(created.data.userId)&&positive(created.data.profileId));
    const {userId,profileId}=created.data;
    const subject=sql(`SELECT auth_user_id FROM public.users WHERE id=${userId} AND email='${email}' AND role='user' AND platform_role IS NULL AND must_change_password;`);
    require(uuid(subject)&&subject!==ownerSubject&&sql(`SELECT count(*) FROM auth.users WHERE id='${subject}' AND email='${email}';`)==="1");
    const signIn=secret=>fetch(new URL("/auth/v1/token?grant_type=password",api.origin),{
     method:"POST",redirect:"error",signal:AbortSignal.timeout(10000),headers:{apikey:anonKey,"content-type":"application/json"},
     body:JSON.stringify({email,password:secret}),
    });
    stage=i===0?"ordinary-default-password":"ordinary-custom-password";
    const initial=await signIn(temporaryPassword);obs.initialLoginStatus=initial.status;require(initial.status===200);
    const first=await initial.json();require(first.user?.id===subject&&typeof first.access_token==="string");
    const pending=await call("auth.me",first.access_token,device);
    require(pending.status===200&&pending.data?.id===userId&&pending.data?.openId===subject&&pending.data?.mustChangePassword===true);
    const gated=await call("powerhub.sites.list",first.access_token,device);
    require(gated.status!==200&&gated.code==="PRECONDITION_FAILED");
    const changed=await call("auth.updatePassword",first.access_token,device,{password:replacementPassword},true);
    obs.passwordUpdateStatus=changed.status;require(changed.status===200&&isDeepStrictEqual(changed.data,{success:true}));
    const old=await signIn(temporaryPassword);require(old.status===400);await old.body?.cancel();
    const ready=await signIn(replacementPassword);obs.readyLoginStatus=ready.status;require(ready.status===200);
    const session=await ready.json();require(session.user?.id===subject&&typeof session.access_token==="string");
    stage=i===0?"ordinary-default-effective-access":"ordinary-custom-effective-access";
    const me=await call("auth.me",session.access_token,device);
    require(me.status===200&&me.data?.id===userId&&me.data?.openId===subject&&me.data?.role==="user"&&me.data?.platformRole===null&&me.data?.mustChangePassword===false);
    require(ownSite(await call("powerhub.sites.list",session.access_token,device)));
    const access=await call("powerhub.staff.myAccess",session.access_token,device,{siteId});
    obs.accessStatus=access.status;
    require(access.status===200&&access.data?.role==="accountant"&&access.data?.tenantId===tenantId&&access.data?.usesPermissionOverride===true&&
     sameRights(access.data.permissions,expected));
    require(tenantMenuRouteAllowed("/readings","accountant",access.data.permissions,true)&&
     tenantMenuRouteAllowed("/collections","accountant",access.data.permissions,true)===(i===0)&&
     tenantMenuRouteAllowed("/invoices","accountant",access.data.permissions,true)===(i===0));
    if(i===1)require(firstPermittedTenantRoute("accountant",access.data.permissions,true)==="/readings");
    if(i===0)defaultRightsVerified=true;else customRightsVerified=true;
    proof.push({userId,profileId,subject,expected});
    if(browserOpt)browserStaff.push({email,password:replacementPassword,subject,expected,device,bearer:session.access_token});
    if(approvalOpt&&i===0)approvalStaff={userId,profileId,subject,expected,device,bearer:session.access_token};
    if(recoveryOpt&&i===1)recoveryStaff={email,password:replacementPassword,subject,userId,profileId,expected,device,bearer:session.access_token};
   }
   staffCreationVerified=true;
   stage="ordinary-staff-persistence";
   require(proof.length===2&&proof[0].userId!==proof[1].userId&&proof[0].profileId!==proof[1].profileId&&proof[0].subject!==proof[1].subject);
   const list=await ownerCall("powerhub.staff.list",{siteId});
   require(list.status===200&&Array.isArray(list.data));
   for(const [i,p] of proof.entries()){
    const entries=list.data.filter(row=>row.user.id===p.userId),row=entries[0];
    require(entries.length===1&&row.profile.id===p.profileId&&row.profile.userId===p.userId&&row.profile.tenantId===tenantId&&
     row.profile.siteId===siteId&&row.profile.role==="accountant"&&row.profile.isActive===true&&sameRights(row.profile.permissions,p.expected)&&
     row.user.email===fixtures[i][0]&&row.user.openId===p.subject&&row.user.mustChangePassword===false);
    require(sql(`SELECT concat_ws('|',
     (SELECT count(*) FROM auth.users WHERE id='${p.subject}'),
     (SELECT count(*) FROM public.users WHERE id=${p.userId} AND auth_user_id='${p.subject}' AND must_change_password=false),
     (SELECT count(*) FROM public.tenant_members WHERE user_id=${p.userId}),
     (SELECT count(*) FROM public.tenant_members WHERE user_id=${p.userId} AND tenant_id=${tenantId} AND role='member' AND is_active AND membership_status='active'),
     (SELECT count(*) FROM public.staff_profiles WHERE user_id=${p.userId}),
     (SELECT count(*) FROM public.staff_profiles WHERE id=${p.profileId} AND user_id=${p.userId} AND tenant_id=${tenantId} AND site_id=${siteId} AND role='accountant' AND is_active AND archived_at IS NULL)
    );`)==="1|1|1|1|1|1");
   }
   require(sql(`SELECT concat_ws('|',(SELECT count(*) FROM auth.users),(SELECT count(*) FROM public.users),
    (SELECT count(*) FROM public.tenants),(SELECT count(*) FROM public.sites),
    (SELECT count(*) FROM public.staff_profiles WHERE tenant_id=${tenantId} AND role<>'owner'),
    (SELECT count(*) FROM public.notification_messages));`)==="4|4|1|1|2|0");
   exactPersistedAssignments=true;
   stage="final-catalog";
   require(isDeepStrictEqual(json(sql(catalogSql)),before)&&isDeepStrictEqual(json(sql(projSql)),seed));
   fs.writeFileSync(out,JSON.stringify({...base,staffCreationVerified,defaultRightsVerified,customRightsVerified,exactPersistedAssignments,observations})+"\n",{flag:"wx",mode:0o600});
   console.log("PR359_CBA_NATIVE_LOCAL_STAFF_FIXTURE_PASS synthetic_only=true two_staff=true default_and_custom=true password_handoffs=true effective_rights=true one_site=true exact_assignments=true browser_ui=false hosted=false release_authorized=false");
   if(approvalOpt){
    require(approvalStaff);
    return approvalStaff; // same-process synthetic context only; no persisted bearer
   }
   if(recoveryOpt){
    require(recoveryStaff);
    const {verifyNativeStaffRecovery}=await import("./pr359-cba-native-staff-recovery-local.mjs");
    await verifyNativeStaffRecovery({ctx,staff:recoveryStaff,call});
    recoveryStaff=undefined;
   }
   if(browserOpt){
    let browserStage="prepare",browserObservations=[];
    try{
     const menuStaff=[];
     require(browserStaff.length===2);
     for(const [i,f] of browserStaff.entries()){
      browserStage=i===0?"default-feature-access":"custom-feature-access";
      // The feature query requires either collection or approval capability.
      // The custom reading-only fixture must receive the actual authorization denial.
      const docs=await call("powerhub.paymentDocumentation.access",f.bearer,f.device,{siteId});
      browserObservations.push({featureAccessStatus:docs.status});
      if(i===0)require(docs.status===200&&docs.data?.allowed===false);
      else{
       require(docs.status===403&&docs.code==="FORBIDDEN");
       // Independent same-subject, mounted ordinary backend denial; this path
       // is explicitly allowed by the fixture transport, not rejected by the proxy.
       const finance=await call("powerhub.dashboard.financialOverview",f.bearer,f.device,{siteId,scope:"branch",includeDetails:false});
       browserObservations[i].financialAccessStatus=finance.status;
       require(finance.status===403&&finance.code==="FORBIDDEN");
      }
      // Explicit seeded acceptance oracle, not generated by the production menu
      // helper. Advanced has documentation disabled and E47 hides profile.
      const permittedRoutes=i===0?["/subscribers","/readings","/invoices","/collections","/company-accounts","/expenses","/inventory","/financial-dashboard","/financial-settlements","/reports","/mobile-sync","/audit"]:["/readings","/mobile-sync"];
      const landing=i===0?"/subscribers":"/readings";
      browserStage=i===0?"default-release-device":"custom-release-device";
      const released=await call("auth.releaseDevice",f.bearer,f.device,undefined,true);
      browserObservations[i].releaseStatus=released.status;
      require(released.status===200&&released.data?.released===true);
      menuStaff.push({email:f.email,password:f.password,subject:f.subject,expectedRoutes:permittedRoutes,expectedLanding:landing});
     }
     browserStage="continuation";
     const {verifyNativeStaffBrowser}=await import("./pr359-cba-native-staff-browser-local.mjs");
     await verifyNativeStaffBrowser({binding,api,anonKey,appOrigin:"http://127.0.0.1:"+address.port,staff:menuStaff,readRoutes:getRoutes});
    }catch{
     const browserOut=path.join(temp,"cba-native-local-staff-browser-evidence.json");
     if(!fs.existsSync(browserOut))fs.writeFileSync(browserOut,JSON.stringify({revision,syntheticOnly:true,passed:false,stage:browserStage,observations:browserObservations,hosted:false,releaseAuthorized:false})+"\n",{flag:"wx",mode:0o600});
     console.log("PR359_CBA_NATIVE_LOCAL_STAFF_BROWSER_PENDING stage="+browserStage+" hosted=false release_authorized=false");
     process.exitCode=1;
    }
   }
  }finally{server.closeAllConnections();await new Promise(resolve=>server.close(resolve));}
 }catch{
  if(temp&&path.isAbsolute(temp)&&!fs.existsSync(out))fs.writeFileSync(out,JSON.stringify({...base,stage,staffCreationVerified,defaultRightsVerified,customRightsVerified,exactPersistedAssignments,observations})+"\n",{flag:"wx",mode:0o600});
  console.log("PR359_CBA_NATIVE_LOCAL_STAFF_FIXTURE_PENDING stage="+stage+" hosted=false");process.exitCode=1;
 }
}
