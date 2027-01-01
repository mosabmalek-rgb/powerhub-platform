// Opt-in continuation on the verified native Auth/REST linkage fixture.
// Seeds only the source-bound reference package; real public application
// read on the same DB. No first platform-owner identity or admin mutation.
import fs from "node:fs";
import path from "node:path";
import { createHash } from "node:crypto";
import { request } from "node:http";
import { isDeepStrictEqual } from "node:util";
import { verifyLocalStorageRuntime, bindLocalStorageSdk } from "./pr359-cba-local-storage-binding.mjs";
import { verifyPeerCatalog } from "./pr359-cba-verify-repaired-peer.mjs";
const temp=process.env.RUNNER_TEMP||"",revision=process.env.GITHUB_SHA||"";
const base={format:"powerhub-cba-native-local-reference-app-v1",revision,hosted:false,
 ownerProvisioningVerified:false,staffCreationVerified:false,releaseAuthorized:false};
const require=v=>{if(!v)throw Error("guard");};
const read=p=>fs.readFileSync(p,"utf8"),json=JSON.parse,sha=v=>createHash("sha256").update(v).digest("hex");
let stage="scope",referenceSeedVerified=false,nativeRestReferenceVerified=false,mountedCatalogVerified=false,ownerPrerequisiteAbsent=false;
const emptyIdentitySql=`SELECT current_database()='postgres' AND current_user='postgres' AND session_user='postgres'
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
 require(process.env.POWERHUB_CBA_NATIVE_REFERENCE_APP_PROOF==="1"&&
  process.env.POWERHUB_CBA_NATIVE_AUTH_LINKAGE_PROOF==="1"&&
  process.env.POWERHUB_CBA_NATIVE_REST_PROOF==="1"&&process.env.POWERHUB_CBA_REPAIRED_STORAGE_PREP==="1"&&
  !process.env.VERCEL&&!process.env.VERCEL_ENV);
 const binding=verifyLocalStorageRuntime({onStage:v=>{stage=v;},guardDiagnostics:{}});
 const {sql}=binding;
 stage="same-revision-receipts";
 const linkage=json(read(path.join(temp,"cba-native-local-auth-linkage-evidence.json")));
 const rest=json(read(path.join(temp,"cba-native-local-rest-evidence.json")));
 const join=json(read(path.join(temp,"cba-parked-schema-join","parked-schema-join-receipt.json")));
 const prep=json(read(path.join(temp,"cba-repaired-storage-prep-evidence.json")));
 require(linkage.format==="powerhub-cba-native-local-auth-linkage-v1"&&linkage.revision===revision&&
  linkage.sameDbAuth===true&&linkage.sameDbRest===true&&linkage.normalPasswordLogin===true&&linkage.cleaned===true&&
  linkage.hosted===false&&linkage.ownerProvisioningVerified===false&&linkage.staffCreationVerified===false&&linkage.releaseAuthorized===false&&
  rest.revision===revision&&rest.nativeRestReady===true&&rest.databaseUnchanged===true&&rest.overlayStatus==="reviewed_definitions_already_present"&&
  rest.overlayApplied===false&&rest.hosted===false&&rest.releaseAuthorized===false&&
  prep.revision===revision&&join.revision===revision&&prep.repairedDraftSha256===join.draftSha256&&
  prep.repairedDefaultPostgresCatalogAndDdlVerified===true&&prep.emptyTables===188&&prep.localWorkersParked===true&&prep.providerPrerequisitesUnchanged===true&&
  prep.hosted===false&&prep.releaseAuthorized===false);
 const catalogSql=read("scripts/pr359-cba-candidate-catalog.sql"),before=json(sql(catalogSql));
 require(isDeepStrictEqual(verifyPeerCatalog(json(read(path.join(temp,"cba-parked-schema-join","parked-original-catalog.json"))),before),join.deltas));
 require(sql(emptyIdentitySql)==="t"&&sql("SELECT count(*) FROM public.platform_settings;")==="0");
 stage="reference-artifact-integrity";
 const verified=path.join(temp,"cba-verified-baseline-candidate"),checks=read(path.join(verified,"SHA256SUMS"));
 require(sha(checks)===join.verifiedPackageChecksumsSha256);
 const exactArtifact=name=>{
  const matches=checks.split("\n").filter(l=>l.endsWith("  "+name)&&/^[a-f0-9]{64}  [a-z0-9.-]+$/.test(l));
  require(matches.length===1);
  const bytes=fs.readFileSync(path.join(verified,name));require(sha(bytes)===matches[0].slice(0,64));
  return bytes.toString("utf8");
 };
 const seedText=exactArtifact("reference-seed-candidate.json"),install=exactArtifact("reference-seed-install-local.sql");
 const projection=exactArtifact("reference-seed-projection.sql");
 require(seedText.length<100000&&projection===read("scripts/pr359-cba-reference-seed-payload.sql"));
 const seed=json(seedText);
 require(seed.format==="powerhub-cba-reference-seed-v1"&&seed.catalog?.setting_key==="subscription_package_catalog"&&seed.catalog.is_enabled===true&&
  Array.isArray(seed.catalog.value?.packages)&&seed.catalog.value.packages.length===5&&
  Array.isArray(seed.features)&&seed.features.length===17&&Array.isArray(seed.policies)&&seed.policies.length===100);
 stage="reference-seed";
 sql(install,["-v","cba_reference_seed_json="+seedText]);
 const projectionSql="CREATE TEMP VIEW cba_reference_seed_observed AS\n"+projection+
  "\nBEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\nSELECT payload FROM pg_temp.cba_reference_seed_observed;\nCOMMIT;\n";
 require(isDeepStrictEqual(json(sql(projectionSql)),seed)&&sql(emptyIdentitySql)==="t"&&isDeepStrictEqual(json(sql(catalogSql)),before));
 referenceSeedVerified=true;
 stage="native-reference-reads";
 const {api}=bindLocalStorageSdk(binding,v=>{stage=v;},false);
 stage="native-reference-reads";
 const service=process.env.SUPABASE_SERVICE_ROLE_KEY;
 const readRest=async(table,query)=>{
  const url=new URL("/rest/v1/"+table,api.origin);
  for(const [key,value] of Object.entries(query))url.searchParams.set(key,value);
  const res=await fetch(url,{redirect:"error",signal:AbortSignal.timeout(5000),headers:{apikey:service,authorization:"Bearer "+service,accept:"application/json"}});
  require(res.status===200);return await res.json();
 };
 const catalogRows=await readRest("platform_settings",{select:"setting_key,is_enabled,value,message",setting_key:"eq.subscription_package_catalog"});
 require(isDeepStrictEqual(catalogRows,[seed.catalog]));
 require(isDeepStrictEqual(await readRest("feature_catalog",{select:"feature_key,name,description,category,feature_type,limit_type,enforcement_mode,is_active,sort_order",order:"feature_key.asc"}),seed.features));
 require(isDeepStrictEqual(await readRest("package_feature_policies",{select:"package_code,feature_key,policy,default_limit,limit_mode,source",order:"package_code.asc,feature_key.asc"}),seed.policies));
 nativeRestReferenceVerified=true;
 stage="actual-public-app-mount";
 // No admin/auth route exposed. Mount the actual router/context for precisely
 // the ordinary unauthenticated public plan query, with native loopback REST.
 process.env.NODE_ENV="test";
 const [{default:express},{createExpressMiddleware},{appRouter},{createContext}]=await Promise.all([
  import("express"),import("@trpc/server/adapters/express"),import("../server/routers.ts"),import("../server/_core/context.ts"),
 ]);
 const app=express();
 app.use((req,res,next)=>{if(req.method!=="GET"||req.url!=="/api/trpc/powerhub.publicPackageCatalog")return res.sendStatus(404);next();});
 app.use("/api/trpc",createExpressMiddleware({router:appRouter,createContext}));
 const server=app.listen(0,"127.0.0.1");
 try{
  await new Promise((resolve,reject)=>{if(server.listening)resolve();else{server.once("listening",resolve);server.once("error",reject);}});
  const address=server.address();require(address&&typeof address==="object"&&address.address==="127.0.0.1");
  const envelope=await new Promise((resolve,reject)=>{
   const req=request({host:"127.0.0.1",port:address.port,path:"/api/trpc/powerhub.publicPackageCatalog",method:"GET",headers:{accept:"application/json"}},res=>{
    if(res.statusCode!==200){res.resume();reject(Error("app status"));return;}
    let bytes="";res.setEncoding("utf8");
    res.on("data",chunk=>{bytes+=chunk;if(bytes.length>100000)req.destroy(Error("app bound"));});
    res.on("end",()=>{try{resolve(json(bytes));}catch{reject(Error("app json"));}});
    res.on("error",reject);
   });req.setTimeout(10000,()=>req.destroy(Error("app deadline")));req.on("error",reject);req.end();
  });
  const result=envelope?.result?.data?.json;
  const expected=seed.catalog.value.packages.filter(x=>x.active!==false);
  require(result&&Array.isArray(result.packages)&&result.packages.length===expected.length&&result.currency===(seed.catalog.value.currency??"ILS")&&
   result.version===Number(seed.catalog.value.version??1));
  for(const [i,p] of expected.entries()){
   const actual=result.packages[i];
   require(actual.code===p.code&&actual.name===p.name&&actual.price===p.price&&actual.includedSubscribers===p.includedSubscribers&&
    actual.platformUsers===p.platformUsers&&actual.fieldUsers===p.fieldUsers&&actual.branches===p.branches&&
    actual.logoPolicy===(["not_included","addon","included"].includes(String(p.logoPolicy))?String(p.logoPolicy):"not_included")&&
    actual.paymentDocumentationPolicy===(["not_included","addon","included"].includes(String(p.paymentDocumentationPolicy))?String(p.paymentDocumentationPolicy):"addon"));
  }
  // Policy fields are absent in the hard-coded fallback; actual data above
  // is therefore not merely a successful fallback display.
  mountedCatalogVerified=true;
 }finally{server.closeAllConnections();await new Promise(resolve=>server.close(resolve));}
 stage="owner-prerequisite";
 require(sql(emptyIdentitySql)==="t"&&isDeepStrictEqual(json(sql(projectionSql)),seed)&&isDeepStrictEqual(json(sql(catalogSql)),before));
 ownerPrerequisiteAbsent=sql("SELECT NOT EXISTS(SELECT FROM public.users WHERE platform_role='platform_owner');")==="t";
 require(ownerPrerequisiteAbsent);
 // Reference rows remain only on this dedicated disposable child for its
 // whole-stack teardown. No unapproved identity or grant is introduced.
}
const out=path.join(temp,"cba-native-local-reference-app-evidence.json");
try{
 await main();
 fs.writeFileSync(out,JSON.stringify({...base,referenceSeedVerified,nativeRestReferenceVerified,mountedCatalogVerified,ownerPrerequisiteAbsent})+"\n",{flag:"wx",mode:0o600});
 console.log("PR359_CBA_NATIVE_LOCAL_REFERENCE_APP_PASS exact_seed=true native_rest=true mounted_catalog=true platform_owner_absent=true owner_provisioning=false staff_creation=false hosted=false");
}catch{
 if(temp&&path.isAbsolute(temp))fs.writeFileSync(out,JSON.stringify({...base,referenceSeedVerified,nativeRestReferenceVerified,mountedCatalogVerified,ownerPrerequisiteAbsent,stage})+"\n",{flag:"wx",mode:0o600});
 console.log("PR359_CBA_NATIVE_LOCAL_REFERENCE_APP_PENDING stage="+stage+" hosted=false");process.exitCode=1;
}
