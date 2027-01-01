// Dedicated synthetic first-owner rehearsal only. Not a deployable initializer.
import fs from "node:fs";
import path from "node:path";
import { randomBytes, randomUUID, createHash } from "node:crypto";
import { request } from "node:http";
import { execFileSync } from "node:child_process";
import { isDeepStrictEqual } from "node:util";
import { verifyLocalStorageRuntime, bindLocalStorageSdk } from "./pr359-cba-local-storage-binding.mjs";
import { verifyPeerCatalog } from "./pr359-cba-verify-repaired-peer.mjs";
const temp=process.env.RUNNER_TEMP||"",revision=process.env.GITHUB_SHA||"";
const base={format:"powerhub-cba-native-local-first-owner-fixture-v1",revision,syntheticOnly:true,hosted:false,
 productionInitializer:false,realOwnerAuthorized:false,staffCreationVerified:false,releaseAuthorized:false,wholeStackTeardownRequired:true};
const read=p=>fs.readFileSync(p,"utf8"),json=JSON.parse,sha=v=>createHash("sha256").update(v).digest("hex");
const require=v=>{if(!v)throw Error("guard");};
const email="cba-native-first-platform-owner@example.invalid";
const uuid=x=>typeof x==="string"&&/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(x);
let stage="scope",inventoryResult="unverified",nativeAuthVerified=false,oneTimeFixtureCommitted=false,normalOwnerLogin=false,ownerAccessVerified=false;
const mountedObservation={profileStatus:null,ownerAccessStatus:null,profileShape:false,ownerAccessShape:false};
const docker=(...args)=>execFileSync("docker",["--host","unix:///var/run/docker.sock",...args],{
 encoding:"utf8",stdio:["ignore","pipe","ignore"],timeout:10000,maxBuffer:1048576,
}).trim();
const emptySql=`SELECT current_database()='postgres' AND current_user='postgres' AND session_user='postgres'
 AND inet_server_addr() IS NULL AND NOT pg_is_in_recovery()
 AND current_setting('cron.launch_active_jobs',true)='off'
 AND current_setting('cron.database_name',true)='pr359_cba_cron_idle'
 AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle'
 AND NOT EXISTS(SELECT FROM auth.users) AND NOT EXISTS(SELECT FROM auth.identities)
 AND NOT EXISTS(SELECT FROM auth.sessions) AND NOT EXISTS(SELECT FROM public.users)
 AND NOT EXISTS(SELECT FROM public.tenants) AND NOT EXISTS(SELECT FROM public.tenant_subscriptions)
 AND NOT EXISTS(SELECT FROM public.tenant_members) AND NOT EXISTS(SELECT FROM public.staff_profiles)
 AND NOT EXISTS(SELECT FROM storage.buckets) AND NOT EXISTS(SELECT FROM storage.objects);`;
