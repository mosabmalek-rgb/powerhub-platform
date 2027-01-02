// Dedicated opt-in disposable native Auth/REST linkage only. Does not
// install an overlay, seed a tenant, create a platform owner, or mount an app.
import fs from "node:fs";
import path from "node:path";
import { randomBytes } from "node:crypto";
import { execFileSync } from "node:child_process";
import { isDeepStrictEqual } from "node:util";
import { verifyLocalStorageRuntime, bindLocalStorageSdk, refreshVerifiedLocalAuthPool } from "./pr359-cba-local-storage-binding.mjs";
import { verifyPeerCatalog } from "./pr359-cba-verify-repaired-peer.mjs";

const temp=process.env.RUNNER_TEMP||"",revision=process.env.GITHUB_SHA||"";
const require=v=>{if(!v)throw Error("guard");};
const read=p=>fs.readFileSync(p,"utf8"),json=JSON.parse;
const base={format:"powerhub-cba-native-local-auth-linkage-v1",revision,hosted:false,
 ownerProvisioningVerified:false,staffCreationVerified:false,releaseAuthorized:false};
let stage="scope",sameDbAuth=false,sameDbRest=false,normalPasswordLogin=false,cleaned=false;
const createObservation={attempted:false,httpStatus:null,sanitizedCode:null,responseShape:null,exactSyntheticRows:null};
const authPoolObservation={healthAttempts:0,healthStatus:null,authPoolBinding:false,authPoolRefreshed:false};
const knownAuthCodes=new Set(["unexpected_failure","database_error","internal_server_error","validation_failed","bad_json",
 "email_exists","user_already_exists","not_admin","bad_jwt","no_authorization","over_request_rate_limit","request_timeout",
 "email_address_invalid","weak_password","email_address_not_authorized","signup_disabled"]);
