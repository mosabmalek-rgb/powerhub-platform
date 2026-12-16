// Integration-only loopback tRPC adapter over the independently restored clone.
// Authentication context is injected from exact disposable fixture identities;
// this does not certify Supabase Auth sign-in or the browser UI.
import assert from "node:assert/strict";
import { createServer, request } from "node:http";
import type { Server } from "node:http";
import type { AddressInfo } from "node:net";
import express from "express";
import { createExpressMiddleware } from "@trpc/server/adapters/express";
import { financialDepositCorrectionCandidateRouter } from "../server/financial-deposit-correction-candidate-router";
import { supabaseAdmin } from "../server/supabase-admin";
import type { SupabaseProfileUser } from "../server/supabase-profile";
import { randomUUID } from "node:crypto";

async function main(){
 assert.equal(process.env.GITHUB_ACTIONS,"true");
 assert.equal(process.env.GITHUB_REF,"refs/heads/test/cba-runtime-integration-20261207");
 assert.equal(process.env.LOCAL_PROJECT,process.env.RUNNER_TEMP+"/pr359-cba-independent-restore");
 assert.ok(!process.env.VERCEL&&!process.env.VERCEL_ENV);
 const upstream=new URL(process.env.CBA_TRPC_GATEWAY??"");
 assert.equal(upstream.protocol,"http:");
 assert.equal(upstream.hostname,"127.0.0.1");
 assert.equal(upstream.pathname,"/");
 assert.ok(!upstream.username&&!upstream.password&&!upstream.search&&!upstream.hash&&upstream.port);
 const values=(process.env.CBA_TRPC_SCOPE??"").split("|").map(Number);
 assert.equal(values.length,5);
 assert.ok(values.every(n=>Number.isSafeInteger(n)&&n>0));
 const [tenant,site,maker,checker,otherSite]=values;
 assert.notEqual(site,otherSite);assert.notEqual(maker,checker);
 const key=process.env.CBA_TRPC_LOCAL_JWT;
 assert.ok(key&&key.split(".").length===3);
 const listen=async(server:Server)=>{
  await new Promise<void>((resolve,reject)=>{server.once("error",reject);server.listen(0,"127.0.0.1",resolve);});
  return "http://127.0.0.1:"+ (server.address() as AddressInfo).port;
 };
 const close=async(server:Server)=>{server.closeAllConnections();await new Promise<void>((resolve,reject)=>server.close(e=>e?reject(e):resolve()));};
 // Supabase JS adds /rest/v1; the standalone PostgREST gateway uses /.
 const proxy=createServer((req,res)=>{
  if(!req.url?.startsWith("/rest/v1/")){res.writeHead(404).end();return;}
  const target=new URL(upstream);
  const parsed=new URL(req.url,"http://127.0.0.1");
  target.pathname=parsed.pathname.slice("/rest/v1".length);target.search=parsed.search;
  const call=request(target,{method:req.method,headers:{...req.headers,host:upstream.host}},r=>{
   res.writeHead(r.statusCode??502,r.headers);r.pipe(res);
  });
  call.on("error",()=>{if(!res.headersSent)res.writeHead(502);res.end();});
  req.pipe(call);
 });
 let appServer:Server|undefined;
 try{
  process.env.SUPABASE_URL=await listen(proxy);
  process.env.VITE_SUPABASE_URL=process.env.SUPABASE_URL;
  process.env.SUPABASE_SERVICE_ROLE_KEY=key;
  process.env.NODE_ENV="test";
  process.env.POWERHUB_CBA_LOCAL_DEPOSIT_CORRECTIONS="1";
  const {data,error}=await supabaseAdmin().from("users").select("id,auth_user_id,email,role,account_status,platform_role").in("id",[maker,checker]);
  assert.ok(!error&&data?.length===2,"fixture users not resolved");
  const profiles=new Map<number,SupabaseProfileUser>();
  for(const row of data!){
   assert.equal(row.role,"user");assert.equal(row.account_status,"active");assert.equal(row.platform_role,null);
   assert.equal(row.email,Number(row.id)===maker?"cba-correction-race-maker@example.invalid":"cba-correction-race-checker@example.invalid");
   const now=new Date();
   profiles.set(Number(row.id),{id:Number(row.id),openId:row.auth_user_id,name:null,email:row.email,loginMethod:null,role:"user",platformRole:null,accountStatus:"active",mustChangePassword:false,temporaryPasswordIssuedAt:null,createdAt:now,updatedAt:now,lastSignedIn:now});
  }
  const app=express();
  app.use("/trpc",createExpressMiddleware({
   router:financialDepositCorrectionCandidateRouter,
   createContext:({req,res})=>({req,res,user:profiles.get(Number(req.headers["x-cba-fixture-user"]))??null}),
  }));
  appServer=createServer(app);
  const origin=await listen(appServer);
  const device=randomUUID();
  async function invoke(procedure:string,input:unknown,mode:"GET"|"POST",actor?:number,deviceId=device){
   const headers:Record<string,string>={"content-type":"application/json","x-powerhub-device-id":deviceId};
   if(actor!==undefined)headers["x-cba-fixture-user"]=String(actor);
   const payload=JSON.stringify({json:input});
   const response=await fetch(origin+"/trpc/"+procedure+(mode==="GET"?"?input="+encodeURIComponent(payload):""),{method:mode,headers,body:mode==="POST"?payload:undefined,signal:AbortSignal.timeout(15000)});
   const body=await response.json();
   return {status:response.status,data:body.result?.data?.json,error:body.error?.json?.data?.code};
  }
  assert.equal((await invoke("availability",{siteId:site},"GET")).error,"UNAUTHORIZED");
  assert.equal((await invoke("availability",{siteId:site},"GET",checker)).data?.available,true);
  assert.equal((await invoke("availability",{siteId:otherSite},"GET",checker)).error,"FORBIDDEN");
  assert.equal((await invoke("availability",{siteId:site},"GET",checker,randomUUID())).error,"FORBIDDEN");
  for(const [kind,suffix,expected] of [["receipt",931,"compensated"],["refund",933,"recovered"],["application",935,"corrected"]] as const){
   const operationId="cba00000-0000-4000-8000-000000000"+suffix;
   const input={siteId:site,kind,operationId};
   const review=await invoke("review",input,"GET",checker);
   assert.equal(review.status,200,kind+" review HTTP");assert.equal(review.data?.status,expected);
   assert.equal(review.data?.requestedBy,maker);assert.equal(review.data?.approvedBy,checker);
   assert.equal(review.data?.canApprove,false);
   const approval={...input,confirmIndependentReview:true};
   assert.equal((await invoke("approve",{...approval,confirmIndependentReview:false},"POST",checker)).error,"BAD_REQUEST");
   assert.equal((await invoke("approve",{...approval,siteId:otherSite},"POST",checker)).error,"FORBIDDEN");
   assert.equal((await invoke("approve",approval,"POST",maker)).error,"INTERNAL_SERVER_ERROR");
   const replay=await invoke("approve",approval,"POST",checker);
   assert.equal(replay.status,200,kind+" approve HTTP");assert.equal(replay.data?.operationId,operationId);
   assert.equal(replay.data?.status,expected);assert.equal(replay.data?.replayed,true);
   assert.equal(replay.data?.accountingCertification,"NOT_CERTIFIED");assert.equal(replay.data?.executionAuthorized,false);
   console.log("PR359_CBA_RESTORED_TRPC_CORRECTION_REPLAY_PASS family="+kind);
  }
  console.log("PR359_CBA_RESTORED_TRPC_DEVICE_SCOPE_PASS; real adapter and database; synthetic authentication context");
 }finally{
  if(appServer?.listening)await close(appServer);
  if(proxy.listening)await close(proxy);
 }
}
main().catch(e=>{console.error("CB_A_RESTORED_TRPC_FAILED",e instanceof Error?e.message:"unknown");process.exitCode=1;});