async function main(){
 require(process.env.POWERHUB_CBA_NATIVE_FIRST_OWNER_FIXTURE==="1"&&
  process.env.POWERHUB_CBA_NATIVE_REFERENCE_APP_PROOF==="1"&&process.env.POWERHUB_CBA_NATIVE_AUTH_LINKAGE_PROOF==="1"&&
  process.env.POWERHUB_CBA_NATIVE_REST_PROOF==="1"&&process.env.POWERHUB_CBA_REPAIRED_STORAGE_PREP==="1"&&
  !process.env.VERCEL&&!process.env.VERCEL_ENV);
 const binding=verifyLocalStorageRuntime({onStage:v=>{stage=v;},guardDiagnostics:{}});
 const {sql}=binding;
 stage="same-revision-receipts";
 const reference=json(read(path.join(temp,"cba-native-local-reference-app-evidence.json")));
 const linkage=json(read(path.join(temp,"cba-native-local-auth-linkage-evidence.json")));
 const join=json(read(path.join(temp,"cba-parked-schema-join","parked-schema-join-receipt.json")));
 require(reference.format==="powerhub-cba-native-local-reference-app-v1"&&reference.revision===revision&&
  reference.referenceSeedVerified===true&&reference.nativeRestReferenceVerified===true&&reference.mountedCatalogVerified===true&&reference.ownerPrerequisiteAbsent===true&&
  reference.ownerProvisioningVerified===false&&reference.staffCreationVerified===false&&reference.hosted===false&&reference.releaseAuthorized===false&&
  linkage.revision===revision&&linkage.sameDbAuth===true&&linkage.sameDbRest===true&&linkage.normalPasswordLogin===true&&linkage.cleaned===true&&
  linkage.hosted===false&&linkage.releaseAuthorized===false&&join.revision===revision);
 const catalogSql=read("scripts/pr359-cba-candidate-catalog.sql"),before=json(sql(catalogSql));
 require(isDeepStrictEqual(verifyPeerCatalog(json(read(path.join(temp,"cba-parked-schema-join","parked-original-catalog.json"))),before),join.deltas));
 const verified=path.join(temp,"cba-verified-baseline-candidate"),checks=read(path.join(verified,"SHA256SUMS"));
 require(sha(checks)===join.verifiedPackageChecksumsSha256);
 const artifact=name=>{const rows=checks.split("\n").filter(l=>l.endsWith("  "+name)&&/^[a-f0-9]{64}  [a-z0-9.-]+$/.test(l));require(rows.length===1);
  const bytes=fs.readFileSync(path.join(verified,name));require(sha(bytes)===rows[0].slice(0,64));return bytes.toString("utf8");};
 const seed=json(artifact("reference-seed-candidate.json")),projection=artifact("reference-seed-projection.sql");
 require(projection===read("scripts/pr359-cba-reference-seed-payload.sql"));
 const projSql="CREATE TEMP VIEW cba_reference_seed_observed AS\n"+projection+"\nBEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\nSELECT payload FROM pg_temp.cba_reference_seed_observed;\nCOMMIT;\n";
 require(sql(emptySql)==="t"&&isDeepStrictEqual(json(sql(projSql)),seed));
 stage="first-owner-inventory";
 const inventorySql=read("scripts/pr359-cba-first-owner-inventory.sql");
 const inv=json(sql(inventorySql));
 const labels=["NO_PRIVILEGED_PROFILE","ONE_OWNER_REQUIRES_IDENTITY_AND_LOGIN_PROOF","TRIAL_ADMIN_ROUTINES_EXPOSED","TRIAL_ADMIN_SIGNATURES_REQUIRE_RECONCILIATION","PRIVILEGED_PROFILES_REQUIRE_RECONCILIATION"];
 inventoryResult=labels.includes(inv.result)?inv.result:"unverified";
 require(inv.format==="powerhub-first-owner-inventory-v2"&&inv.read_only===true&&inv.retained_privileged_profiles===0&&inv.eligible_owner_profile_shape===0&&
  inv.historical_trial_admin_routines_with_nonowner_access===0&&inv.historical_trial_admin_additional_signatures===0&&
  inventoryResult==="NO_PRIVILEGED_PROFILE"&&inv.release_authorized===false);
 stage="exact-native-containers";
 const project="pr359-cba-independent-restore",network="supabase_network_"+project;
 const names=["db","kong","rest","auth"].map(v=>"supabase_"+v+"_"+project);
 const ids=names.map(n=>docker("inspect","--format","{{.Id}}",n));
 require(ids.every(x=>/^[0-9a-f]{64}$/.test(x))&&new Set(ids).size===4);
 const netId=docker("network","inspect","--format","{{.Id}}",network);
 require(/^[0-9a-f]{64}$/.test(netId)&&docker("network","inspect","--format",'{{.Name}}|{{.Driver}}|{{.Scope}}|{{index .Labels "com.supabase.cli.project"}}',netId)===network+"|bridge|local|"+project);
 for(let i=0;i<ids.length;i++){
  require(docker("inspect","--format",'{{.Id}}|{{.Name}}|{{.State.Running}}|{{.HostConfig.Privileged}}|{{index .Config.Labels "com.supabase.cli.project"}}|{{index .Config.Labels "com.supabase.cli.workdir"}}',ids[i])===
   ids[i]+"|/"+names[i]+"|true|false|"+project+"|"+binding.localProject);
  require(docker("inspect","--format",'{{range $k,$v := .NetworkSettings.Networks}}{{printf "%s|%s" $k $v.NetworkID}}{{end}}',ids[i])===network+"|"+netId);
 }
 const {api,anonKey}=bindLocalStorageSdk(binding,v=>{stage=v;},true);
 const service=process.env.SUPABASE_SERVICE_ROLE_KEY;
 require(typeof service==="string"&&typeof anonKey==="string"&&service!==anonKey);
 const http=(route,method,key,body)=>fetch(new URL(route,api.origin),{
  method,redirect:"error",signal:AbortSignal.timeout(10000),headers:{apikey:key,authorization:"Bearer "+key,"content-type":"application/json"},
  ...(body===undefined?{}:{body:JSON.stringify(body)}),
 });
 let workerBefore;
 if(process.env.POWERHUB_CBA_NATIVE_WORKER_OBSERVATION){
  stage="worker-path-before";
  const {observeNativeWorkerPaths}=await import("./pr359-cba-native-worker-path-observation.mjs");
  workerBefore=observeNativeWorkerPaths(binding);
 }
 stage="synthetic-native-auth";
 const password=randomBytes(36).toString("base64url");
 require(sql(emptySql)==="t");
 const created=await http("/auth/v1/admin/users","POST",service,{email,password,email_confirm:true});
 require([200,201].includes(created.status));
 const identity=await created.json();
 require(uuid(identity.id)&&identity.email===email);
 const subject=identity.id;
 require(sql(`SELECT count(*) FROM auth.users WHERE id='${subject}' AND email='${email}' AND email_confirmed_at IS NOT NULL;`)==="1"&&
  sql("SELECT count(*) FROM auth.users;")==="1"&&sql("SELECT count(*) FROM public.users;")==="0");
 nativeAuthVerified=true;
 stage="controlled-one-time-fixture";
 const fixture=read("supabase/tests/pr359_cba_native_first_owner_fixture.sql");
 require(sql(fixture,["-v","cba_owner_subject="+subject])==="CB_A_NATIVE_OWNER_FIXTURE_COMMITTED");
 require(isDeepStrictEqual(json(sql(catalogSql)),before));
 oneTimeFixtureCommitted=true;
 stage="ordinary-native-owner-login";
 const login=await http("/auth/v1/token?grant_type=password","POST",anonKey,{email,password});
 require(login.status===200);
 const session=await login.json();
 require(session.user?.id===subject&&session.user?.email===email&&typeof session.access_token==="string"&&session.access_token.length>20);
 normalOwnerLogin=true;
 stage="ordinary-mounted-owner-config";
 // Public native reference reads did not require the browser publishable key.
 // Ordinary authenticateSupabaseRequest does; bind only the already verified
 // native local anonymous key, never a service key or external configuration.
 process.env.VITE_SUPABASE_PUBLISHABLE_KEY=anonKey;
 const {resolveSupabaseAuthProjectConfig}=await import("../server/supabase-project-config.ts");
 const authConfig=resolveSupabaseAuthProjectConfig();
 require(authConfig.url===api.origin&&authConfig.publishableKey===anonKey&&authConfig.publishableKey!==service);
 stage="ordinary-mounted-owner-access";
 process.env.NODE_ENV="test";
 const [{default:express},{createExpressMiddleware},{appRouter},{createContext}]=await Promise.all([
  import("express"),import("@trpc/server/adapters/express"),import("../server/routers.ts"),import("../server/_core/context.ts"),
 ]);
 const routes=["/api/trpc/auth.me","/api/trpc/admin.ownerAccessCheck"];
 const app=express();
 app.use((req,res,next)=>{if(req.method!=="GET"||!routes.includes(req.url))return res.sendStatus(404);next();});
 app.use("/api/trpc",createExpressMiddleware({router:appRouter,createContext}));
 const server=app.listen(0,"127.0.0.1"),device=randomUUID();
 try{
  await new Promise((resolve,reject)=>{if(server.listening)resolve();else{server.once("listening",resolve);server.once("error",reject);}});
  const address=server.address();require(address&&typeof address==="object"&&address.address==="127.0.0.1");
  const appCall=route=>new Promise((resolve,reject)=>{
   require(routes.includes(route));
   const req=request({host:"127.0.0.1",port:address.port,path:route,method:"GET",
    headers:{accept:"application/json",authorization:"Bearer "+session.access_token,"x-powerhub-device-id":device}},res=>{
    const statusKey=route===routes[0]?"profileStatus":"ownerAccessStatus";
    mountedObservation[statusKey]=res.statusCode??null;
    if(res.statusCode!==200){res.resume();reject(Error("app status"));return;}
    let bytes="";res.setEncoding("utf8");res.on("data",chunk=>{bytes+=chunk;if(bytes.length>100000)req.destroy(Error("app bound"));});
    res.on("end",()=>{try{resolve(json(bytes)?.result?.data?.json);}catch{reject(Error("app json"));}});res.on("error",reject);
   });req.setTimeout(10000,()=>req.destroy(Error("app deadline")));req.on("error",reject);req.end();
  });
  stage="ordinary-mounted-owner-profile";
  const profile=await appCall(routes[0]);
  require(profile?.openId===subject&&profile.email===email&&profile.role==="admin"&&profile.platformRole==="platform_owner"&&profile.accountStatus==="active"&&profile.mustChangePassword===false);
  mountedObservation.profileShape=true;
  stage="ordinary-mounted-owner-access-check";
  require(isDeepStrictEqual(await appCall(routes[1]),{ownerAccess:true}));
  mountedObservation.ownerAccessShape=true;
  ownerAccessVerified=true;
 }finally{server.closeAllConnections();await new Promise(resolve=>server.close(resolve));}
 stage="final-synthetic-scope";
 const after=json(sql(inventorySql));
 require(after.result==="ONE_OWNER_REQUIRES_IDENTITY_AND_LOGIN_PROOF"&&after.retained_privileged_profiles===1&&after.eligible_owner_profile_shape===1&&
  after.historical_trial_admin_routines_with_nonowner_access===0&&after.release_authorized===false&&
  isDeepStrictEqual(json(sql(catalogSql)),before)&&isDeepStrictEqual(json(sql(projSql)),seed)&&
  sql("SELECT NOT EXISTS(SELECT FROM public.tenants) AND NOT EXISTS(SELECT FROM public.tenant_members);")==="t");
 // No real identity or reusable initializer. Dedicated stack teardown
 // destroys this synthetic profile, its native Auth and device session.
 return {subject,device,binding,api,anonKey,platformBearer:session.access_token,catalogSql,before,seed,projSql,inventorySql,workerBefore};
}
const out=path.join(temp,"cba-native-local-first-owner-fixture-evidence.json");
let ownerContext,firstOwnerReceiptWritten=false;
try{
 ownerContext=await main();
 fs.writeFileSync(out,JSON.stringify({...base,inventoryResult,nativeAuthVerified,oneTimeFixtureCommitted,normalOwnerLogin,ownerAccessVerified,mountedObservation})+"\n",{flag:"wx",mode:0o600});
 firstOwnerReceiptWritten=true;
 console.log("PR359_CBA_NATIVE_LOCAL_FIRST_OWNER_FIXTURE_PASS synthetic_only=true one_time=true other_subject_denied=true replay_denied=true native_login=true owner_access=true hosted=false release_authorized=false");
}catch{
 if(temp&&path.isAbsolute(temp))fs.writeFileSync(out,JSON.stringify({...base,inventoryResult,nativeAuthVerified,oneTimeFixtureCommitted,normalOwnerLogin,ownerAccessVerified,stage,mountedObservation})+"\n",{flag:"wx",mode:0o600});
 console.log("PR359_CBA_NATIVE_LOCAL_FIRST_OWNER_FIXTURE_PENDING stage="+stage+" inventory="+inventoryResult+" profile_status="+(mountedObservation.profileStatus??"unobserved")+" owner_access_status="+(mountedObservation.ownerAccessStatus??"unobserved")+" hosted=false");
 process.exitCode=1;
}

