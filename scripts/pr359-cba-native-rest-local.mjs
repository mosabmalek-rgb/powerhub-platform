// Opt-in native local PostgREST read readiness on a verified repaired-default
// disposable stack. No fixture mutation; no hosted or staff acceptance.
import fs from "node:fs";
import path from "node:path";
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { isDeepStrictEqual } from "node:util";
import { verifyLocalStorageRuntime, bindLocalStorageSdk } from "./pr359-cba-local-storage-binding.mjs";
import { verifyPeerCatalog } from "./pr359-cba-verify-repaired-peer.mjs";
const temp=process.env.RUNNER_TEMP||"", revision=process.env.GITHUB_SHA||"";
const out=path.join(temp,"cba-native-local-rest-evidence.json");
const base={format:"powerhub-cba-native-local-rest-v1",revision,hosted:false,staffCreationVerified:false,releaseAuthorized:false};
const read=p=>fs.readFileSync(p,"utf8"), json=JSON.parse, sha=v=>createHash("sha256").update(v).digest("hex");
const require=v=>{if(!v)throw Error("guard");};
const docker=(...args)=>execFileSync("docker",["--host","unix:///var/run/docker.sock",...args],{
 encoding:"utf8",stdio:["ignore","pipe","ignore"],timeout:10000,maxBuffer:1024*1024,
}).trim();
let stage="scope", overlayStatus="unverified", nativeRestReady=false;
const guardDiagnostics={};
const tables=[
 ["tenants","id"],["tenant_subscriptions","id,tenant_id"],
 ["users","id"],["staff_profiles","id,role,permissions"],
 ["tenant_members","user_id,tenant_id,role"],["platform_settings","setting_key"],
];
async function main(){
 require(process.env.POWERHUB_CBA_NATIVE_REST_PROOF==="1" &&
   process.env.POWERHUB_CBA_REPAIRED_STORAGE_PREP==="1");
 const binding=verifyLocalStorageRuntime({onStage:v=>{stage=v;},guardDiagnostics});
 const {sql}=binding;
 stage="repaired-preparation";
 const verified=path.join(temp,"cba-verified-baseline-candidate");
 const parked=path.join(temp,"cba-parked-schema-join");
 const prep=json(read(path.join(temp,"cba-repaired-storage-prep-evidence.json")));
 const join=json(read(path.join(parked,"parked-schema-join-receipt.json")));
 require(prep.format==="powerhub-cba-repaired-storage-prep-v1" && prep.revision===revision &&
   join.revision===revision && prep.repairedDraftSha256===join.draftSha256 &&
   prep.repairedDefaultPostgresCatalogAndDdlVerified===true && prep.emptyTables===188 &&
   prep.localWorkersParked===true && prep.providerPrerequisitesUnchanged===true &&
   prep.actualStorageApi===false && prep.authorizationVerified===false &&
   prep.hosted===false && prep.releaseAuthorized===false);
 const catalog=json(sql(read("scripts/pr359-cba-candidate-catalog.sql")));
 require(isDeepStrictEqual(verifyPeerCatalog(json(read(path.join(parked,"parked-original-catalog.json"))),catalog),join.deltas));
 const emptySql=`SELECT current_database()='postgres' AND current_user='postgres' AND session_user='postgres'
   AND inet_server_addr() IS NULL AND NOT pg_is_in_recovery()
   AND current_setting('cron.launch_active_jobs',true)='off'
   AND current_setting('cron.database_name',true)='pr359_cba_cron_idle'
   AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle'
   AND NOT EXISTS(SELECT FROM auth.users) AND NOT EXISTS(SELECT FROM public.users)
   AND NOT EXISTS(SELECT FROM public.tenants) AND NOT EXISTS(SELECT FROM public.tenant_subscriptions)
   AND NOT EXISTS(SELECT FROM public.tenant_members) AND NOT EXISTS(SELECT FROM public.staff_profiles)
   AND NOT EXISTS(SELECT FROM public.platform_settings)
   AND NOT EXISTS(SELECT FROM storage.buckets) AND NOT EXISTS(SELECT FROM storage.objects);`;
 require(sql(emptySql)==="t");

 stage="native-rest-container-binding";
 const name="supabase_rest_pr359-cba-independent-restore", net="supabase_network_pr359-cba-independent-restore";
 const rest=docker("inspect","--format","{{.Id}}",name);
 const db=docker("inspect","--format","{{.Id}}","supabase_db_pr359-cba-independent-restore");
 const kong=docker("inspect","--format","{{.Id}}","supabase_kong_pr359-cba-independent-restore");
 require([rest,db,kong].every(x=>/^[0-9a-f]{64}$/.test(x)) && new Set([rest,db,kong]).size===3);
 require(docker("inspect","--format","{{.Name}}|{{.State.Running}}|{{.HostConfig.Privileged}}",rest)==="/"+name+"|true|false");
 require(isDeepStrictEqual(Object.keys(json(docker("inspect","--format","{{json .NetworkSettings.Networks}}",rest))),[net]));
 guardDiagnostics.exactNativeRestContainer=true;

 stage="native-rest-api";
 const {api}=bindLocalStorageSdk(binding,v=>{stage=v;},false);
 const service=process.env.SUPABASE_SERVICE_ROLE_KEY;
 require(typeof service==="string"&&service.length>20);
 // Poll only the normal read endpoint on the exact bound local origin. Never
 // retry any write, change provider state, or force a schema-cache reload.
 stage="native-rest-empty-reads";
 const responses={};
 for(let attempt=0;attempt<10;attempt++){
   let ready=true;
   for(const [table,columns] of tables){
     try{
       const url=new URL("/rest/v1/"+table,api.origin);
       url.searchParams.set("select",columns);
       url.searchParams.set("limit","1");
       const response=await fetch(url,{redirect:"error",signal:AbortSignal.timeout(3000),
         headers:{apikey:service,authorization:"Bearer "+service,accept:"application/json"}});
       const result=response.status===200?await response.json():null;
       const empty=response.status===200&&Array.isArray(result)&&result.length===0;
       responses[table]={status:response.status,empty};
       ready&&=empty;
     }catch{responses[table]={status:null,empty:false};ready=false;}
   }
   if(ready){nativeRestReady=true;break;}
   if(attempt<9)await new Promise(resolve=>setTimeout(resolve,500));
 }
 require(sql(emptySql)==="t");
 require(isDeepStrictEqual(json(sql(read("scripts/pr359-cba-candidate-catalog.sql"))),catalog));

 // Provenance comparison only. The exact reviewed overlay has a hard
 // disposable-clone database-name guard; never change it or execute it on
 // default postgres. Equality of definitions is not a business-flow proof.
 stage="provisioning-overlay-catalog";
 try {
 const artifact=read(path.join(verified,"disposable-provisioning-overlay.sql"));
 const review=json(read(path.join(verified,"local-provisioning-overlay-evidence.json")));
 require(artifact===read("scripts/pr359-cba-provisioning-package-repair-rehearsal.sql") &&
   artifact.includes("current_database()<>'pr359_runtime_integration_test'") &&
   review.format==="powerhub-cba-local-provisioning-overlay-v1" && review.revision===revision &&
   review.originalImportSha256===sha(fs.readFileSync(path.join(verified,"verified-import.sql"))) &&
   review.overlaySha256===sha(artifact) && review.committedDisposablePeer===true &&
   review.metadataUnchanged===true && review.otherCatalogUnchanged===true &&
   review.overlayIncludedInOriginalImport===false && review.hostedInstallAuthorized===false &&
   review.releaseAuthorized===false && Array.isArray(review.changes) && review.changes.length===2);
 const matching=catalog.objects.filter(x=>x.kind==="function"&&x.schema==="public"&&
   x.name==="powerhub_admin_complete_generator_owner_provisioning");
 require(matching.length===2&&new Set(review.changes.map(x=>x.id)).size===2&&
   review.changes.every(c=>/^[a-f0-9]{64}$/.test(c.before)&&/^[a-f0-9]{64}$/.test(c.after)&&
     c.before!==c.after&&matching.some(x=>x.id===c.id)));
 const matches=key=>review.changes.every(c=>matching.some(x=>x.id===c.id&&x.definition_sha256===c[key]));
 overlayStatus=matches("after")?"reviewed_definitions_already_present":matches("before")
   ?"reviewed_overlay_not_installed_default_guard_preserved":"reviewed_overlay_composition_unverified";
 } catch { overlayStatus="reviewed_overlay_provenance_unverified"; }
 return {...base,nativeRestReady,normalEmptyReads:responses,overlayStatus,overlayApplied:false,
   databaseUnchanged:true,guardDiagnostics};
}
try{
 const receipt=await main();
 fs.writeFileSync(out,JSON.stringify(receipt)+"\n",{flag:"wx",mode:0o600});
 console.log("PR359_CBA_NATIVE_LOCAL_REST_"+(nativeRestReady?"PASS":"PENDING")+
   " normal_empty_reads="+nativeRestReady+" overlay_status="+overlayStatus+" staff_creation=false hosted=false");
 if(!nativeRestReady)process.exitCode=1;
}catch{
 if(temp&&path.isAbsolute(temp))fs.writeFileSync(out,JSON.stringify({...base,nativeRestReady,overlayStatus,
   overlayApplied:false,stage,guardDiagnostics})+"\n",{flag:"wx",mode:0o600});
 console.log("PR359_CBA_NATIVE_LOCAL_REST_PENDING stage="+stage+" hosted=false");
 process.exitCode=1;
}
