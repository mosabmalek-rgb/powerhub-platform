import {readFileSync} from "node:fs";
import {pathToFileURL} from "node:url";

// Historical trial projects remain excluded even if an inspection snapshot is wrong.
const reviewedTrialOrigins = Object.freeze({
 staging: "https://iyuryuhaylhisjfcrwkz.supabase.co",
 production: "https://vvcdiqcyhaloxesvpppc.supabase.co",
});

function origin(value,label){
 let parsed;
 try {
  if(typeof value!=="string"||value!==value.trim()||!value)throw new Error();
  parsed=new URL(value);
 } catch {
  throw new Error(label+" must be an explicit HTTPS origin");
 }
 if(parsed.protocol!=="https:"||parsed.username||parsed.password||parsed.pathname!=="/"||parsed.search||parsed.hash||
  (value!==parsed.origin&&value!==parsed.origin+"/"))
  throw new Error(label+" must be an explicit HTTPS origin");
 if(!/^[a-z0-9]{20}\.supabase\.co$/.test(parsed.hostname)||parsed.port)
  throw new Error(label+" must use the canonical Supabase project hostname");
 return parsed.origin;
}

// Values must come from individually observed build and server settings;
// environment agreement is not proof of credential or caller isolation.
export function checkCleanLaunchOrigins(input){
 const staging=origin(input?.trialOrigins?.staging,"trial staging");
 const production=origin(input?.trialOrigins?.production,"trial production");
 if(staging===production)throw new Error("The two reviewed trial origins must be distinct");
 if(staging!==reviewedTrialOrigins.staging||production!==reviewedTrialOrigins.production)
  throw new Error("Inspected trial origins do not match the reviewed trial project inventory");
 const target=origin(input?.approvedTargetOrigin,"approved launch target");
 if(target===staging||target===production)throw new Error("Launch target cannot be either reviewed trial database");
 const browser=origin(input?.browserBuildOrigin,"built browser application");
 const server=origin(input?.serverRuntimeOrigin,"server runtime");
 const mobileAuth=origin(input?.mobileAuthRuntimeOrigin,"mobile login runtime");
 if(browser!==target||server!==target||mobileAuth!==target)
  throw new Error("Browser build, server runtime and mobile login must name the approved launch target");
 return {
  format:"powerhub-cba-clean-launch-origin-check-v3",originConfigurationMatched:true,
  operationalIsolationVerified:false,releaseAuthorized:false,
  outstandingEvidence:["target-scoped credentials","old scheduled producers and callback receivers cannot write","read-only target catalog parity"],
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