if(firstOwnerReceiptWritten&&process.env.POWERHUB_CBA_NATIVE_TENANT_OWNER_FIXTURE){
 try{
  require(process.env.POWERHUB_CBA_NATIVE_TENANT_OWNER_FIXTURE==="1");
  // Pass ephemeral already-authenticated custody only within this process
  // after the exact successful first-owner receipt was durably written.
  const {verifyNativeTenantOwnerFixture}=await import("./pr359-cba-native-tenant-owner-fixture-local.mjs");
  await verifyNativeTenantOwnerFixture(ownerContext);
 }catch{
  console.log("PR359_CBA_NATIVE_LOCAL_TENANT_OWNER_FIXTURE_PENDING stage=continuation hosted=false");
  process.exitCode=1;
 }
}

if(process.env.POWERHUB_CBA_NATIVE_WORKER_OBSERVATION){
 try{
  require(firstOwnerReceiptWritten&&ownerContext?.workerBefore&&(!process.exitCode||process.exitCode===0));
  const {writeNativeWorkerPathObservation}=await import("./pr359-cba-native-worker-path-observation.mjs");
  writeNativeWorkerPathObservation(ownerContext.binding,ownerContext.workerBefore);
 }catch{
  console.log("PR359_CBA_NATIVE_LOCAL_WORKER_PATH_OBSERVATION_PENDING hosted=false release_authorized=false");
  process.exitCode=1;
 }
}