const observeRows=sql=>{
 try{
  const count=sql(`SELECT count(*) FROM auth.users WHERE email='${email}';`);
  createObservation.exactSyntheticRows=count==="0"?0:count==="1"?1:/^[2-9][0-9]*$|^1[0-9]+$/.test(count)?"multiple":"unverified";
 }catch{createObservation.exactSyntheticRows="unavailable";}
};
const email="cba-native-rest-linkage@example.invalid", displayName="Synthetic native linkage";
const uuid=x=>typeof x==="string"&&/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(x);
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
 AND NOT EXISTS(SELECT FROM public.platform_settings) AND NOT EXISTS(SELECT FROM storage.buckets)
 AND NOT EXISTS(SELECT FROM storage.objects);`;
async function main(){
 require(process.env.POWERHUB_CBA_NATIVE_AUTH_LINKAGE_PROOF==="1" &&
  process.env.POWERHUB_CBA_NATIVE_REST_PROOF==="1" &&
  process.env.POWERHUB_CBA_REPAIRED_STORAGE_PREP==="1");
 const binding=verifyLocalStorageRuntime({onStage:v=>{stage=v;},guardDiagnostics:{}});
 const {sql}=binding;
 stage="exact-native-rest-receipt";
 const restReceipt=json(read(path.join(temp,"cba-native-local-rest-evidence.json")));
 const join=json(read(path.join(temp,"cba-parked-schema-join","parked-schema-join-receipt.json")));
 const prep=json(read(path.join(temp,"cba-repaired-storage-prep-evidence.json")));
 require(restReceipt.format==="powerhub-cba-native-local-rest-v1"&&restReceipt.revision===revision&&
  restReceipt.hosted===false&&restReceipt.nativeRestReady===true&&restReceipt.databaseUnchanged===true&&
  restReceipt.overlayStatus==="reviewed_definitions_already_present"&&restReceipt.overlayApplied===false&&
  restReceipt.staffCreationVerified===false&&restReceipt.releaseAuthorized===false&&
  prep.revision===revision&&join.revision===revision&&prep.repairedDraftSha256===join.draftSha256&&
  prep.repairedDefaultPostgresCatalogAndDdlVerified===true&&prep.emptyTables===188&&prep.localWorkersParked===true&&
  prep.providerPrerequisitesUnchanged===true&&prep.hosted===false&&prep.releaseAuthorized===false);
 const catalogSql=read("scripts/pr359-cba-candidate-catalog.sql");
 const before=json(sql(catalogSql));
 require(isDeepStrictEqual(verifyPeerCatalog(json(read(path.join(temp,"cba-parked-schema-join","parked-original-catalog.json"))),before),join.deltas));
 require(sql(emptySql)==="t");
 stage="native-containers";
 const project="pr359-cba-independent-restore", network="supabase_network_"+project;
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
 require(typeof service==="string"&&service.length>20&&typeof anonKey==="string"&&anonKey!==service);
 const http=(url,method,key,body,bearer=key,extra={})=>fetch(new URL(url,api.origin),{
  method,redirect:"error",signal:AbortSignal.timeout(10000),
  headers:{apikey:key,authorization:"Bearer "+bearer,"content-type":"application/json",...extra},
  ...(body===undefined?{}:{body:JSON.stringify(body)}),
 });
 // This exact prep restarts PostgreSQL when parking workers. Reuse the
 // verified native Storage fixture's pre-create GoTrue pool refresh; this
 // runs before any user mutation, not as a retry of a failed creation.
 refreshVerifiedLocalAuthPool(binding,v=>{stage=v;},authPoolObservation);
 stage="native-auth-health";
 let ready=false;
 for(let attempt=0;attempt<20;attempt++){
  authPoolObservation.healthAttempts=attempt+1;
  try{
   const health=await fetch(api.origin+"/auth/v1/health",{
    headers:{apikey:anonKey},redirect:"error",signal:AbortSignal.timeout(2000),
   });
   authPoolObservation.healthStatus=health.status;
   ready=health.ok;
  }catch{authPoolObservation.healthStatus=null;}
  if(ready)break;
  if(attempt<19)await new Promise(resolve=>setTimeout(resolve,500));
 }
 require(ready);
 stage="native-auth-refreshed-empty-catalog";
 require(sql(emptySql)==="t"&&isDeepStrictEqual(json(sql(catalogSql)),before));
 const password=randomBytes(36).toString("base64url");
 let subject;
 try {
  stage="native-auth-create-preflight";
  require(sql(emptySql)==="t");
  stage="native-auth-create-http";
  createObservation.attempted=true;
  let identity;
  try{
   const created=await http("/auth/v1/admin/users","POST",service,{email,password,email_confirm:true});
   createObservation.httpStatus=created.status;
   try{identity=await created.json();}catch{createObservation.responseShape="not_json";}
   if(identity&&typeof identity==="object"&&!Array.isArray(identity)){
    createObservation.responseShape="object";
    const code=identity.error_code??identity.code;
    createObservation.sanitizedCode=knownAuthCodes.has(code)?code:code===undefined?null:"unclassified";
   }else if(createObservation.responseShape===null)createObservation.responseShape="other";
   require([200,201].includes(created.status));
   stage="native-auth-create-identity";
   require(uuid(identity?.id)&&identity.email===email);
   subject=identity.id;
  }finally{
   // One read-only exact-fixture count is safe even if create is uncertain.
   // Never retry a create or infer that an unknown committed subject can be deleted.
   observeRows(sql);
  }
  stage="native-auth-create-db-linkage";
  const exactSubjectSql=`SELECT count(*) FROM auth.users WHERE id='${subject}' AND email='${email}' AND email_confirmed_at IS NOT NULL;`;
  require(sql(exactSubjectSql)==="1"&&sql("SELECT count(*) FROM auth.users;")==="1");
  sameDbAuth=true;
  stage="exact-synthetic-profile";
  const route=new URL("/rest/v1/users",api.origin);
  route.searchParams.set("select","auth_user_id,email,name,role,platform_role,account_status");
  route.searchParams.set("auth_user_id","eq."+subject);
  const getProfile=async()=>{
   const res=await http(route,"GET",service);
   require(res.status===200);
   const rows=await res.json();
   require(Array.isArray(rows)&&rows.length<=1);
   return rows;
  };
  let rows=await getProfile();
  if(rows.length===0){
   // A narrow explicit fixture profile, not owner/admin provisioning.
   // No tenant, membership, entitlement, platform role or extra grants.
   require(sql(exactSubjectSql)==="1"&&sql("SELECT count(*) FROM public.users;")==="0");
   const insert=await http("/rest/v1/users","POST",service,{auth_user_id:subject,email,name:displayName,role:"user",account_status:"active"},
    service,{Prefer:"return=minimal"});
   require(insert.status===201);
   rows=await getProfile();
  }
  require(rows.length===1&&rows[0].auth_user_id===subject&&rows[0].email===email&&
   rows[0].role==="user"&&rows[0].platform_role===null&&rows[0].account_status==="active");
  require(sql(`SELECT count(*) FROM public.users WHERE auth_user_id='${subject}' AND email='${email}' AND role='user' AND platform_role IS NULL;`)==="1"&&
   sql("SELECT count(*) FROM public.users;")==="1");
  sameDbRest=true;
  stage="real-native-password";
  const login=await http("/auth/v1/token?grant_type=password","POST",anonKey,{email,password});
  require(login.status===200);
  const session=await login.json();
  require(session.user?.id===subject&&session.user?.email===email&&typeof session.access_token==="string");
  const authenticated=await http("/auth/v1/user","GET",anonKey,undefined,session.access_token);
  require(authenticated.status===200);
  const profile=await authenticated.json();
  require(profile.id===subject&&profile.email===email);
  require(sql(`SELECT count(*) FROM auth.sessions WHERE user_id='${subject}';`)==="1");
  normalPasswordLogin=true;
 }finally{
  if(subject!==undefined){
   const earlierStage=stage;
   stage="exact-synthetic-cleanup";
   require(uuid(subject)&&sql(`SELECT count(*) FROM auth.users WHERE id='${subject}' AND email='${email}';`)==="1");
   const removed=await http("/auth/v1/admin/users/"+subject,"DELETE",service);
   require([200,204].includes(removed.status));
   require(sql(emptySql)==="t"&&isDeepStrictEqual(json(sql(catalogSql)),before));
   cleaned=true;
   stage=earlierStage;
  }
 }
 require(sameDbAuth&&sameDbRest&&normalPasswordLogin&&cleaned);
}
const out=path.join(temp,"cba-native-local-auth-linkage-evidence.json");
try{
 await main();
 fs.writeFileSync(out,JSON.stringify({...base,sameDbAuth,sameDbRest,normalPasswordLogin,cleaned,createObservation,authPoolObservation})+"\n",{flag:"wx",mode:0o600});
 console.log("PR359_CBA_NATIVE_LOCAL_AUTH_LINKAGE_PASS same_db_auth=true same_db_rest=true normal_password=true exact_cleanup=true owner_provisioning=false staff_creation=false hosted=false");
}catch{
 // No response/error payloads or identity/credential values. The enclosing
 // disposable job performs whole-stack teardown even when create is uncertain.
 if(temp&&path.isAbsolute(temp))fs.writeFileSync(out,JSON.stringify({...base,sameDbAuth,sameDbRest,normalPasswordLogin,cleaned,stage,createObservation,authPoolObservation})+"\n",{flag:"wx",mode:0o600});
 console.log("PR359_CBA_NATIVE_LOCAL_AUTH_LINKAGE_PENDING stage="+stage+" create_status="+(createObservation.httpStatus??"unobserved")+" error_code="+(createObservation.sanitizedCode??"unobserved")+" synthetic_rows="+(createObservation.exactSyntheticRows??"unobserved")+" pool_refreshed="+authPoolObservation.authPoolRefreshed+" health_status="+(authPoolObservation.healthStatus??"unobserved")+" hosted=false");
 process.exitCode=1;
}
