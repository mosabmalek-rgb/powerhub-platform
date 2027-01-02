import assert from "node:assert/strict";
import test from "node:test";
import { resolvePagesBuildTarget, pagesRuntimeReady, pagesSchedulerConfigAllowsHandoff, pagesSupabaseConnectSources } from "./target.mjs";
import { reviewedTrialOrigins } from "../scripts/pr359-cba-supabase-origins.mjs";
const target="https://cccccccccccccccccccc.supabase.co";
const key="sb_publishable_isolated_fixture_long";
const env={POWERHUB_APPROVED_SUPABASE_ORIGIN:target,POWERHUB_CLOUDFLARE_PAGES:"1",
 VITE_SUPABASE_URL:target,SUPABASE_URL:target,VITE_SUPABASE_PUBLISHABLE_KEY:key,
 SUPABASE_SERVICE_ROLE_KEY:"sb_secret_fixture_admin",JWT_SECRET:"fixture-only-synthetic-session-secret"};

test("Pages pins one clean origin and closes mismatched build and runtime routes",()=>{
 assert.deepEqual(resolvePagesBuildTarget(env),{target,publishableKey:key});
 assert.equal(pagesRuntimeReady(env,{...env},target,key),true);
 for(const field of ["POWERHUB_APPROVED_SUPABASE_ORIGIN","VITE_SUPABASE_URL","SUPABASE_URL"]){
  for(const obsolete of Object.values(reviewedTrialOrigins)){
   assert.equal(pagesRuntimeReady({...env,[field]:obsolete},env,target,key),false);
   assert.equal(pagesRuntimeReady(env,{...env,[field]:obsolete},target,key),false);
  }
 }
 for(const field of ["JWT_SECRET","SUPABASE_SERVICE_ROLE_KEY","POWERHUB_CLOUDFLARE_PAGES"]){
  assert.equal(pagesRuntimeReady(env,{...env,[field]:undefined},target,key),false);
  assert.equal(pagesRuntimeReady({...env,[field]:"wrong"},env,target,key),false);
 }
 assert.equal(pagesRuntimeReady(env,env,target,undefined),false);
 assert.equal(pagesRuntimeReady(env,env,target,"sb_publishable_different"),false);
});

test("rejects both trial projects even when browser, server and inspected target agree",()=>{
 for(const old of Object.values(reviewedTrialOrigins)){
  const supplied={...env,POWERHUB_APPROVED_SUPABASE_ORIGIN:old,VITE_SUPABASE_URL:old,SUPABASE_URL:old};
  assert.throws(()=>resolvePagesBuildTarget(supplied),/reviewed trial database/);
  assert.equal(pagesRuntimeReady(supplied,supplied,old,key),false);
 }
 assert.throws(()=>resolvePagesBuildTarget({...env,POWERHUB_APPROVED_SUPABASE_ORIGIN:undefined}),/explicit HTTPS origin/);
 assert.throws(()=>resolvePagesBuildTarget({...env,VITE_SUPABASE_PUBLISHABLE_KEY:"sb_secret_fixture"}),/Browser build/);
});

test("Pages legacy schedule requires an explicit consistent mode and credential to enable",()=>{
 const allowed=pagesSchedulerConfigAllowsHandoff;
 assert.equal(allowed({},{}),false);
 for(const mode of ["","TRUE","0","invalid",undefined]){
  assert.equal(allowed({POWERHUB_PAUSE_SCHEDULED_JOBS:mode},{POWERHUB_PAUSE_SCHEDULED_JOBS:mode}),false);
 }
 const paused={POWERHUB_PAUSE_SCHEDULED_JOBS:"true"};
 const enabled={POWERHUB_PAUSE_SCHEDULED_JOBS:"false",CRON_SECRET:"only-test-secret"};
 assert.equal(allowed(paused,paused),true);
 assert.equal(allowed(paused,enabled),false);
 assert.equal(allowed(enabled,paused),false);
 assert.equal(allowed(enabled,{...enabled,CRON_SECRET:undefined}),false);
 assert.equal(allowed(enabled,{...enabled,CRON_SECRET:"not-the-same"}),false);
 const blank={...enabled,CRON_SECRET:"  "};
 assert.equal(allowed(blank,blank),false);
 const padded={...enabled,CRON_SECRET:" test-secret "};
 assert.equal(allowed(padded,padded),false);
 assert.equal(allowed(enabled,enabled),true);
});

test("the worker checks its actual public key and rejects empty runtime secrets",()=>{
 for (const mismatch of [undefined, "sb_publishable_different_fixture", "", " "]) {
  assert.equal(pagesRuntimeReady(env,{...env,VITE_SUPABASE_PUBLISHABLE_KEY:mismatch},target,key),false);
 }
 for (const field of ["SUPABASE_SERVICE_ROLE_KEY","JWT_SECRET"]) {
  for (const value of [" ", " padded-fixture ", 1]) {
   const invalid={...env,[field]:value};
   assert.equal(pagesRuntimeReady(invalid,invalid,target,key),false);
  }
 }
});

test("CSP admits REST and Realtime on only the clean build target",()=>{
 assert.equal(pagesSupabaseConnectSources(target),
  "https://cccccccccccccccccccc.supabase.co wss://cccccccccccccccccccc.supabase.co");
 for(const bad of [...Object.values(reviewedTrialOrigins),target+"/",target+"; connect-src *",
  "wss://cccccccccccccccccccc.supabase.co","https://*.supabase.co","https://cccccccccccccccccccc.supabase.co:444"]) {
  assert.throws(()=>pagesSupabaseConnectSources(bad));
 }
});

test("clean Pages refuses a short or reused signing key even when every binding matches",()=>{
 for(const secret of ["x".repeat(31),key,"synthetic-stable-credential-for-test"]){
  const testEnv={...env,JWT_SECRET:secret};
  if(secret==="synthetic-stable-credential-for-test")testEnv.SUPABASE_SERVICE_ROLE_KEY=secret;
  assert.equal(pagesRuntimeReady(testEnv,{...testEnv},target,key),false);
 }
 const stable={...env,JWT_SECRET:"x".repeat(32)};
 assert.equal(pagesRuntimeReady(stable,{...stable},target,key),true);
 const rotated={...stable,SUPABASE_SERVICE_ROLE_KEY:"sb_secret_replacement_fixture_provider_key"};
 assert.equal(pagesRuntimeReady(rotated,{...rotated},target,key),true);
 assert.equal(pagesRuntimeReady(rotated,stable,target,key),false);
});

test("clean Pages rejects public, legacy and malformed admin bindings without treating shape as scope proof",()=>{
 const candidates=[key,"sb_publishable_another_project_fixture","eyJhbGciOiJIUzI1NiJ9.eyJyb2xlIjoic2VydmljZV9yb2xlIn0.synthetic",
  "fixture-admin","sb_secret_","sb_secret_fixture with space"," sb_secret_fixture",undefined];
 for(const value of candidates){
  const invalid={...env,SUPABASE_SERVICE_ROLE_KEY:value};
  assert.equal(pagesRuntimeReady(invalid,{...invalid},target,key),false);
 }
 for(const JWT_SECRET of ["sb_secret_other_fixture_long_enough_to_sign","sb_publishable_other_fixture_long_enough_to_sign"]){
  const invalid={...env,JWT_SECRET};
  assert.equal(pagesRuntimeReady(invalid,{...invalid},target,key),false);
 }
 // The prefix is only a configuration check, not evidence of project scope.
 assert.equal(pagesRuntimeReady(env,{...env},target,key),true);
});
