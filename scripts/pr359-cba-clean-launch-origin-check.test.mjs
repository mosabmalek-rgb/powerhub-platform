import assert from "node:assert/strict";
import test from "node:test";
import {checkCleanLaunchOrigins} from "./pr359-cba-clean-launch-origin-check.mjs";

const expected="https://cccccccccccccccccccc.supabase.co";
const old1="https://iyuryuhaylhisjfcrwkz.supabase.co";
const old2="https://vvcdiqcyhaloxesvpppc.supabase.co";
const reviewed={approvedTargetOrigin:expected,browserBuildOrigin:expected+"/",serverRuntimeOrigin:expected,mobileAuthRuntimeOrigin:expected,
 trialOrigins:{staging:old1,production:old2}};

test("matching visibly separate origins are configuration evidence only",()=>{
 const result=checkCleanLaunchOrigins(reviewed);
 assert.equal(result.originConfigurationMatched,true);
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
