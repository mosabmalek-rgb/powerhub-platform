import {readFileSync} from "node:fs";
import {pathToFileURL} from "node:url";

import { cleanSupabaseOrigin, origin, reviewedTrialOrigins } from "./pr359-cba-supabase-origins.mjs";

// The release snapshot can describe the owner-selected project, not
// approve another one. Shared Pages tooling still supports isolated fixtures.
export const reviewedLaunchOrigin = "https://wfsaitbkrxjufhihjyim.supabase.co";

function apiOrigin(value,label){
 let parsed;
 try {
  if(typeof value!=="string"||!value)throw new Error();
  parsed=new URL(value);
  if(parsed.protocol!=="https:"||parsed.username||parsed.password||parsed.port||
   (value!==parsed.origin&&value!==parsed.origin+"/")||
   !/^(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$/.test(parsed.hostname)||
   /(?:^|\.)supabase\.co$/.test(parsed.hostname))throw new Error();
 } catch {
  throw new Error(label+" must be an explicit HTTPS application origin");
 }
 return parsed.origin;
}

function matchReleaseEvidence(expected,observed,length,label){
 const valid=value=>typeof value==="string"&&value.length===length&&/^[0-9a-f]+$/.test(value)&&!/^0+$/.test(value);
 if(!valid(expected)||observed.some(value=>!valid(value)||value!==expected))
  throw new Error(label+" does not match the reviewed release artifact");
}

// A free project can pause or change provider build after a previous test.
// This compares freshly collected, independent control-plane and read-only
// connection observations; it is not a management or database client.
function checkLaunchAvailability(snapshot, target, nowMs){
 const projectRef=new URL(target).hostname.split(".")[0];
 if(snapshot?.project?.ref!==projectRef||snapshot?.database?.projectRef!==projectRef)
  throw new Error("Target availability observations must name the reviewed project");
 if(snapshot.project.status!=="ACTIVE_HEALTHY")
  throw new Error("Target project is not active and healthy");
 if(snapshot.project.postgresBuild!=="17.12.0.012"||snapshot.database.serverVersionNum!==170012)
  throw new Error("Observed provider build differs from the reviewed disposable build");
 if(snapshot.database.databaseName!=="postgres"||snapshot.database.readOnly!==true||
    snapshot.database.connected!==true)
  throw new Error("Fresh read-only target database connectivity is required");
 function fresh(value){
  if(typeof value!=="string"||!/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{3})?Z$/.test(value))return false;
  const stamp=Date.parse(value);
  return Number.isFinite(stamp)&&new Date(stamp).toISOString()===(value.includes(".")?value:value.replace(/Z$/,".000Z"))&&
   stamp<=nowMs&&nowMs-stamp<=15*60_000;
 }
 if(!fresh(snapshot.project.observedAt)||!fresh(snapshot.database.observedAt))
  throw new Error("Target availability observations are missing, future or stale");
}

// Values must come from individually observed build and server settings;
// environment agreement is not proof of credential or caller isolation.
export function checkCleanLaunchOrigins(input,nowMs=Date.now()){
 const staging=origin(input?.trialOrigins?.staging,"trial staging");
 const production=origin(input?.trialOrigins?.production,"trial production");
 if(staging===production)throw new Error("The two reviewed trial origins must be distinct");
 if(staging!==reviewedTrialOrigins.staging||production!==reviewedTrialOrigins.production)
  throw new Error("Inspected trial origins do not match the reviewed trial project inventory");
 const target=cleanSupabaseOrigin(input?.approvedTargetOrigin);
 if(target!==reviewedLaunchOrigin) throw new Error("Launch target does not match the selected clean project");
 const browser=origin(input?.browserBuildOrigin,"built browser application");
 const server=origin(input?.serverRuntimeOrigin,"server runtime");
 const mobileAuth=origin(input?.mobileAuthRuntimeOrigin,"mobile login runtime");
 if(browser!==target||server!==target||mobileAuth!==target)
  throw new Error("Browser build, server runtime and mobile login must name the approved launch target");
 const api=apiOrigin(input?.approvedApiOrigin,"approved application API");
 const browserApi=apiOrigin(input?.browserApiOrigin,"built browser API");
 const mobileApi=apiOrigin(input?.androidReleaseApiOrigin,"Android release API");
 const ingress=apiOrigin(input?.observedApiIngressOrigin,"deployment API ingress");
 if(browserApi!==api||mobileApi!==api||ingress!==api)
  throw new Error("Browser API, Android release API and deployment ingress must name the approved application origin");
 // Agreement on a URL does not identify which code is serving it. Pin the
 // inspected build, server and ingress to the reviewed platform commit, and
 // the inspected Android configuration to the exact reviewed APK bytes.
 matchReleaseEvidence(input?.expectedPlatformRevision,[input?.browserBuildRevision,
  input?.serverRuntimeRevision,input?.observedApiIngressRevision],40,"Platform revision");
 matchReleaseEvidence(input?.expectedAndroidApkSha256,[input?.inspectedAndroidApkSha256],64,"Android package");
 checkLaunchAvailability(input?.targetAvailability,target,nowMs);
 return {
  format:"powerhub-cba-clean-launch-origin-check-v7",availabilitySnapshotMatched:true,originConfigurationMatched:true,applicationApiOriginsMatched:true,
  platformRevisionMatched:true,androidArtifactMatched:true,selectedLaunchProjectMatched:true,
  operationalIsolationVerified:false,releaseAuthorized:false,
  outstandingEvidence:["target-scoped credentials and stable signing key","old scheduled producers and callback receivers cannot write","read-only target catalog parity","runtime browser and Android API routing"],
 };
}

if(process.argv[1]&&import.meta.url===pathToFileURL(process.argv[1]).href){
 try{
  if(process.argv.length!==3)throw new Error("Provide one inspected origin snapshot file");
  const input=JSON.parse(readFileSync(process.argv[2],"utf8"));
  process.stdout.write(JSON.stringify(checkCleanLaunchOrigins(input),null,2)+"\n");
 } catch(error) {
  // No URLs, configuration bytes, credential values, or filenames in output.
  const reported=error instanceof SyntaxError||error?.code?"Could not read the inspected origin snapshot":error?.message;
  process.stderr.write("Clean launch origin check failed: "+reported+"\n");
  process.exitCode=1;
 }
}
