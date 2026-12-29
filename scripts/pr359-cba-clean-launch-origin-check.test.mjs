import assert from "node:assert/strict";
import test from "node:test";
import {checkCleanLaunchOrigins} from "./pr359-cba-clean-launch-origin-check.mjs";

const expected="https://wfsaitbkrxjufhihjyim.supabase.co";
const old1="https://iyuryuhaylhisjfcrwkz.supabase.co";
const old2="https://vvcdiqcyhaloxesvpppc.supabase.co";
const api="https://clean-release.example.com";
const platformRevision="abc123".repeat(6)+"abcd";
const apkDigest="0123456789abcdef".repeat(4);
const reviewed={expectedPlatformRevision:platformRevision,browserBuildRevision:platformRevision,serverRuntimeRevision:platformRevision,observedApiIngressRevision:platformRevision,expectedAndroidApkSha256:apkDigest,inspectedAndroidApkSha256:apkDigest,approvedApiOrigin:api,browserApiOrigin:api+"/",androidReleaseApiOrigin:api,observedApiIngressOrigin:api,approvedTargetOrigin:expected,browserBuildOrigin:expected+"/",serverRuntimeOrigin:expected,mobileAuthRuntimeOrigin:expected,
 trialOrigins:{staging:old1,production:old2}};

test("matching visibly separate origins are configuration evidence only",()=>{
 const result=checkCleanLaunchOrigins(reviewed);
 assert.equal(result.originConfigurationMatched,true);
 assert.equal(result.applicationApiOriginsMatched,true);
 assert.equal(result.platformRevisionMatched,true);
 assert.equal(result.selectedLaunchProjectMatched,true);
 assert.equal(result.androidArtifactMatched,true);
 assert.equal(result.operationalIsolationVerified,false);
 assert.equal(result.releaseAuthorized,false);
 assert.ok(result.outstandingEvidence.some(x=>x.includes("old scheduled producers")));
 assert.doesNotMatch(JSON.stringify(result),/supabase\.co/);
});
test("cannot accept a reviewed trial target even if browser and server agree",()=>{
 for(const old of [old1,old2]){
  assert.throws(()=>checkCleanLaunchOrigins({...reviewed,approvedTargetOrigin:old,browserBuildOrigin:old,serverRuntimeOrigin:old}),/reviewed trial database/);
 }
 assert.throws(()=>checkCleanLaunchOrigins({...reviewed,trialOrigins:{staging:old1,production:old1}}),/distinct/);
});
test("an unreviewed third project cannot become approved by matching every deployment setting",()=>{
 const project="https://cccccccccccccccccccc.supabase.co";
 assert.throws(()=>checkCleanLaunchOrigins({...reviewed,approvedTargetOrigin:project,
  browserBuildOrigin:project,serverRuntimeOrigin:project,mobileAuthRuntimeOrigin:project}),
  err=>err.message==="Launch target does not match the selected clean project"&&!err.message.includes(project));
 assert.equal(checkCleanLaunchOrigins({...reviewed,approvedTargetOrigin:expected+"/"}).selectedLaunchProjectMatched,true);
});
test("separately checks browser build and runtime, with no missing setting fallback",()=>{
 for(const key of ["browserBuildOrigin","serverRuntimeOrigin","mobileAuthRuntimeOrigin"]){
  assert.throws(()=>checkCleanLaunchOrigins({...reviewed,[key]:old1}),/must name the approved launch target/);
  assert.throws(()=>checkCleanLaunchOrigins({...reviewed,[key]:undefined}),/explicit HTTPS origin/);
 }
 assert.throws(()=>checkCleanLaunchOrigins({...reviewed,trialOrigins:{staging:old1}}),/trial production/);
});
test("refuses credentials, paths and ambiguous origin strings without echoing them",()=>{
 for(const bad of ["http://cccccccccccccccccccc.supabase.co",expected+"/rest/v1",expected+"/?",expected+"/#",
  "https://test-user:test-password@cccccccccccccccccccc.supabase.co"," "+expected,expected+":443",expected+"/./"]){
  assert.throws(()=>checkCleanLaunchOrigins({...reviewed,serverRuntimeOrigin:bad}),err=>
   err.message==="server runtime must be an explicit HTTPS origin");
 }
});
test("rejects a custom hostname even when its URL agrees, because it could alias a trial project",()=>{
 const alias="https://launch.example.invalid";
 assert.throws(()=>checkCleanLaunchOrigins({...reviewed,browserBuildOrigin:alias,serverRuntimeOrigin:alias,approvedTargetOrigin:alias}),/canonical Supabase project hostname/);
});

test("matching web and admin origins cannot hide a stale Android login target",()=>{
 for(const stale of [old1,old2]){
  assert.throws(()=>checkCleanLaunchOrigins({...reviewed,mobileAuthRuntimeOrigin:stale}),err=>
   err.message==="Browser build, server runtime and mobile login must name the approved launch target");
 }
 assert.throws(()=>checkCleanLaunchOrigins({...reviewed,mobileAuthRuntimeOrigin:undefined}),/mobile login runtime/);
});


test("mistyped or swapped trial inventory cannot reclassify a historical target as new",()=>{
 for(const trialOrigins of [
  {staging:old2,production:old1},
  {staging:"https://ssssssssssssssssssss.supabase.co",production:"https://pppppppppppppppppppp.supabase.co"},
 ]){
  for(const target of [expected,old1,old2]){
   assert.throws(()=>checkCleanLaunchOrigins({...reviewed,trialOrigins,approvedTargetOrigin:target,
    browserBuildOrigin:target,serverRuntimeOrigin:target,mobileAuthRuntimeOrigin:target}),err=>
     err.message==="Inspected trial origins do not match the reviewed trial project inventory");
  }
 }
});

test("a matching Supabase configuration cannot hide an APK pinned to an older application API",()=>{
 const stale="https://older-release.vercel.app";
 for(const key of ["browserApiOrigin","androidReleaseApiOrigin","observedApiIngressOrigin"]){
  assert.throws(()=>checkCleanLaunchOrigins({...reviewed,[key]:stale}),/must name the approved application origin/);
 }
});
test("API entries require independent explicit application origins and do not echo values",()=>{
 for(const key of ["approvedApiOrigin","browserApiOrigin","androidReleaseApiOrigin","observedApiIngressOrigin"]){
  for(const bad of [undefined,expected,"http://clean-release.example.com",api+"/api",api+"/?",api+":443",api+"/#",
   "https://user:secret@clean-release.example.com","https://127.0.0.1","https://localhost"]){
   assert.throws(()=>checkCleanLaunchOrigins({...reviewed,[key]:bad}),
    error=>/must be an explicit HTTPS application origin$/.test(error.message)&&!error.message.includes("secret"));
  }
 }
 assert.doesNotMatch(JSON.stringify(checkCleanLaunchOrigins(reviewed)),/clean-release/);
});

test("matching origins cannot pass with a stale deployment or a different APK",()=>{
 for(const key of ["browserBuildRevision","serverRuntimeRevision","observedApiIngressRevision"]){
  for(const drift of [undefined,"1".repeat(40),platformRevision.slice(0,12)]){
   assert.throws(()=>checkCleanLaunchOrigins({...reviewed,[key]:drift}),/Platform revision does not match/);
  }
 }
 for(const drift of [undefined,"f".repeat(64),apkDigest.slice(0,40)]){
  assert.throws(()=>checkCleanLaunchOrigins({...reviewed,inspectedAndroidApkSha256:drift}),/Android package does not match/);
 }
 assert.throws(()=>checkCleanLaunchOrigins({...reviewed,
  expectedAndroidApkSha256:"0".repeat(64),inspectedAndroidApkSha256:"0".repeat(64),
 }),/Android package does not match/);
 const result=JSON.stringify(checkCleanLaunchOrigins(reviewed));
 assert.ok(!result.includes(platformRevision)&&!result.includes(apkDigest));
});
