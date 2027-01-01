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
import { createSubscriberDepositSubmitGuard } from "../client/src/lib/subscriber-deposit-submit-guard";
import { powerhubRouter } from "../server/powerhub";
import { verifyFirstCompanyInventoryFlow } from "./pr359-cba-first-company-inventory-flow";
import { verifyFirstCompanyMaintenanceFlow } from "./pr359-cba-first-company-maintenance-flow";
import { verifyFirstCompanyBillingFlow } from "./pr359-cba-first-company-billing-flow";
import { verifyFirstCompanyExpensesFlow } from "./pr359-cba-first-company-expenses-flow";
import { verifyFirstCompanyHrFlow } from "./pr359-cba-first-company-hr-flow";
import { verifyFirstCompanyPaymentDocumentationFlow } from "./pr359-cba-first-company-payment-documentation-flow.mjs";
import superjson from "superjson";
import { powerhubStaffSuspensionRuntimeRouter } from "../server/powerhub-staff-suspension-runtime";
import { protectedProcedure, router } from "../server/_core/trpc";
import { requireSupabaseSiteRole, resolveSupabaseOfflineReadingEntitlement } from "../server/powerhub-supabase";
import { runQuickDepositIntent } from "../server/quick-security-deposit-intent-service";
import { readQuickDepositReceiptStatus } from "../server/quick-security-deposit-status-service";
import { authenticateSupabaseRequestForCandidate } from "../server/_core/supabase-auth";
import { createPinnedReceiptStatusTransport } from "../server/quick-security-deposit-status-pinned-candidate";
import { HttpError } from "../shared/_core/errors";
import { chooseQuickDepositWriter, runSelectedQuickDepositWriter } from "../server/quick-security-deposit-writer-admission";
import { TRPCError } from "@trpc/server";
import { z } from "zod";
import { supabaseAdmin } from "../server/supabase-admin";
import type { SupabaseProfileUser } from "../server/supabase-profile";
import { createHash, createHmac, randomBytes, randomUUID } from "node:crypto";
import { spawn, execFile } from "node:child_process";
import { readFileSync } from "node:fs";
import { promisify } from "node:util";
import { decodeJwt, exportJWK, generateKeyPair } from "jose";
import { signOfflineReadingGrant } from "../server/offline-reading-grant";
import { signOfflineReadingRoster } from "../shared/offline-reading-roster";
import type { OfflineReadingRoster } from "../shared/offline-reading-roster";
import { offlineFieldReviewDraft } from "../server/offline-field-review-reconnect-candidate";
import { type OfflineReadingBinding, verifyOfflineReadingGrant } from "../shared/offline-reading-grant";
import { once } from "node:events";
import {writeFile} from "node:fs/promises";
import {join,resolve} from "node:path";
import { registerMobileApi, resolveMobileReadingCycle } from "../server/mobile-api";
import { previewWhatsAppInvoice } from "./pr359-cba-whatsapp-template-preview.mjs";
import { proveMobileHttp } from "./pr359-cba-mobile-http";
import { createContext } from "../server/_core/context";
import { appRouter } from "../server/routers";
import { healthHandler } from "../server/_core/health";
import { receiveWhatsAppWebhook, verifyWhatsAppWebhook } from "../server/messaging-webhooks";
import { httpRateLimitMiddleware } from "../server/http-rate-limit";
import { encryptTenantCredential, hashWebhookVerifyToken } from "../server/tenant-crypto";

async function proveRestoredWhatsApp(origin:string, own:number){
 const db=supabaseAdmin();
 const peer=await db.from("tenants").select("id").eq("slug","cba-a2-vis-fixture").single();
 const other=Number(peer.data?.id);
 assert.ok(!peer.error && Number.isSafeInteger(other) && other>0 && own!==other);
 const token=randomUUID(), providerRef=randomUUID(), appSecret=randomBytes(32).toString("hex");
 const retiredToken=randomUUID(), retiredAppSecret=randomBytes(32).toString("hex");
 const sender="10000001", retiredSender="10000002";
 const credentials=encryptTenantCredential(JSON.stringify({accessToken:"fixture-not-a-provider-token",appSecret}));
 const retiredCredentials=encryptTenantCredential(JSON.stringify({accessToken:"fixture-not-a-provider-token",appSecret:retiredAppSecret}));
 const cfg=await db.from("tenant_messaging_configurations").insert({
  tenant_id:own,channel:"whatsapp",provider:"meta_whatsapp_cloud",is_active:true,auto_send_after_approval:false,phone_number_id:retiredSender,
  credential_ciphertext:retiredCredentials.ciphertext,credential_iv:retiredCredentials.iv,webhook_verify_token_hash:hashWebhookVerifyToken(retiredToken),
 }).select("id").single();
 assert.ok(!cfg.error && cfg.data?.id,"fixture WhatsApp configuration insert");
 try {
  const inserted=await db.from("notification_messages").insert([
   {tenant_id:own,channel:"whatsapp"},{tenant_id:own,channel:"sms"},{tenant_id:other,channel:"whatsapp"},
  ].map(row=>({...row,event_type:"manual",recipient:"fixture-only",status:"submitted",provider_message_id:providerRef})))
   .select("id,tenant_id,channel,status");
  assert.ok(!inserted.error && inserted.data?.length===3,"fixture WhatsApp status rows insert");
  const ids=inserted.data.map(row=>row.id);
  const matching=inserted.data.find(row=>Number(row.tenant_id)===own && row.channel==="whatsapp");
  assert.ok(matching);
  const url=new URL("/api/webhooks/whatsapp/"+own,origin);
  const verifyUrl=new URL(url);
  verifyUrl.search=new URLSearchParams({"hub.mode":"subscribe","hub.verify_token":token,"hub.challenge":"restored-fixture"}).toString();
  const retiredVerifyUrl=new URL(verifyUrl);
  retiredVerifyUrl.searchParams.set("hub.verify_token",retiredToken);
  const oldWasActive=await fetch(retiredVerifyUrl,{signal:AbortSignal.timeout(10000)});
  assert.equal(oldWasActive.status,200);
  assert.equal(await oldWasActive.text(),"restored-fixture");
  const retiredStatus={id:providerRef,status:"delivered"};
  const retiredChange={value:{metadata:{phone_number_id:retiredSender},statuses:[retiredStatus]}};
  const retiredBody=JSON.stringify({entry:[{changes:[retiredChange]}]});
  const retiredSignature="sha256="+createHmac("sha256",retiredAppSecret).update(retiredBody).digest("hex");
  const rotated=await db.from("tenant_messaging_configurations").update({
   credential_ciphertext:credentials.ciphertext,credential_iv:credentials.iv,webhook_verify_token_hash:hashWebhookVerifyToken(token),phone_number_id:sender,
  }).eq("id",cfg.data.id).eq("tenant_id",own).eq("channel","whatsapp").select("id").single();
  assert.ok(!rotated.error && rotated.data?.id===cfg.data.id,"fixture-only credential rotation");
  const oldGet=await fetch(retiredVerifyUrl,{signal:AbortSignal.timeout(10000)});
  assert.equal(oldGet.status,403,"retired verification token must fail");
  const oldPost=await fetch(url,{method:"POST",signal:AbortSignal.timeout(10000),body:retiredBody,
   headers:{"content-type":"application/json","x-hub-signature-256":retiredSignature}});
  assert.equal(oldPost.status,403,"retired delivery signature must fail");
  const unchanged=await db.from("notification_messages").select("id,status").in("id",ids);
  assert.ok(!unchanged.error && unchanged.data?.length===3,"fixture statuses after retired callbacks");
  for(const row of unchanged.data) assert.equal(row.status,"submitted");
  // The current app HMAC alone must not authenticate a different sender.
  // Include missing metadata and a valid+wrong mixed batch to prove that no
  // status mutation starts before all status-bearing changes are checked.
  const exactChange={value:{metadata:{phone_number_id:sender},statuses:[retiredStatus]}};
  const wrongChange={value:{metadata:{phone_number_id:retiredSender},statuses:[retiredStatus]}};
  const missingChange={value:{statuses:[retiredStatus]}};
  for(const changes of [[wrongChange],[missingChange],[exactChange,wrongChange]]){
   const body=JSON.stringify({entry:[{changes}]});
   const denied=await fetch(url,{method:"POST",signal:AbortSignal.timeout(10000),body,
    headers:{"content-type":"application/json","x-hub-signature-256":"sha256="+createHmac("sha256",appSecret).update(body).digest("hex")}});
   assert.equal(denied.status,403,"wrong, missing or mixed sender denied even with current app HMAC");
   const rows=await db.from("notification_messages").select("id,status").in("id",ids);
   assert.ok(!rows.error && rows.data?.length===3,"fixture statuses after sender denial");
   for(const row of rows.data) assert.equal(row.status,"submitted");
  }
  const verify=await fetch(verifyUrl,{signal:AbortSignal.timeout(10000)});
  assert.equal(verify.status,200,"restored WhatsApp GET");
  assert.equal(await verify.text(),"restored-fixture");
  const sequence=[
   ["delivered","delivered"],["delivered","delivered"],
   ["failed","delivered"],["read","read"],["sent","read"],["delivered","read"],
   ["provider_unknown","read"],["failed","read"],
  ] as const;
  for(const [incoming,expected] of sequence){
   const body=JSON.stringify({entry:[{changes:[{value:{metadata:{phone_number_id:sender},statuses:[{id:providerRef,status:incoming}]}}]}]});
   const response=await fetch(url,{method:"POST",signal:AbortSignal.timeout(10000),body,
    headers:{"content-type":"application/json","x-hub-signature-256":"sha256="+createHmac("sha256",appSecret).update(body).digest("hex")}});
   assert.equal(response.status,200,"restored WhatsApp POST / repeat");
   assert.deepEqual(await response.json(),{received:true});
   const rows=await db.from("notification_messages").select("id,status").in("id",ids);
   assert.ok(!rows.error && rows.data?.length===3,"restored WhatsApp rows after POST");
   for(const row of rows.data) assert.equal(row.status,row.id===matching.id?expected:"submitted");
  }
 } finally {
  const removedRows=await db.from("notification_messages").delete().eq("provider_message_id",providerRef).in("tenant_id",[own,other]);
  const removedCfg=await db.from("tenant_messaging_configurations").delete().eq("id",cfg.data.id).eq("tenant_id",own);
  assert.ok(!removedRows.error && !removedCfg.error,"fixture-only cleanup");
 }
 console.log("PR359_CBA_RESTORED_WHATSAPP_LOOPBACK_PASS exact_replay=true no_real_provider=true external_subscription_verified=false");
 console.log("PR359_CBA_RESTORED_WHATSAPP_STATUS_ORDER_PASS stale_callbacks_ignored=true read_preserved=true tenant_channel_scope_preserved=true no_real_provider=true");
 console.log("PR359_CBA_RESTORED_WHATSAPP_CREDENTIAL_ROTATION_PASS old_post_denied=true old_get_denied=true new_credential_accepted=true statuses_untouched_on_denial=true external_subscription_verified=false");
 console.log("PR359_CBA_RESTORED_WHATSAPP_CONFIGURED_SENDER_FENCE_PASS same_app_hmac_wrong_sender_denied=true missing_sender_denied=true mixed_batch_untouched=true exact_current_sender_accepted=true provider_custody_verified=false external_subscription_verified=false");
}


async function main(){
 assert.equal(process.env.GITHUB_ACTIONS,"true");
 assert.equal(process.env.GITHUB_REF,"refs/heads/test/cba-runtime-integration-20261207");
 assert.equal(process.env.LOCAL_PROJECT,process.env.RUNNER_TEMP+"/pr359-cba-independent-restore");
 assert.ok(!process.env.VERCEL&&!process.env.VERCEL_ENV);
 const dbId=process.env.CBA_OFFLINE_PROOF_DB_ID??"";
 assert.match(dbId,/^[0-9a-f]{64}$/);
 assert.equal(dbId.length,64);
 const keys=await generateKeyPair("ES256",{extractable:true});
 let offlineBrowserGrant:{token:string;binding:OfflineReadingBinding;expiresAt:number;roster:OfflineReadingRoster}|undefined;
 const cloneSql=async(statement:string,{rollback=false}:{rollback?:boolean}={})=>{
  const {stdout}=await promisify(execFile)("docker",["--host","unix:///var/run/docker.sock","exec",dbId,
   "psql","-X","-w","-h","/var/run/postgresql","-U","postgres","-d","pr359_runtime_integration_test",
   "-qAt","-v","ON_ERROR_STOP=1","-v","VERBOSITY=verbose","-c",
   "BEGIN; SET LOCAL statement_timeout='5s'; DO $guard$ BEGIN IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres' OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery() THEN RAISE EXCEPTION 'CB_A_OFFLINE_FENCE_DISPOSABLE_ONLY'; END IF; END $guard$; "+statement+(rollback?"; ROLLBACK;":"; COMMIT;")],
   {timeout:10000,maxBuffer:4096}).catch(error=>{
    const state=typeof error?.stderr==="string"?/ERROR:\s+([0-9A-Z]{5}):/.exec(error.stderr)?.[1]:null;
    console.error("PR359_CBA_OFFLINE_CLONE_SQL_FAILURE sqlstate="+(state??"unavailable")+" output_limit="+(error?.code==="ERR_CHILD_PROCESS_STDIO_MAXBUFFER"));
    throw new Error("Disposable clone SQL did not commit");
   });
  return stdout.trim();
 };
 const strictUuid=(value:string)=>value.length===36&&/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(value);
 const offlineClockSeconds=()=>Math.floor(Date.now()/1000);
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
 const authUpstream=new URL(process.env.CBA_LOCAL_AUTH_URL??"");
 assert.equal(authUpstream.protocol,"http:");assert.equal(authUpstream.hostname,"127.0.0.1");
 assert.equal(authUpstream.pathname,"/");assert.ok(authUpstream.port&&!authUpstream.username&&!authUpstream.password&&!authUpstream.search&&!authUpstream.hash);
 const publicAuthKey=process.env.CBA_LOCAL_AUTH_PUBLIC_KEY;
 assert.ok(publicAuthKey&&publicAuthKey.length>20);
 const key=process.env.CBA_TRPC_LOCAL_JWT;
 assert.ok(key&&key.split(".").length===3);
 const authAdminKey=process.env.CBA_LOCAL_AUTH_ADMIN_KEY;
 assert.ok(authAdminKey&&authAdminKey!==publicAuthKey&&authAdminKey!==key);
 const provisioningEmail="cba-trpc-provision-owner@example.invalid";
 const provisioningOp=randomUUID();
 const provisioningPassword=randomBytes(36).toString("base64url");
 const replacementPassword=randomBytes(36).toString("base64url");
 let fixtureAuthCalls=0, fixturePasswordChanges=0, provisionedSubject:string|undefined;
 const listen=async(server:Server)=>{
  await new Promise<void>((resolve,reject)=>{server.once("error",reject);server.listen(0,"127.0.0.1",resolve);});
  return "http://127.0.0.1:"+ (server.address() as AddressInfo).port;
 };
 const close=async(server:Server)=>{server.closeAllConnections();await new Promise<void>((resolve,reject)=>server.close(e=>e?reject(e):resolve()));};
 // Supabase JS adds /rest/v1; the standalone PostgREST gateway uses /.
 const proxy=createServer((req,res)=>{
  const parsed=new URL(req.url??"/","http://127.0.0.1");
  // Permit only the exact disposable owner fixture, from the in-process
  // service client. Mirror the real local Auth subject for clone FK checks.
  if(req.method==="POST"&&parsed.pathname==="/auth/v1/admin/users"&&!parsed.search){
   if(req.headers.authorization!=="Bearer "+key||req.headers.apikey!==key){
    res.writeHead(403).end();return;
   }
   void (async()=>{
    let data="", bytes=0;
    for await(const chunk of req){
     bytes+=chunk.length;
     if(bytes>8192){res.writeHead(413).end();return;}
     data+=chunk.toString("utf8");
    }
    const user=JSON.parse(data);
    if(fixtureAuthCalls!==0||user.email!==provisioningEmail||user.password!==provisioningPassword
       ||user.email_confirm!==true||user.app_metadata?.powerhub_owner_provisioning_operation_id!==provisioningOp){
     res.writeHead(403).end();return;
    }
    fixtureAuthCalls++;
    const response=await fetch(new URL("/auth/v1/admin/users",authUpstream),{
     method:"POST",redirect:"error",signal:AbortSignal.timeout(10000),
     headers:{"content-type":"application/json",apikey:authAdminKey,authorization:"Bearer "+authAdminKey},
     body:data,
    });
    if(!response.ok){res.writeHead(502).end();return;}
    const identity=await response.json();
    if(identity.email!==provisioningEmail||typeof identity.id!=="string"||!strictUuid(identity.id)){
     res.writeHead(502).end();return;
    }
    await cloneSql(`INSERT INTO auth.users(id,email,aud,role) VALUES
      ('${identity.id}','${provisioningEmail}','authenticated','authenticated')`);
    provisionedSubject=identity.id;
    res.writeHead(response.status,{"content-type":"application/json"}).end(JSON.stringify(identity));
   })().catch(()=>{if(!res.headersSent)res.writeHead(502);res.end();});
   return;
  }
  // Only the just-created fixture subject can exercise the application
  // password handoff. No other admin update is proxied.
  if(req.method==="PUT"&&provisionedSubject&&parsed.pathname==="/auth/v1/admin/users/"+provisionedSubject&&!parsed.search){
   if(req.headers.authorization!=="Bearer "+key||req.headers.apikey!==key){
    res.writeHead(403).end();return;
   }
   void (async()=>{
    let data="", bytes=0;
    for await(const chunk of req){
     bytes+=chunk.length;
     if(bytes>1024){res.writeHead(413).end();return;}
     data+=chunk.toString("utf8");
    }
    const update=JSON.parse(data);
    if(fixturePasswordChanges!==0||Object.keys(update).length!==1||update.password!==replacementPassword){
     res.writeHead(403).end();return;
    }
    fixturePasswordChanges++;
    const response=await fetch(new URL(parsed.pathname,authUpstream),{
     method:"PUT",redirect:"error",signal:AbortSignal.timeout(10000),
     headers:{"content-type":"application/json",apikey:authAdminKey,authorization:"Bearer "+authAdminKey},
     body:data,
    });
    if(!response.ok){res.writeHead(502).end();return;}
    const updatedIdentity=await response.json();
    if(updatedIdentity.id!==provisionedSubject||updatedIdentity.email!==provisioningEmail){
     res.writeHead(502).end();return;
    }
    res.writeHead(response.status,{"content-type":"application/json"}).end(JSON.stringify(updatedIdentity));
   })().catch(()=>{if(!res.headersSent)res.writeHead(502);res.end();});
   return;
  }
  const restPath=parsed.pathname.startsWith("/rest/v1/");
  const authPath=(req.method==="POST"&&parsed.pathname==="/auth/v1/token"&&
   ["password","refresh_token"].includes(parsed.searchParams.get("grant_type")??""))
   ||(req.method==="GET"&&["/auth/v1/user","/auth/v1/.well-known/jwks.json"].includes(parsed.pathname));
  if(!restPath&&!authPath){res.writeHead(404).end();return;}
  const target=new URL(authPath?authUpstream:upstream);
  target.pathname=authPath?parsed.pathname:parsed.pathname.slice("/rest/v1".length);target.search=parsed.search;
  const call=request(target,{method:req.method,headers:{...req.headers,host:target.host}},r=>{
   res.writeHead(r.statusCode??502,r.headers);r.pipe(res);
  });
  call.on("error",()=>{if(!res.headersSent)res.writeHead(502);res.end();});
  req.pipe(call);
 });
 let appServer:Server|undefined;
 try{
  process.env.SUPABASE_URL=await listen(proxy);
  process.env.VITE_SUPABASE_URL=process.env.SUPABASE_URL;
  process.env.VITE_SUPABASE_PUBLISHABLE_KEY=publicAuthKey;
  process.env.SUPABASE_SERVICE_ROLE_KEY=key;
  process.env.NODE_ENV="test";
  process.env.POWERHUB_CBA_LOCAL_DEPOSIT_CORRECTIONS="1";
  process.env.POWERHUB_CBA_LOCAL_OFFLINE_READINGS="1";
  process.env.POWERHUB_CBA_OFFLINE_PRIVATE_JWK=JSON.stringify(await exportJWK(keys.privateKey));
  process.env.POWERHUB_CBA_OFFLINE_PUBLIC_JWK=JSON.stringify(await exportJWK(keys.publicKey));
  const {data,error}=await supabaseAdmin().from("users").select("id,auth_user_id,email,role,account_status,platform_role").in("id",[maker,checker]);
  assert.ok(!error&&data?.length===2,"fixture users not resolved");
  const a2Email="cba-a2-vis@example.invalid";
  const {data:a2Actor,error:a2Error}=await supabaseAdmin().from("users")
   .select("id,auth_user_id,email,role,account_status,platform_role").eq("email",a2Email).single();
  assert.ok(!a2Error&&a2Actor,"positive report fixture user not resolved");
  assert.ok(![maker,checker].includes(Number(a2Actor.id)));
  const profiles=new Map<number,SupabaseProfileUser>();
  for(const row of [...data!,a2Actor]){
   assert.equal(row.role,"user");assert.equal(row.account_status,"active");assert.equal(row.platform_role,null);
   assert.equal(row.email,Number(row.id)===maker?"cba-correction-race-maker@example.invalid":Number(row.id)===checker?"cba-correction-race-checker@example.invalid":a2Email);
   const now=new Date();
   profiles.set(Number(row.id),{id:Number(row.id),openId:row.auth_user_id,name:null,email:row.email,loginMethod:null,role:"user",platformRole:null,accountStatus:"active",mustChangePassword:false,temporaryPasswordIssuedAt:null,createdAt:now,updatedAt:now,lastSignedIn:now});
  }
  let recoveryTransport:Parameters<typeof runQuickDepositIntent>[4]=async()=>{throw new Error("Disposable recovery fixture unavailable");};
  const recoveryAccess=(actor:number,site:number)=>
   requireSupabaseSiteRole(actor,site,["owner","manager","accountant"],"collectPayments");
  const recoverySite=z.number().int().positive();
  let statusTransport:Parameters<typeof readQuickDepositReceiptStatus>[4]=async()=>{throw new Error("Disposable status fixture unavailable");};
  const quickRecoveryProof=router({
   receiptStatus:protectedProcedure.input(z.object({siteId:recoverySite,operationId:z.string().uuid(),expectedAuthUserId:z.string().uuid()}).strict()).query(async({ctx,input})=>{
    if(input.expectedAuthUserId!==ctx.user.openId)throw new TRPCError({code:"CONFLICT",message:"Receipt status belongs to a different authenticated identity"});
    return readQuickDepositReceiptStatus(ctx.user.id,input.siteId,input.operationId,recoveryAccess,statusTransport);
   }),
   enroll:protectedProcedure.input(z.object({siteId:recoverySite,operationId:z.string().uuid(),input:z.object({
    subscriberId:recoverySite,accountId:recoverySite,amount:z.number().positive().max(100000000),
    method:z.enum(["cash","jawwal_pay","palpay","bank_of_palestine","wallet","bank_transfer","card"]),
    reference:z.string().max(120).optional(),
   }).strict()}).strict()).mutation(async({ctx,input})=>
    runQuickDepositIntent(ctx.user.id,input.siteId,{action:"enroll",operationId:input.operationId,input:input.input},recoveryAccess,recoveryTransport)),
   submit:protectedProcedure.input(z.object({siteId:recoverySite,operationId:z.string().uuid()}).strict()).mutation(async({ctx,input})=>
    runQuickDepositIntent(ctx.user.id,input.siteId,{action:"submit",operationId:input.operationId},recoveryAccess,recoveryTransport)),
   cancel:protectedProcedure.input(z.object({siteId:recoverySite,operationId:z.string().uuid()}).strict()).mutation(async({ctx,input})=>
    runQuickDepositIntent(ctx.user.id,input.siteId,{action:"cancel",operationId:input.operationId},recoveryAccess,recoveryTransport)),
   pending:protectedProcedure.input(z.object({siteId:recoverySite}).strict()).query(async({ctx,input})=>
    runQuickDepositIntent(ctx.user.id,input.siteId,{action:"pending"},recoveryAccess,recoveryTransport)),
   acknowledge:protectedProcedure.input(z.object({siteId:recoverySite,operationId:z.string().uuid()}).strict()).mutation(async({ctx,input})=>
    runQuickDepositIntent(ctx.user.id,input.siteId,{action:"ack",operationId:input.operationId},recoveryAccess,recoveryTransport)),
  });
  const app=express();
  // Dedicated ephemeral signing secret; never reuse the hosted JWT secret.
  process.env.JWT_SECRET=randomBytes(48).toString("hex");
  app.use("/api/mobile/v1",express.json({limit:"1mb"}));
  registerMobileApi(app);
  app.get("/api/health",healthHandler);
  const webhookPath="/api/webhooks/whatsapp/:tenantId";
  app.use(webhookPath,express.json({limit:"256kb",verify:(req,_res,buffer)=>{
   (req as typeof req & {rawBody?:Buffer}).rawBody=buffer;
  }}));
  app.get(webhookPath,httpRateLimitMiddleware({scope:"whatsapp-webhook-verify-ip",windowSeconds:300,maxAttempts:30}),verifyWhatsAppWebhook);
  app.post(webhookPath,httpRateLimitMiddleware({scope:"whatsapp-webhook-delivery-ip",windowSeconds:300,maxAttempts:300}),receiveWhatsAppWebhook);
  app.use("/api/trpc",createExpressMiddleware({router:appRouter,createContext}));

  // Read-only offline eligibility probe for the disposable harness.
  // Grant issuance and reconnect below use the actual application router.
  app.use("/cba-offline-proof",createExpressMiddleware({
   createContext,
   router:router({eligibility:protectedProcedure.input(z.object({siteId:z.number().int().positive()}).strict()).query(async({ctx,input})=>{
    const entitlement=await resolveSupabaseOfflineReadingEntitlement(ctx.user.id,input.siteId);
    const {cycle,error}=await resolveMobileReadingCycle(entitlement.tenantId,entitlement.siteId,new Date());
    if(error||!cycle)throw new TRPCError({code:"PRECONDITION_FAILED",message:"Disposable canonical cycle unavailable"});
    return {entitlement,cycle,issueEnabled:false};
   })}),
  }));
  // Local native GoTrue/DB transport witness. The canonical hosted origin
  // binder is independently tested; never pretend a loopback URL is a project.
  const pinnedReceiptContexts=new WeakMap<object,Awaited<ReturnType<typeof authenticateSupabaseRequestForCandidate>>>();
  app.use("/cba-pinned-receipt-proof",createExpressMiddleware({
   createContext:async({req,res})=>{
    try{
     const pinned=await authenticateSupabaseRequestForCandidate(req);
     pinnedReceiptContexts.set(req,pinned);
     return {req,res,user:pinned.user};
    }catch(error){
     const rejected=error instanceof HttpError && (error.statusCode===401||error.statusCode===403);
     return {req,res,user:null,authError:rejected?null:error instanceof Error?error:new Error("Candidate authentication failed")};
    }
   },
   router:router({receiptStatus:protectedProcedure.input(z.object({siteId:recoverySite,operationId:z.string().uuid(),expectedAuthUserId:z.string().uuid()}).strict()).query(async({ctx,input})=>{
    const pinned=pinnedReceiptContexts.get(ctx.req);
    if(!pinned||pinned.user.openId!==input.expectedAuthUserId||!pinned.isCurrent())return {state:"unresolved"};
    const transport=createPinnedReceiptStatusTransport(pinned);
    const result=await readQuickDepositReceiptStatus(ctx.user.id,input.siteId,input.operationId,transport.access,transport.rpc);
    return pinned.isCurrent()?result:{state:"unresolved"};
   })}),
  }));
  app.use("/trpc",createExpressMiddleware({
   router:router({...financialDepositCorrectionCandidateRouter._def.record,reports:powerhubRouter._def.record.reports,settlements:powerhubRouter._def.record.settlements,invoices:powerhubRouter._def.record.invoices,quickSecurityDeposits:powerhubRouter._def.record.quickSecurityDeposits,subscribers:powerhubRouter._def.record.subscribers,staff:powerhubStaffSuspensionRuntimeRouter,quickRecoveryProof}),
   createContext:({req,res})=>({req,res,user:profiles.get(Number(req.headers["x-cba-fixture-user"]))??null}),
  }));
  appServer=createServer(app);
  const origin=await listen(appServer);
  await cloneSql("SELECT 1"); // Recheck disposable clone and disabled scheduler before fixture writes.
  await proveRestoredWhatsApp(origin,tenant);
  const device=randomUUID();
  async function invoke(procedure:string,input:unknown,mode:"GET"|"POST",actor?:number,deviceId=device){
   const headers:Record<string,string>={"content-type":"application/json","x-powerhub-device-id":deviceId};
   if(actor!==undefined)headers["x-cba-fixture-user"]=String(actor);
   const payload=JSON.stringify({json:input});
   const response=await fetch(origin+"/trpc/"+procedure+(mode==="GET"?"?input="+encodeURIComponent(payload):""),{method:mode,headers,body:mode==="POST"?payload:undefined,signal:AbortSignal.timeout(15000)});
   const body=await response.json();
   return {status:response.status,data:body.result?.data?.json,error:body.error?.json?.data?.code,errorMessage:body.error?.json?.message};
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
  // Fresh writes through the protected router, not pre-created SQL requests.
  const sourceIds=(process.env.CBA_TRPC_FRESH_SOURCES??"").split("|").map(Number);
  assert.equal(sourceIds.length,3);assert.ok(sourceIds.every(n=>Number.isSafeInteger(n)&&n>0));
  const fresh=await Promise.all(([[0,"receipt","compensated",41],[1,"refund","recovered",42],[2,"application","corrected",43]] as const).map(async ([index,kind,expected,amount])=>{
   const operationId=randomUUID(),sourceId=sourceIds[index];
   const identity={siteId:site,kind,operationId};
   const input={...identity,sourceId,reason:"Independent fresh HTTP correction acceptance",...(kind==="application"?{}:{reference:"CB-A-HTTP-FRESH-"+kind+"-"+operationId})};
   const pending=await invoke("request",input,"POST",maker);
   assert.equal(pending.status,200,kind+" fresh request");assert.equal(pending.data?.status,"pending_review");
   assert.equal(pending.data?.replayed,false);assert.equal(pending.data?.operationId,operationId);
   const repeat=await invoke("request",input,"POST",maker);
   assert.equal(repeat.data?.status,"pending_review");assert.equal(repeat.data?.replayed,true);
   const changed=await invoke("request",{...input,reason:"Changed original correction intent"}, "POST",maker);
   assert.equal(changed.error,"INTERNAL_SERVER_ERROR",kind+" rejects changed request");
   const own=await invoke("review",identity,"GET",maker);
   const independent=await invoke("review",identity,"GET",checker);
   assert.equal(own.data?.canApprove,false);assert.equal(independent.data?.canApprove,true);
   assert.equal(independent.data?.amount,amount);assert.equal(independent.data?.sourceId,sourceId);
   if(kind==="application"){
    const preview=await invoke("previewApplication",{siteId:site,operationId},"GET",checker);
    assert.equal(preview.status,200,"fresh application preview");
    assert.equal(preview.data?.amount,43);assert.equal(preview.data?.receivableBefore,37);
    assert.equal(preview.data?.receivableAfter,80);assert.equal(preview.data?.cashDelta,0);
   }
   const approval={...identity,confirmIndependentReview:true};
   assert.equal((await invoke("approve",approval,"POST",maker)).error,"INTERNAL_SERVER_ERROR");
   assert.ok(Number.isSafeInteger(independent.data?.originalGLId)&&independent.data.originalGLId>0);
   return {kind,expected,identity,approval,operationId,originalSourceId:sourceId,
    originalGLId:Number(independent.data.originalGLId),reason:input.reason,
    reference:kind==="application"?null:"CB-A-HTTP-FRESH-"+kind+"-"+operationId};
  }));
  const now=Date.now();
  const day=86_400_000;
  // Capture a valid submitted settlement, then commit the correction batch
  // against its sources. The existing submission must never be approved.
  const settlementDates={
   periodStart:new Date(now-62*day).toISOString(),
   periodEnd:new Date(now+day).toISOString(),
  };
  const settlementScope={siteId:site,...settlementDates};
  const priorDraft=await invoke("settlements.create",{...settlementScope,notes:"Disposable pre-correction snapshot"},"POST",maker);
  assert.equal(priorDraft.status,200,"pre-correction draft: "+priorDraft.errorMessage);
  const priorSettlementId=priorDraft.data?.id;
  assert.ok(Number.isSafeInteger(priorSettlementId)&&priorSettlementId>0);
  const priorScope={siteId:site,settlementId:priorSettlementId};
  assert.equal((await invoke("settlements.setStatus",{...priorScope,status:"submitted"},"POST",maker)).status,200);
  const beforeCorrections=await invoke("settlements.list",{siteId:site},"GET",checker);
  assert.equal(beforeCorrections.status,200);
  assert.equal(beforeCorrections.data?.length,1);
  const [priorSnapshot]=beforeCorrections.data;
  assert.deepEqual([priorSnapshot.id,priorSnapshot.status,priorSnapshot.approvedByUserId],[priorSettlementId,"submitted",null]);
  // Different correction families contend on the same period and GL-site
  // gates. Launch all first approvals and exact retries together; the
  // restored database must serialize them without deadlock or double posting.
  const postingResults=await Promise.all(fresh.map(async ({kind,expected,identity,approval,operationId,originalSourceId,originalGLId,reason,reference})=>{
   const results=await Promise.all([invoke("approve",approval,"POST",checker),invoke("approve",approval,"POST",checker)]);
   for(const result of results){
    assert.equal(result.status,200,kind+" concurrent approval");
    assert.equal(result.data?.operationId,operationId);
    assert.equal(result.data?.status,expected);
    assert.equal(result.data?.accountingCertification,"NOT_CERTIFIED");
   }
   assert.deepEqual(results.map(result=>result.data?.replayed).sort(),[false,true],kind+" exactly one original approval");
   const applied=results.find(result=>result.data?.replayed===false)!;
   assert.equal(applied.status,200,kind+" fresh approval");assert.equal(applied.data?.status,expected);
   assert.equal(applied.data?.replayed,false);assert.equal(applied.data?.accountingCertification,"NOT_CERTIFIED");
   const again=await invoke("approve",approval,"POST",checker);
   assert.equal(again.data?.status,expected);assert.equal(again.data?.replayed,true);
   const final=await invoke("review",identity,"GET",checker);
   assert.equal(final.data?.status,expected);assert.equal(final.data?.approvedBy,checker);
   assert.equal(final.data?.canApprove,false);
   console.log("PR359_CBA_RESTORED_TRPC_FRESH_LIFECYCLE_PASS family="+kind);
   const entryId=applied.data?.[kind==="receipt"?"refundGLEntryId":kind==="refund"?"recoveryGLEntryId":"glEntryId"];
   const sourceId=kind==="receipt"?applied.data?.refundPaymentId:kind==="refund"?applied.data?.recoveryPaymentId:sourceIds[2];
   assert.ok(Number.isSafeInteger(entryId)&&entryId>0&&Number.isSafeInteger(sourceId)&&sourceId>0);
   assert.equal(again.data?.[kind==="receipt"?"refundGLEntryId":kind==="refund"?"recoveryGLEntryId":"glEntryId"],entryId);
   return {kind,entryId,sourceId,operationId,originalSourceId,originalGLId,reason,reference};
  }));
  // Tie the immutable entries returned by real HTTP approvals to their exact
  // committed debit and credit, not just the site-level numeric reconciliation.
  const familySpec={
   receipt:{amount:41,debit:"2260",credit:"1010",type:"payment",policy:"subscriber-refundable-deposit-refund-candidate-v1"},
   refund:{amount:42,debit:"1020",credit:"2260",type:"payment",policy:"subscriber-refundable-deposit-receipt-candidate-v1"},
   application:{amount:43,debit:"1200",credit:"2260",type:"deposit_application_reversal",policy:"subscriber-refundable-deposit-application-reversal-candidate-v1"},
  } as const;
  assert.equal(new Set(postingResults.map(row=>row.entryId)).size,3);
  const correctionFamilyPostings=Object.fromEntries(await Promise.all(postingResults.map(async ({kind,entryId,sourceId,operationId})=>{
   const spec=familySpec[kind];
   const [entry,lines]=await Promise.all([
    supabaseAdmin().from("financial_gl_entries").select("source_type,source_id,source_revision,accounting_policy_version,reverses_entry_id")
     .eq("id",entryId).eq("tenant_id",tenant).eq("site_id",site).single(),
    supabaseAdmin().from("financial_gl_lines").select("account_code,side,amount")
     .eq("entry_id",entryId).eq("tenant_id",tenant).eq("site_id",site).order("side",{ascending:true}),
   ]);
   assert.ok(!entry.error&&entry.data,kind+" committed GL entry missing");
   assert.ok(!lines.error&&lines.data,kind+" committed GL lines missing");
   assert.deepEqual([entry.data.source_type,String(entry.data.source_id),entry.data.source_revision,entry.data.accounting_policy_version],
    [spec.type,String(sourceId),1,spec.policy]);
   assert.deepEqual(lines.data.map(line=>[line.account_code,line.side,Number(line.amount)]).sort((a,b)=>String(b[1]).localeCompare(String(a[1]))),
    [[spec.debit,"debit",spec.amount],[spec.credit,"credit",spec.amount]]);
   if(kind==="application"){
    const original=await supabaseAdmin().from("financial_gl_entries").select("id,source_type,source_id")
     .eq("id",entry.data.reverses_entry_id).eq("tenant_id",tenant).eq("site_id",site).single();
    assert.ok(!original.error&&original.data);
    assert.deepEqual([original.data.source_type,String(original.data.source_id)],["deposit_application",String(sourceId)]);
    const {data:lots,error:lotError}=await supabaseAdmin().from("financial_deposit_application_lot_restorations_cba")
     .select("amount,restoration_ledger_id").eq("tenant_id",tenant).eq("site_id",site).eq("correction_operation_id",operationId);
    assert.ok(!lotError&&lots?.length===1,"restored fixture lot must be unique after replay");
    const {data:restoration,error:restorationError}=await supabaseAdmin().from("subscriber_balance_ledger")
     .select("balance_type,entry_type,direction,amount,payment_id").eq("tenant_id",tenant).eq("site_id",site)
     .eq("id",lots[0].restoration_ledger_id).single();
    assert.ok(!restorationError&&restoration,"restored lot missing ledger linkage");
    assert.deepEqual([Number(lots[0].amount),restoration.balance_type,restoration.entry_type,
     restoration.direction,Number(restoration.amount),restoration.payment_id],[43,"security_deposit","reversal","credit",43,null]);
    return [kind,{amount:spec.amount,debit:spec.debit,credit:spec.credit,fundsEffect:0,restoredDepositLot:43}];
   }
   const {data:movement,error:movementError}=await supabaseAdmin().from("account_transactions")
    .select("account_id,transaction_type,amount").eq("tenant_id",tenant).eq("site_id",site).eq("related_payment_id",sourceId).single();
   assert.ok(!movementError&&movement,kind+" needs exactly one committed cash/wallet movement");
   const {data:account,error:accountError}=await supabaseAdmin().from("company_accounts")
    .select("account_type").eq("tenant_id",tenant).eq("id",movement.account_id).single();
   assert.ok(!accountError&&account,kind+" movement account not found");
   const receiptCorrection=kind==="receipt";
   assert.deepEqual([account.account_type,movement.transaction_type,Number(movement.amount)],
    [receiptCorrection?"cash":"jawwal_pay",receiptCorrection?"withdrawal":"deposit",spec.amount]);
   return [kind,{amount:spec.amount,debit:spec.debit,credit:spec.credit,
    fundsAccount:account.account_type,fundsEffect:receiptCorrection?-41:42}];
  })));
  // Verify the committed audit chain needed to review an individual
  // correction, not just final balances. Query each action on its original
  // entity, then require exactly one write across repeat/concurrent approvals.
  const correctionAuditFamilies=await Promise.all(postingResults.map(async ({kind,entryId,sourceId,operationId,originalSourceId,originalGLId,reason,reference})=>{
   const application=kind==="application";
   const action=kind==="receipt"?"deposit_receipt_compensated":kind==="refund"?"deposit_refund_recovered":"deposit_application_corrected";
   // The application contract audits the invoice (not the adjustment); bind
   // it to the committed lot and adjustment that produced the reversal.
   let entityId=originalSourceId;
   if(application){
    const {data:adjustment,error:adjustmentError}=await supabaseAdmin().from("financial_deposit_application_corrections_cba")
     .select("invoice_id,adjustment_id,original_gl_id").eq("tenant_id",tenant).eq("site_id",site).eq("operation_id",operationId).single();
    assert.ok(!adjustmentError&&adjustment,"application correction audit scope unavailable");
    assert.deepEqual([Number(adjustment.adjustment_id),Number(adjustment.original_gl_id)],[originalSourceId,originalGLId]);
    entityId=Number(adjustment.invoice_id);
    assert.ok(Number.isSafeInteger(entityId)&&entityId>0);
   }
   const {data:audits,error:auditError}=await supabaseAdmin().from("audit_logs")
    .select("user_id,before_data,after_data,metadata").eq("tenant_id",tenant).eq("site_id",site)
    .eq("entity_type",application?"invoice":"subscriber_balance").eq("entity_id",String(entityId)).eq("action",action);
   assert.ok(!auditError&&audits?.length===1,kind+" one scoped correction audit must survive replays");
   const [audit]=audits;
   assert.equal(Number(audit.user_id),checker);
   if(application){
    assert.deepEqual([audit.metadata?.operationId,Number(audit.metadata?.makerId),Number(audit.metadata?.originalAdjustmentId),audit.metadata?.reason],
     [operationId,maker,originalSourceId,reason]);
    assert.deepEqual([Number(audit.before_data?.balanceDue),Number(audit.after_data?.balanceDue),
     Number(audit.before_data?.creditAppliedAmount),Number(audit.after_data?.creditAppliedAmount)],[37,80,43,0]);
   }else{
    const cash=kind==="receipt", row=audit.after_data;
    assert.deepEqual([row?.operationId,Number(row?.makerId),Number(row?.checkerId),row?.reason,Number(row?.originalGLId),
     row?.[cash?"refundDocumentReference":"recoveryReference"],Number(row?.[cash?"refundPaymentId":"recoveryPaymentId"]),
     Number(row?.[cash?"refundGLId":"recoveryGLId"])],[operationId,maker,checker,reason,originalGLId,reference,sourceId,entryId]);
   }
   return kind;
  }));
  assert.deepEqual(correctionAuditFamilies.slice().sort(),["application","receipt","refund"]);
  console.log("PR359_CBA_RESTORED_TRPC_CORRECTION_AUDIT_CHAIN_PASS families=3 unique_after_replay=true maker_checker_bound=true original_source_bound=true no_certification=true");
  console.log("PR359_CBA_RESTORED_TRPC_CORRECTION_GL_POSTINGS_PASS receipt=41:2260/1010 refund=42:1020/2260 application=43:1200/2260 no_certification=true");
  console.log("PR359_CBA_RESTORED_TRPC_CORRECTION_SUBLEDGER_LINK_PASS cash=-41 wallet=42 noncash_lot=43 unique_after_replay=true");
  console.log("PR359_CBA_RESTORED_TRPC_MIXED_CORRECTION_CONCURRENCY_PASS families=3 requests=6; one original and one replay per family; no deadlock");
  const staleApproval=await invoke("settlements.setStatus",{...priorScope,status:"approved"},"POST",checker);
  assert.equal(staleApproval.error,"BAD_REQUEST");
  assert.match(staleApproval.errorMessage??"",/تغيرت القيود المالية منذ إعداد التسوية/);
  const afterCorrections=await invoke("settlements.list",{siteId:site},"GET",checker);
  assert.equal(afterCorrections.status,200);
  assert.deepEqual(afterCorrections.data,[priorSnapshot],"stale approval cannot touch the submission");
  const {data:staleAudits,error:staleAuditError}=await supabaseAdmin().from("audit_logs")
   .select("action,after_data").eq("tenant_id",tenant).eq("site_id",site)
   .eq("entity_type","financial_settlement").eq("entity_id",String(priorSettlementId)).order("id",{ascending:true});
  assert.ok(!staleAuditError&&staleAudits,"pre-correction audit not resolved");
  assert.deepEqual(staleAudits.map(x=>[x.action,x.after_data?.status]),[["create",undefined],["status_change","submitted"]]);
  console.log("PR359_CBA_RESTORED_TRPC_STALE_SETTLEMENT_AFTER_CORRECTIONS_PASS families=3 audit=2 approval_denied=true snapshot_unchanged=true");
  // Use the same protected report routes as the platform, after the writes
  // commit. The separate A2 tenant is a nonzero control: a broken query that
  // returned no rows for every tenant would otherwise appear to pass.
  const reportDates={
   startDate:new Date(now-62*day).toISOString().slice(0,10),
   endDate:new Date(now+day).toISOString().slice(0,10),
  };
  const amounts=(s:{collected:number;grossCollected:number;subscriberCreditCreated:number})=>[s.collected,s.grossCollected,s.subscriberCreditCreated];
  assert.equal((await invoke("reports.range",{siteId:site,...reportDates},"GET")).error,"UNAUTHORIZED");
  assert.equal((await invoke("reports.range",{siteId:otherSite,...reportDates},"GET",checker)).error,"FORBIDDEN");
  const [corrected,control]=await Promise.all([
   invoke("reports.range",{siteId:site,...reportDates},"GET",checker),
   invoke("reports.range",{siteId:otherSite,...reportDates},"GET",Number(a2Actor.id)),
  ]);
  assert.equal(corrected.status,200,"correction report: "+corrected.error);
  assert.deepEqual(amounts(corrected.data.summary),[0,0,0],"deposit corrections are not operating collections");
  assert.deepEqual(corrected.data.paymentDetails,[]);
  assert.deepEqual(corrected.data.collectors,[]);
  assert.equal(control.status,200,"positive report: "+control.error);
  assert.deepEqual(amounts(control.data.summary),[0,75,75],"unapplied receipts remain subscriber credit");
  assert.equal(control.data.paymentDetails.length,3);
  const receipts=control.data.paymentDetails.map((p:{paymentNo:string;grossAmount:number;invoiceAppliedAmount:number;subscriberCreditAmount:number})=>{
   assert.deepEqual([p.grossAmount,p.invoiceAppliedAmount,p.subscriberCreditAmount],[25,0,25]);
   return p.paymentNo;
  });
  assert.equal(new Set(receipts).size,3);
  assert.ok(receipts.includes("CBA-VIS-FIRST")&&receipts.includes("CBA-VIS-SECOND"));
  const month=new Date(now).toISOString().slice(0,7);
  const monthly=await invoke("reports.monthly",{siteId:site,billingPeriod:month},"GET",checker);
  assert.equal(monthly.status,200,"monthly correction report: "+monthly.error);
  assert.deepEqual(amounts(monthly.data.summary),[0,0,0]);
  assert.deepEqual(monthly.data.collectors,[]);
  console.log("PR359_CBA_RESTORED_TRPC_OPERATING_REPORT_PASS corrected_collections=0 control_gross=75 control_credit=75 control_receipts=3; range and monthly; cross-tenant denied");
  // Independently exercise the protected GL report that the finance UI uses,
  // not merely the direct SQL reconciliation or operating-collections view.
  // The candidate must surface numeric matches without approving the policy.
  const periodParts=new Intl.DateTimeFormat("en",{year:"numeric",month:"2-digit",timeZone:"Asia/Gaza"}).formatToParts(now);
  const businessPeriod=periodParts.find(p=>p.type==="year")!.value+"-"+periodParts.find(p=>p.type==="month")!.value;
  const glProcedure="reports.financialGLSubledgerReconciliation";
  const glScope={siteId:site,period:businessPeriod};
  assert.equal((await invoke(glProcedure,glScope,"GET")).error,"UNAUTHORIZED");
  assert.equal((await invoke(glProcedure,{...glScope,siteId:otherSite},"GET",checker)).error,"FORBIDDEN");
  assert.equal((await invoke(glProcedure,glScope,"GET",Number(a2Actor.id))).error,"FORBIDDEN");
  const glResult=await invoke(glProcedure,glScope,"GET",checker);
  assert.equal(glResult.status,200,"GL report: "+glResult.error);
  const gl=glResult.data;
  assert.deepEqual([gl.tenantId,gl.siteId,gl.period],[tenant,site,businessPeriod]);
  assert.deepEqual([gl.status,gl.accountingCertification,gl.isApproved,gl.isFinalBalanceSheet],
   ["BLOCKED_RECONCILIATION","NOT_CERTIFIED",false,false]);
  const deposit=gl.securityDepositAccounting;
  assert.deepEqual([deposit.status,deposit.policyApprovalStatus,deposit.accountingMappingApproved,deposit.candidateNumericallyMatched],
   ["MATCHED_NUMERICALLY_NOT_CERTIFIED","PENDING_ACCOUNTING_MAPPING_APPROVAL",false,true]);
  assert.deepEqual([deposit.ledgerNet,deposit.glLiabilityNet,deposit.liabilityDifference],[223,223,0]);
  for(const [code,expected] of [["1010",181],["1020",42],["1200",240]] as const){
   const matches=gl.checks.filter((row:{code:string})=>row.code===code);
   assert.equal(matches.length,1,"unique GL report line "+code);
   const [line]=matches;
   assert.deepEqual([line.glBalance,line.subledgerBalance,line.difference,line.status],
    [expected,expected,0,"MATCHED"],"GL versus subledger "+code);
  }
  console.log("PR359_CBA_RESTORED_TRPC_GL_REPORT_SCOPE_PASS cash=181 wallet=42 receivables=240 liability=223; approval_blocked cross_tenant_denied");
  const documentProcedure="reports.financialGLSubledgerDocumentAudit";
  assert.equal((await invoke(documentProcedure,glScope,"GET")).error,"UNAUTHORIZED");
  assert.equal((await invoke(documentProcedure,{...glScope,siteId:otherSite},"GET",checker)).error,"FORBIDDEN");
  assert.equal((await invoke(documentProcedure,glScope,"GET",Number(a2Actor.id))).error,"FORBIDDEN");
  const documentAudit=await invoke(documentProcedure,glScope,"GET",checker);
  assert.equal(documentAudit.status,200,"document-source audit over the restored scope: "+documentAudit.error);
  const document=documentAudit.data;
  assert.deepEqual([document.tenantId,document.siteId,document.period],[tenant,site,businessPeriod]);
  assert.deepEqual([document.accountingCertification,document.isApproved,document.isFinalBalanceSheet],
   ["NOT_CERTIFIED",false,false]);
  assert.deepEqual([document.aggregateStatus,document.aggregateUnresolvedCount],[gl.status,gl.unresolvedCount]);
  assert.equal(document.sourceCount,27,"all 18 payments, three invoices, three applications and three reversals");
  assert.equal(document.mismatchCount,0,"document accounting classifications must match");
  assert.equal(document.orphanGLEntryCount,0,"no orphan document journals");
  assert.equal(document.mismatchExamples.length,Math.min(document.mismatchCount,20));
  console.log("PR359_CBA_RESTORED_TRPC_DOCUMENT_AUDIT_SCOPE_PASS fresh_sources=true aggregate_matches=true cross_tenant_denied=true not_certified=true");
  // Settlement preview is a different application boundary from GL and
  // operating reports. Include the prior-month sources corrected this month.
  const settlementProcedure="settlements.preview";
  const visibilityActor=Number(a2Actor.id);
  assert.equal((await invoke(settlementProcedure,settlementScope,"GET")).error,"UNAUTHORIZED");
  assert.equal((await invoke(settlementProcedure,{...settlementScope,siteId:otherSite},"GET",checker)).error,"FORBIDDEN");
  assert.equal((await invoke(settlementProcedure,settlementScope,"GET",visibilityActor)).error,"FORBIDDEN");
  assert.equal((await invoke(settlementProcedure,{...settlementScope,periodEnd:settlementDates.periodStart},"GET",checker)).error,"BAD_REQUEST");
  const [correctionPreview,creditPreview]=await Promise.all([
   invoke(settlementProcedure,settlementScope,"GET",checker),
   invoke(settlementProcedure,{...settlementScope,siteId:otherSite},"GET",visibilityActor),
  ]);
  assert.equal(correctionPreview.status,200,"correction settlement preview: "+correctionPreview.error);
  assert.equal(creditPreview.status,200,"unapplied-credit settlement preview: "+creditPreview.error);
  const correctionCash=correctionPreview.data;
  const creditCash=creditPreview.data;
  for(const [preview,expectedBalance] of [[correctionCash,223],[creditCash,75]] as const){
   assert.deepEqual([preview.totalCollected,preview.totalExpenses,preview.bookProfit],[0,0,0]);
   assert.deepEqual([preview.cashOpeningBalance,preview.bookCashBalance,preview.cashBalanceComplete,
    preview.isReconciled,preview.reconciliation.issueCount],[0,expectedBalance,true,true,0]);
  }
  assert.equal(correctionCash.subscriberCreditCreated,0);
  assert.deepEqual([correctionCash.cashBreakdown.inflows.subscriberCollections,
   correctionCash.cashBreakdown.inflows.otherCollections,correctionCash.cashBreakdown.inflows.otherDeposits,
   correctionCash.cashBreakdown.outflows.otherPaymentRefunds],[0,0,0,0]);
  assert.ok(correctionCash.securityDepositReceived>223 && correctionCash.securityDepositRefunded>0);
  assert.deepEqual([correctionCash.cashInflows,correctionCash.cashOutflows],
   [correctionCash.securityDepositReceived,correctionCash.securityDepositRefunded]);
  assert.deepEqual([correctionCash.cashBreakdown.inflows.securityDepositReceipts,
   correctionCash.cashBreakdown.outflows.securityDepositRefunds],
   [correctionCash.cashInflows,correctionCash.cashOutflows]);
  assert.deepEqual([creditCash.subscriberCreditCreated,creditCash.cashBreakdown.inflows.subscriberCollections,
   creditCash.securityDepositReceived,creditCash.securityDepositRefunded,creditCash.cashOutflows],[75,75,0,0,0]);
  const settlementRows=await invoke("settlements.list",{siteId:site},"GET",checker);
  assert.equal(settlementRows.status,200,"settlement list: "+settlementRows.error);
  assert.deepEqual(settlementRows.data,[priorSnapshot],"read-only preview did not write or alter any settlement");
  console.log("PR359_CBA_RESTORED_TRPC_SETTLEMENT_PREVIEW_PASS corrections_fund_balance=223 credit_control=75 operating_collections=0 preview_read_only=true");
  console.log("PR359_CBA_RESTORED_TRPC_DEVICE_SCOPE_PASS; real adapter and database; synthetic authentication context");
  // A3: prove the actually adopted seven-argument writer via the app's
  // HTTP router, independently of the rollback-only eight-argument SQL trial.
  const {data:shareInvoice,error:shareInvoiceError}=await supabaseAdmin().from("invoices")
   .select("id,invoice_no,subscriber_id").eq("tenant_id",tenant).eq("site_id",site).eq("invoice_no","CBA-HTTP-FRESH-INVOICE-943").single();
  assert.ok(!shareInvoiceError&&shareInvoice,"invoice share fixture missing");
  const invoiceId=Number(shareInvoice.id);
  const shareInput={siteId:site,invoiceId};
  const observeShares=()=>supabaseAdmin().from("invoice_share_links").select("id,token_hash,token_preview,view_count,expires_at,revoked_at")
   .eq("tenant_id",tenant).eq("invoice_id",invoiceId).order("id",{ascending:true});
  const {data:beforeShares,error:beforeShareError}=await observeShares();
  assert.ok(!beforeShareError&&beforeShares?.length===0,"unexpected prior shares on fixture invoice");
  assert.equal((await invoke("invoices.createShareLink",shareInput,"POST")).error,"UNAUTHORIZED");
  assert.equal((await invoke("invoices.createShareLink",{...shareInput,siteId:otherSite},"POST",maker)).error,"FORBIDDEN");
  assert.equal((await invoke("invoices.createShareLink",shareInput,"POST",visibilityActor)).error,"FORBIDDEN");
  const {data:afterDeniedShares,error:deniedShareError}=await observeShares();
  assert.ok(!deniedShareError&&afterDeniedShares?.length===0,"denied caller wrote a share link");

  const share=await invoke("invoices.createShareLink",shareInput,"POST",maker);
  assert.equal(share.status,200,"share link via adopted procedure: "+share.error);
  const token=share.data?.token;
  assert.ok(typeof token==="string"&&/^[A-Za-z0-9_-]{32}$/.test(token),"fixture share token shape");
  assert.ok(share.data?.path==="/invoice/"+token,"fixture share path disagrees with issued token");
  const {data:issued,error:issueError}=await observeShares();
  assert.ok(!issueError&&issued?.length===1,"one adopted share row must commit");
  assert.ok(issued[0].token_hash===createHash("sha256").update(token).digest("hex")
   &&issued[0].token_preview===token.slice(0,8)&&Number(issued[0].view_count)===0,"stored share binding mismatch");
  const {data:shareAudits,error:shareAuditError}=await supabaseAdmin().from("audit_logs")
   .select("user_id,metadata").eq("tenant_id",tenant).eq("site_id",site)
   .eq("entity_type","invoice_share_link").eq("entity_id",String(issued[0].id)).eq("action","create");
  assert.ok(!shareAuditError&&shareAudits?.length===1,"one scoped share creation audit expected");
  assert.deepEqual([Number(shareAudits[0].user_id),Number(shareAudits[0].metadata?.invoiceId)],[maker,invoiceId]);
  const unauthorizedToken=randomBytes(24).toString("base64url");
  assert.equal((await invoke("invoices.publicByToken",{token:unauthorizedToken},"GET")).error,"NOT_FOUND");
  // Install a finite lifetime on the synthetic share row, then re-read it
  // from PostgREST before composing. No provider transport is wired.
  const changeFixtureShare=(patch:{expires_at?:string;revoked_at?:string})=>supabaseAdmin()
   .from("invoice_share_links").update(patch).eq("id",issued[0].id).eq("tenant_id",tenant).select("id").single();
  const {error:expiryFixtureError}=await changeFixtureShare({expires_at:new Date(Date.now()+600_000).toISOString()});
  assert.ok(!expiryFixtureError,"fixture share expiry setup");
  const {data:stored,error:storedError}=await observeShares();
  assert.ok(!storedError&&stored?.length===1,"committed share lookup");
  const scope=tenant+":"+site;
  const subscriberId=String(shareInvoice.subscriber_id);
  const destination="+12025550101";
  const invoiceOrigin="https://billing.example.test";
  const invoiceButton={
   route:{scope,invoiceOrigin,phoneNumberId:"123456789",graphVersion:"v27.0"},
   template:{scope,phoneNumberId:"123456789",status:"APPROVED",kind:"invoice_link_template",name:"invoice_ready",locale:"ar",buttonIndex:0,approvedUrlPattern:invoiceOrigin+"/invoice/{{1}}"},
   job:{scope,purpose:"invoice_issued",invoiceId:String(invoiceId),subscriberId,recipient:destination},
   recipient:{scope,subscriberId,whatsappNumber:destination,ordinaryPhone:destination,eligibleForWhatsApp:true},
   share:{scope,purpose:"invoice_issued",invoiceId:String(invoiceId),subscriberId,token,tokenHash:stored[0].token_hash,active:stored[0].revoked_at===null,expiresAt:Date.parse(stored[0].expires_at)},
   now:Date.now(),
  };
  const button=previewWhatsAppInvoice(invoiceButton);
  assert.ok(button&&button.executionAuthorized===false,"committed link produces preview only");
  const suffix=button.body.template.components[0].parameters[0].text;
  assert.ok(suffix===token,"button must carry the exact committed suffix");
  assert.ok(previewWhatsAppInvoice({...invoiceButton,share:{...invoiceButton.share,token:unauthorizedToken}})===null,"unrelated suffix cannot compose");
  assert.ok(previewWhatsAppInvoice({...invoiceButton,recipient:{...invoiceButton.recipient,whatsappNumber:null}})===null,"ordinary number cannot substitute for WhatsApp");
  assert.ok(previewWhatsAppInvoice({...invoiceButton,recipient:{...invoiceButton.recipient,eligibleForWhatsApp:false}})===null,"withdrawn eligibility cannot compose");
  const publicInvoice=await invoke("invoices.publicByToken",{token:suffix},"GET");
  assert.equal(publicInvoice.status,200,"valid share resolves invoice: "+publicInvoice.error);
  assert.deepEqual([Number(publicInvoice.data?.invoice?.id),publicInvoice.data?.invoice?.invoiceNo],[invoiceId,shareInvoice.invoice_no]);
  const {data:viewed,error:viewError}=await observeShares();
  assert.ok(!viewError&&viewed?.length===1&&Number(viewed[0].view_count)===1,"only valid token may register a view");
  assert.equal(String(publicInvoice.data?.invoice?.subscriberId),subscriberId,"button resolved the intended subscriber");
  const rejectedFixtureTime=new Date(Date.now()-60_000).toISOString();
  const {error:expireError}=await changeFixtureShare({expires_at:rejectedFixtureTime});
  assert.ok(!expireError,"expire only the synthetic link");
  const {data:expired,error:expiredReadError}=await observeShares();
  assert.ok(!expiredReadError&&expired?.length===1,"read the expired committed link");
  assert.ok(previewWhatsAppInvoice({...invoiceButton,now:Date.now(),share:{...invoiceButton.share,expiresAt:Date.parse(expired[0].expires_at)}})===null,"expired link cannot compose");
  assert.equal((await invoke("invoices.publicByToken",{token:suffix},"GET")).error,"NOT_FOUND");
  const {error:revokeError}=await changeFixtureShare({expires_at:stored[0].expires_at,revoked_at:rejectedFixtureTime});
  assert.ok(!revokeError,"revoke only the synthetic link");
  const {data:revoked,error:revokedReadError}=await observeShares();
  assert.ok(!revokedReadError&&revoked?.length===1&&revoked[0].revoked_at&&Number(revoked[0].view_count)===1,"expired link was not counted as a view");
  assert.ok(previewWhatsAppInvoice({...invoiceButton,share:{...invoiceButton.share,active:revoked[0].revoked_at===null}})===null,"revoked link cannot compose");
  assert.equal((await invoke("invoices.publicByToken",{token:suffix},"GET")).error,"NOT_FOUND");
  console.log("PR359_CBA_RESTORED_WHATSAPP_INVOICE_BUTTON_PASS exact_invoice_subscriber=true unrelated_suffix_denied=true missing_whatsapp_denied=true eligibility_denied=true expired_denied=true revoked_denied=true provider_calls=0");
  console.log("PR359_CBA_RESTORED_INVOICE_SHARE_HTTP_PASS adopted_writer=true denied_callers=3 creation_audits=1 valid_views=1; disposable and no delivery");
  await proveMobileHttp(origin,tenant,site,otherSite,async(profileId,window)=>{
   const result=window
    ?await invoke("staff.suspend",{siteId:site,profileId,...window},"POST",maker)
    :await invoke("staff.clearSuspension",{siteId:site,profileId},"POST",maker);
   assert.equal(result.status,200,"owner staff lifecycle via adopted application router: "+result.error);
   assert.equal(result.data?.success,true);
  });
  const fixtureEmail="cba-mobile-http-reader@example.invalid";
  const {data:browserFixture,error:fixtureError}=await supabaseAdmin().from("users")
   .select("auth_user_id").eq("email",fixtureEmail).single();
  assert.ok(!fixtureError&&browserFixture?.auth_user_id,"browser fixture identity missing");
  const offlinePassword=process.env.CBA_MOBILE_AUTH_PASSWORD;
  assert.ok(offlinePassword,"disposable auth password missing");
  const signIn=await fetch(new URL("/auth/v1/token?grant_type=password",authUpstream),{
   method:"POST",headers:{"content-type":"application/json",apikey:publicAuthKey},
   body:JSON.stringify({email:fixtureEmail,password:offlinePassword}),signal:AbortSignal.timeout(15000),
  });
  assert.equal(signIn.status,200,"disposable offline preflight password authentication");
  const authBody=await signIn.json();
  assert.equal(authBody.user?.id,browserFixture.auth_user_id,"real authenticated technician subject");
  const access=authBody.access_token;
  assert.ok(typeof access==="string"&&access.length>20,"disposable GoTrue access token missing");
  const offlineDevice=randomUUID();
  // This is a reversible disposable fixture role change, not first-owner
  // provisioning. Exercise the mounted GoTrue/profile/admin boundary and
  // ensure the already issued token does not retain admin access after reset.
  const adminRead=new URL("/api/trpc/admin.rolePolicies",origin);
  const ownerRead=new URL("/api/trpc/admin.ownerAccessCheck",origin);
  const firstOwnerProfile=new URL("/api/trpc/auth.me",origin);
  const readMounted=async(url:URL,credential?:string)=>{
   const response=await fetch(url,{
    headers:{"x-powerhub-device-id":offlineDevice,...(credential?{authorization:"Bearer "+credential}:{})},
    signal:AbortSignal.timeout(15000),
   });
   const payload=await response.json();
   return {status:response.status,data:payload.result?.data?.json,error:payload.error?.json?.data?.code};
  };
  assert.equal((await readMounted(adminRead)).error,"UNAUTHORIZED");
  assert.equal((await readMounted(ownerRead)).error,"UNAUTHORIZED");
  const ordinaryProfile=await readMounted(firstOwnerProfile,access);
  assert.equal(ordinaryProfile.status,200);
  assert.deepEqual([ordinaryProfile.data?.openId,ordinaryProfile.data?.role,ordinaryProfile.data?.platformRole],
   [browserFixture.auth_user_id,"user",null]);
  assert.equal((await readMounted(adminRead,access)).error,"FORBIDDEN");
  assert.equal((await readMounted(ownerRead,access)).error,"FORBIDDEN");
  const createCompany=async()=>{
   const response=await fetch(new URL("/api/trpc/admin.createGeneratorOwnerSubscription",origin),{
    method:"POST",headers:{"content-type":"application/json","x-powerhub-device-id":offlineDevice,authorization:"Bearer "+access},
    body:JSON.stringify({json:{
     clientOperationId:provisioningOp,companyName:"CB-A Mounted Provisioning",ownerName:"Synthetic Mounted Owner",
     identityNumber:"0000923",ownerPhone:"0000000923",ownerEmail:provisioningEmail,temporaryPassword:provisioningPassword,
     packageCode:"advanced",billingCycle:"monthly",subscriptionDuration:1,trialEnabled:false,
    }}),signal:AbortSignal.timeout(20000),
   });
   const payload=await response.json();
   return {status:response.status,data:payload.result?.data?.json,error:payload.error?.json?.data?.code};
  };
  assert.equal((await createCompany()).error,"FORBIDDEN");
  assert.equal(fixtureAuthCalls,0);
  const profilesDb=supabaseAdmin();
  const promoted=await profilesDb.from("users").update({role:"admin",platform_role:"platform_admin"})
   .eq("auth_user_id",browserFixture.auth_user_id).eq("email",fixtureEmail).eq("role","user")
   .is("platform_role",null).eq("account_status","active").select("id").single();
  assert.ok(!promoted.error&&promoted.data,"disposable admin fixture transition failed");
  let elevatedRole:"platform_admin"|"platform_owner"="platform_admin";
  try {
   assert.equal(Number(promoted.data.id),Number(ordinaryProfile.data.id));
   assert.equal((await readMounted(adminRead,access)).status,200,"platform admin may read shared role policies");
   assert.equal((await readMounted(ownerRead,access)).error,"FORBIDDEN","admin permission must not pass owner acceptance");
   const elevated=await profilesDb.from("users").update({platform_role:"platform_owner"})
    .eq("id",promoted.data.id).eq("auth_user_id",browserFixture.auth_user_id).eq("email",fixtureEmail)
    .eq("role","admin").eq("platform_role",elevatedRole).eq("account_status","active").select("id").single();
   assert.ok(!elevated.error&&elevated.data?.id===promoted.data.id,"disposable owner fixture transition failed");
   elevatedRole="platform_owner";
   const ownerProfile=await readMounted(firstOwnerProfile,access);
   assert.equal(ownerProfile.status,200);
   assert.deepEqual([ownerProfile.data?.openId,ownerProfile.data?.role,ownerProfile.data?.platformRole,ownerProfile.data?.accountStatus],
    [browserFixture.auth_user_id,"admin","platform_owner","active"]);
   const ownerPolicies=await readMounted(adminRead,access);
   assert.equal(ownerPolicies.status,200,"owner-scoped policy read: "+ownerPolicies.error);
   assert.ok(Array.isArray(ownerPolicies.data),"owner policy response must be an array");
   const exactOwnerRead=await readMounted(ownerRead,access);
   assert.equal(exactOwnerRead.status,200,"exact-owner read: "+exactOwnerRead.error);
   assert.deepEqual(exactOwnerRead.data,{ownerAccess:true});
   const created=await createCompany();
   assert.equal(created.status,200,"mounted company provisioning: "+created.error);
   assert.equal(created.data?.replayed,false);
   const ids=["tenant_id","owner_user_id","site_id","subscription_id"] as const;
   assert.ok(ids.every(k=>Number.isSafeInteger(created.data[k])&&created.data[k]>0));
   const replay=await createCompany();
   assert.equal(replay.status,200);
   assert.equal(replay.data?.replayed,true);
   assert.deepEqual(ids.map(k=>replay.data[k]),ids.map(k=>created.data[k]));
   assert.equal(fixtureAuthCalls,1);
   assert.ok(provisionedSubject&&strictUuid(provisionedSubject));
   const [tenantId,ownerId,siteId,subId]=ids.map(k=>Number(created.data[k]));
   assert.equal(await cloneSql(`SELECT concat_ws('|',
    (SELECT count(*) FROM public.tenants WHERE id=${tenantId} AND package_code='advanced'),
    (SELECT count(*) FROM public.tenant_subscriptions WHERE id=${subId} AND tenant_id=${tenantId} AND package_code='advanced'),
    (SELECT count(*) FROM public.tenant_members WHERE user_id=${ownerId} AND tenant_id=${tenantId} AND role='owner'),
    (SELECT count(*) FROM public.sites WHERE id=${siteId} AND tenant_id=${tenantId}),
    (SELECT count(*) FROM public.users WHERE id=${ownerId} AND auth_user_id='${provisionedSubject}' AND must_change_password),
    (SELECT count(*) FROM public.audit_logs WHERE tenant_id=${tenantId} AND action='platform_admin_create_generator_owner_subscription'),
    (SELECT count(*) FROM public.notification_messages WHERE tenant_id=${tenantId})
   )`),"1|1|1|1|1|1|0");
   console.log("PR359_CBA_FIRST_COMPANY_MOUNTED_TRPC_PASS real_local_gotrue=true package_on_both=true exact_replay=true one_auth_creation=true ordinary_user_denied=true notifications=0 hosted=false");
   const ownerDevice=randomUUID();
   const ownerSignIn=(password:string)=>fetch(new URL("/auth/v1/token?grant_type=password",authUpstream),{
    method:"POST",redirect:"error",signal:AbortSignal.timeout(10000),
    headers:{"content-type":"application/json",apikey:publicAuthKey},
    body:JSON.stringify({email:provisioningEmail,password}),
   });
   const ownerCall=async(route:string,bearer:string,input?:object,mutation=false)=>{
    const target=new URL("/api/trpc/"+route,origin);
    if(input&&!mutation)target.searchParams.set("input",JSON.stringify(superjson.serialize(input)));
    const response=await fetch(target,{
     method:mutation?"POST":"GET",signal:AbortSignal.timeout(15000),
     headers:{"content-type":"application/json","x-powerhub-device-id":ownerDevice,authorization:"Bearer "+bearer},
     ...(mutation?{body:JSON.stringify(superjson.serialize(input))}:{}),
    });
    const payload=await response.json();
    return {status:response.status,data:payload.result?.data?.json,error:payload.error?.json?.data?.code};
   };
   const initial=await ownerSignIn(provisioningPassword);
   assert.equal(initial.status,200);
   const temporarySession=await initial.json();
   assert.equal(temporarySession.user?.id,provisionedSubject);
   assert.equal(typeof temporarySession.access_token,"string");
   const pendingOwner=await ownerCall("auth.me",temporarySession.access_token);
   assert.equal(pendingOwner.data?.mustChangePassword,true);
   assert.equal((await ownerCall("powerhub.sites.list",temporarySession.access_token)).error,"PRECONDITION_FAILED");
   const changed=await ownerCall("auth.updatePassword",temporarySession.access_token,{password:replacementPassword},true);
   assert.equal(changed.status,200,"mounted owner password handoff: "+changed.error);
   assert.deepEqual(changed.data,{success:true});
   assert.equal(fixturePasswordChanges,1);
   const older=await ownerSignIn(provisioningPassword);
   assert.equal(older.status,400);
   await older.body?.cancel();
   const newLogin=await ownerSignIn(replacementPassword);
   assert.equal(newLogin.status,200);
   const readySession=await newLogin.json();
   assert.equal(readySession.user?.id,provisionedSubject);
   assert.equal(typeof readySession.access_token,"string");
   const readyOwner=await ownerCall("auth.me",readySession.access_token);
   assert.equal(readyOwner.data?.mustChangePassword,false);
   const sites=await ownerCall("powerhub.sites.list",readySession.access_token);
   assert.equal(sites.status,200);
   assert.deepEqual(sites.data.map((branch:{id:number;tenantId:number})=>[branch.id,branch.tenantId]),[[siteId,tenantId]]);
   const denied=await ownerCall("powerhub.sites.branchPolicy",readySession.access_token,{siteId:otherSite});
   assert.equal(denied.error,"FORBIDDEN");
   console.log("PR359_CBA_FIRST_COMPANY_OWNER_HANDOFF_PASS temporary_password_gate=true real_password_change=true old_password_denied=true only_own_site=true other_tenant_denied=true hosted=false");
   // Rehearse a supported package with opt-in features limited to this
   // disposable company. Preserve the archived five-package constraint and
   // restore the exact catalog and policy rows before other fixtures run.
   const readOffer=()=>Promise.all([
    ownerCall("powerhub.paymentDocumentation.access",readySession.access_token,{siteId}),
    ownerCall("powerhub.subscriberPortal.settings",readySession.access_token,{siteId}),
   ]);
   const offerShape=(results:Awaited<ReturnType<typeof readOffer>>)=>{
    const [payment,logo]=results;
    assert.deepEqual([payment.status,logo.status],[200,200],"owner feature eligibility queries");
    return [payment.data.packageCode,payment.data.allowed,logo.data.packageCode,logo.data.logoFeatureAllowed];
   };
   const beforeOffer=await readOffer();
   assert.deepEqual(offerShape(beforeOffer),["advanced",false,"advanced",false]);
   const catalogBefore=await cloneSql(`SELECT md5(value::text) FROM public.platform_settings
      WHERE setting_key='subscription_package_catalog' AND is_enabled`);
   assert.match(catalogBefore,/^[a-f0-9]{32}$/);
   await cloneSql(`DO $$ DECLARE blocked text; BEGIN
     BEGIN
      UPDATE public.platform_settings ps SET value=jsonb_set(ps.value,'{packages}',(ps.value->'packages') ||
        jsonb_build_array(public.powerhub_catalog_package('advanced') || '{"code":"cba-fixture-first-offer"}'::jsonb),false)
      WHERE setting_key='subscription_package_catalog' AND is_enabled;
      UPDATE public.tenant_subscriptions SET package_code='cba-fixture-first-offer'
        WHERE tenant_id=${tenantId} AND id=${subId};
      RAISE EXCEPTION 'CB_A_CUSTOM_OFFER_UNEXPECTEDLY_ACCEPTED';
     EXCEPTION WHEN check_violation THEN
      GET STACKED DIAGNOSTICS blocked=CONSTRAINT_NAME;
      IF blocked IS DISTINCT FROM 'tenant_subscriptions_package_code_check' THEN RAISE; END IF;
     END;
   END $$`);
   await cloneSql(`CREATE SCHEMA cba_offer_rehearsal;
     CREATE TABLE cba_offer_rehearsal.before_policies AS SELECT * FROM public.package_feature_policies;
     CREATE TABLE cba_offer_rehearsal.before_catalog AS SELECT value FROM public.platform_settings
       WHERE setting_key='subscription_package_catalog' AND is_enabled;
     UPDATE public.platform_settings ps SET value=jsonb_set(ps.value,'{packages}',(
       SELECT jsonb_agg(CASE WHEN p->>'code'='advanced'
        THEN p || '{"paymentDocumentationPolicy":"addon","logoPolicy":"addon"}'::jsonb
        ELSE p END ORDER BY ord)
       FROM jsonb_array_elements(ps.value->'packages') WITH ORDINALITY x(p,ord)
     ),false) WHERE setting_key='subscription_package_catalog' AND is_enabled`);
   try {
    assert.deepEqual(offerShape(await readOffer()),["advanced",false,"advanced",false],"add-ons are off by default");
    await cloneSql(`INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status)
      VALUES (${tenantId},'payment_documentation','enabled'),(${tenantId},'subscriber_portal_logo','disabled')`);
    assert.deepEqual(offerShape(await readOffer()),["advanced",true,"advanced",false],
      "payment documentation must not enable branding or ignore its explicit disable");
    await cloneSql(`UPDATE public.tenant_feature_controls SET status=CASE feature_key
      WHEN 'subscriber_portal_logo' THEN 'enabled' ELSE 'disabled' END
      WHERE tenant_id=${tenantId} AND feature_key IN ('payment_documentation','subscriber_portal_logo')`);
    assert.deepEqual(offerShape(await readOffer()),["advanced",false,"advanced",true],
      "branding must not enable payment documentation or ignore its explicit disable");
    await cloneSql(`UPDATE public.tenant_feature_controls SET status='enabled'
      WHERE tenant_id=${tenantId} AND feature_key IN ('payment_documentation','subscriber_portal_logo')`);
    assert.deepEqual(offerShape(await readOffer()),["advanced",true,"advanced",true]);
    const foreignOffer=await ownerCall("powerhub.paymentDocumentation.access",readySession.access_token,{siteId:otherSite});
    assert.equal(foreignOffer.error,"FORBIDDEN","payment eligibility cannot use a foreign branch");
    const foreignLogo=await ownerCall("powerhub.subscriberPortal.settings",readySession.access_token,{siteId:otherSite});
    assert.equal(foreignLogo.error,"FORBIDDEN","branding eligibility cannot use a foreign branch");
    const featureRead=()=>ownerCall("powerhub.paymentDocumentation.access",readySession.access_token,{siteId});
    const ownerScope=`tenant_id=${tenantId} AND user_id=${ownerId}`;
    await cloneSql(`INSERT INTO public.tenant_member_capability_overrides(tenant_id,user_id,capability,is_allowed)
      VALUES (${tenantId},${ownerId},'collectPayments',false)`);
    try {
     assert.equal((await featureRead()).data?.allowed,true,"review capability alone can read eligibility");
     await cloneSql(`INSERT INTO public.tenant_member_capability_overrides(tenant_id,user_id,capability,is_allowed)
       VALUES (${tenantId},${ownerId},'approvePaymentDocumentation',false)`);
     assert.equal((await featureRead()).error,"FORBIDDEN","enabled offer grants no user permission");
     await cloneSql(`DELETE FROM public.tenant_member_capability_overrides
       WHERE ${ownerScope} AND capability='collectPayments'`);
     assert.equal((await featureRead()).data?.allowed,true,"collection capability alone can read eligibility");
    } finally {
     await cloneSql(`DELETE FROM public.tenant_member_capability_overrides WHERE ${ownerScope}
       AND capability IN ('collectPayments','approvePaymentDocumentation')`);
    }

    assert.equal(await cloneSql(`SELECT concat_ws('|',
      (SELECT count(*) FROM public.tenant_feature_controls WHERE tenant_id=${tenantId}
        AND feature_key IN ('payment_documentation','subscriber_portal_logo') AND status='enabled'),
      (SELECT coalesce(sum(credited_messages),0) FROM public.tenant_sms_recharge_ledger WHERE tenant_id=${tenantId}),
      (SELECT count(*) FROM public.notification_messages WHERE tenant_id=${tenantId}))`),"2|0|0");
   } finally {
    await cloneSql(`DELETE FROM public.tenant_feature_controls WHERE tenant_id=${tenantId}
       AND feature_key IN ('payment_documentation','subscriber_portal_logo');
      UPDATE public.platform_settings ps SET value=(SELECT value FROM cba_offer_rehearsal.before_catalog)
       WHERE setting_key='subscription_package_catalog' AND is_enabled;
      INSERT INTO public.package_feature_policies
       SELECT * FROM cba_offer_rehearsal.before_policies
       ON CONFLICT(package_code,feature_key) DO UPDATE SET
        policy=EXCLUDED.policy,default_limit=EXCLUDED.default_limit,limit_mode=EXCLUDED.limit_mode,
        source=EXCLUDED.source,created_at=EXCLUDED.created_at,updated_at=EXCLUDED.updated_at;
      DO $$ BEGIN
       IF EXISTS ((SELECT * FROM public.package_feature_policies EXCEPT ALL SELECT * FROM cba_offer_rehearsal.before_policies)
         UNION ALL (SELECT * FROM cba_offer_rehearsal.before_policies EXCEPT ALL SELECT * FROM public.package_feature_policies))
       THEN RAISE EXCEPTION 'CB_A_SYNTHETIC_HTTP_OFFER_CHANGED_PACKAGE_POLICIES'; END IF;
      END $$;
      DROP TABLE cba_offer_rehearsal.before_policies;
      DROP TABLE cba_offer_rehearsal.before_catalog;
      DROP SCHEMA cba_offer_rehearsal`);
   }
   assert.equal(await cloneSql(`SELECT md5(value::text) FROM public.platform_settings
      WHERE setting_key='subscription_package_catalog' AND is_enabled`),catalogBefore);
   assert.deepEqual(offerShape(await readOffer()),offerShape(beforeOffer));
   console.log("PR359_CBA_FIRST_COMPANY_OWNER_OFFER_PASS mounted_owner=true payment_documentation=true portal_logo=true tenant_scoped_addons=true independent_enable_disable=true cross_tenant_logo_denied=true static_custom_package_rejected=true capability_gate=true cross_tenant_denied=true catalog_restored=true sms_credits=0 provider_sends=0 real_offer_selected=false hosted=false");
   // Continue the actual newly provisioned owner's ordinary onboarding;
   // no pre-seeded account, subscriber or financial rows are used here.
   const ownerCash=await ownerCall("powerhub.companyAccounts.create",readySession.access_token,{
    siteId,name:"CB-A Fixture Cash",accountType:"cash",phoneNumber:"0590000924",
    openingBalance:25,siteIds:[siteId],
   },true);
   assert.equal(ownerCash.status,200,"first-company owner account creation: "+ownerCash.error);
   const ownerAccountId=Number(ownerCash.data?.id);
   assert.ok(Number.isSafeInteger(ownerAccountId)&&ownerAccountId>0);
   const ownerAccountBalance=async(expected:number)=>{
    const result=await ownerCall("powerhub.companyAccounts.list",readySession.access_token,{siteId});
    assert.equal(result.status,200,"first-company owner account list: "+result.error);
    const cash=result.data.filter((a:{id:number})=>a.id===ownerAccountId);
    assert.equal(cash.length,1);
    assert.deepEqual([Number(cash[0].openingBalance),cash[0].balance],[25,expected]);
   };
   await ownerAccountBalance(25);
   const depositAccounts=await ownerCall("powerhub.subscribers.securityDepositReceiptAccounts",readySession.access_token,{siteId});
   assert.equal(depositAccounts.status,200,"first-company explicit deposit account selection: "+depositAccounts.error);
   assert.equal(depositAccounts.data.filter((a:{id:number;accountType:string})=>a.id===ownerAccountId&&a.accountType==="cash").length,1);
   const ownerSignupOp=randomUUID(),ownerDepositOp=randomUUID();
   const ownerSignupInput={siteId,fullName:"CB-A Fixture First Subscriber",phone:"0590000925",
    subscriptionType:"residential",clientOperationId:ownerSignupOp,
    securityDepositAmount:12.34,securityDepositCompanyAccountId:ownerAccountId,securityDepositPaymentMethod:"cash",
    securityDepositPaymentNo:"DEP-"+ownerDepositOp,securityDepositOperationId:ownerDepositOp};
   const ownerSignup=await ownerCall("powerhub.subscribers.create",readySession.access_token,ownerSignupInput,true);
   assert.equal(ownerSignup.status,200,"first-company owner's first subscriber/deposit: "+ownerSignup.error);
   const ownerSubscriberId=Number(ownerSignup.data?.id),ownerDepositPaymentId=Number(ownerSignup.data?.securityDepositPaymentId);
   assert.ok([ownerSubscriberId,ownerDepositPaymentId].every(n=>Number.isSafeInteger(n)&&n>0));
   const ownerSignupReplay=await ownerCall("powerhub.subscribers.create",readySession.access_token,ownerSignupInput,true);
   assert.equal(ownerSignupReplay.status,200,"first-company exact subscriber/deposit replay: "+ownerSignupReplay.error);
   assert.equal(ownerSignupReplay.data?.replayed,true);
   assert.deepEqual([ownerSignupReplay.data?.id,ownerSignupReplay.data?.securityDepositPaymentId],
    [ownerSignup.data?.id,ownerSignup.data?.securityDepositPaymentId]);
   const ownerDepositBalance=await ownerCall("powerhub.subscribers.balanceSnapshot",readySession.access_token,{siteId,subscriberId:ownerSubscriberId});
   assert.equal(ownerDepositBalance.status,200,"first-company owner deposit balance: "+ownerDepositBalance.error);
   assert.deepEqual([Number(ownerDepositBalance.data?.availableCredit),Number(ownerDepositBalance.data?.securityDeposit)],[0,12.34]);
   // The ordinary receipt writes the refundable balance, not an automatic GL
   // journal. Separate explicitly approved GL posting has its own proof below.
   const ownerDepositCounts=await cloneSql(`SELECT concat_ws('|',
    (SELECT count(*) FROM public.company_accounts WHERE tenant_id=${tenantId} AND id=${ownerAccountId} AND account_type='cash' AND is_active),
    (SELECT count(*) FROM public.company_account_sites WHERE tenant_id=${tenantId} AND account_id=${ownerAccountId} AND site_id=${siteId}),
    (SELECT count(*) FROM public.subscribers WHERE tenant_id=${tenantId} AND site_id=${siteId} AND phone='+970590000925'),
    (SELECT count(*) FROM public.subscribers WHERE tenant_id=${tenantId} AND site_id=${siteId} AND id=${ownerSubscriberId}),
    (SELECT count(*) FROM public.payments WHERE tenant_id=${tenantId} AND subscriber_id=${ownerSubscriberId} AND payment_purpose='security_deposit'),
    (SELECT count(*) FROM public.payments WHERE tenant_id=${tenantId} AND subscriber_id=${ownerSubscriberId} AND id=${ownerDepositPaymentId} AND amount=12.34 AND invoice_id IS NULL AND payment_purpose='security_deposit'),
    (SELECT count(*) FROM public.account_transactions WHERE tenant_id=${tenantId} AND related_payment_id=${ownerDepositPaymentId}),
    (SELECT count(*) FROM public.account_transactions WHERE tenant_id=${tenantId} AND related_payment_id=${ownerDepositPaymentId} AND account_id=${ownerAccountId} AND amount=12.34 AND transaction_type='deposit'),
    (SELECT count(*) FROM public.subscriber_balance_ledger WHERE tenant_id=${tenantId} AND payment_id=${ownerDepositPaymentId}),
    (SELECT count(*) FROM public.subscriber_balance_ledger WHERE tenant_id=${tenantId} AND payment_id=${ownerDepositPaymentId} AND amount=12.34 AND balance_type='security_deposit' AND entry_type='receipt'),
    (SELECT count(*) FROM public.financial_gl_entries WHERE tenant_id=${tenantId} AND source_type='payment' AND source_id='${ownerDepositPaymentId}'),
    (SELECT count(*) FROM public.invoices WHERE tenant_id=${tenantId}),
    (SELECT count(*) FROM public.notification_messages WHERE tenant_id=${tenantId})
   )`);
   assert.equal(ownerDepositCounts,"1|1|1|1|1|1|1|1|1|1|0|0|0");
   console.log("PR359_CBA_FIRST_COMPANY_OWNER_DEPOSIT_PASS mounted_owner=true real_local_gotrue=true explicit_account=true amount=12.34 exact_replay=true one_payment=true one_movement=true one_liability=true available_credit=0 automatic_gl=0 invoices=0 notifications=0 hosted=false release_authorized=false");
   // Edit the same newly registered subscriber through the ordinary owner
   // endpoint. Retain the canonical phone and committed deposit.
   const ownerEdit=await ownerCall("powerhub.subscribers.update",readySession.access_token,{
    siteId,id:ownerSubscriberId,fullName:"CB-A Fixture First Subscriber Updated",phone:"0590000925",
    address:"CB-A Fixture Address",subscriptionType:"residential",serviceStatus:"active",clientOperationId:randomUUID(),
   },true);
   assert.equal(ownerEdit.status,200,"first-company subscriber edit: "+ownerEdit.error);
   assert.equal(ownerEdit.data?.success,true);
   assert.equal(await cloneSql(`SELECT count(*) FROM public.subscribers
     WHERE tenant_id=${tenantId} AND site_id=${siteId} AND id=${ownerSubscriberId}
       AND full_name='CB-A Fixture First Subscriber Updated' AND address='CB-A Fixture Address'
       AND phone='+970590000925' AND service_status='active'`),"1");
   const updatedBalance=await ownerCall("powerhub.subscribers.balanceSnapshot",readySession.access_token,{siteId,subscriberId:ownerSubscriberId});
   assert.equal(updatedBalance.status,200);
   assert.deepEqual([Number(updatedBalance.data?.availableCredit),Number(updatedBalance.data?.securityDeposit)],[0,12.34]);
   console.log("PR359_CBA_FIRST_COMPANY_OWNER_EDIT_PASS same_subscriber=true normalized_phone=true refundable_balance_unchanged=true hosted=false");
   // Ordinary manual funding and withdrawal are not subscriber receipts.
   await ownerAccountBalance(37.34);
   const ownerMovement=async(transactionType:"deposit"|"withdrawal",amount:number)=>{
    const movementInput={siteId,accountId:ownerAccountId,transactionType,amount,
      description:"CB-A fixture "+transactionType,operationKey:randomUUID()};
    const written=await ownerCall("powerhub.companyAccounts.addMovement",readySession.access_token,movementInput,true);
    assert.equal(written.status,200,"first-company manual "+transactionType+": "+written.error);
    assert.equal(written.data?.replayed,false);
    const id=Number(written.data?.id);
    assert.ok(Number.isSafeInteger(id)&&id>0);
    const repeated=await ownerCall("powerhub.companyAccounts.addMovement",readySession.access_token,movementInput,true);
    assert.equal(repeated.status,200);
    assert.deepEqual([repeated.data?.id,repeated.data?.replayed],[written.data?.id,true]);
    return id;
   };
   const manualDeposit=await ownerMovement("deposit",10);
   await ownerAccountBalance(47.34);
   const manualWithdrawal=await ownerMovement("withdrawal",5);
   await ownerAccountBalance(42.34);
   assert.notEqual(manualDeposit,manualWithdrawal);
   assert.equal(await cloneSql(`SELECT concat_ws('|',
    (SELECT count(*) FROM public.company_accounts WHERE tenant_id=${tenantId} AND id=${ownerAccountId} AND opening_balance=25),
    (SELECT count(*) FROM public.account_transactions WHERE tenant_id=${tenantId} AND account_id=${ownerAccountId} AND id=${manualDeposit} AND transaction_type='deposit' AND amount=10 AND related_payment_id IS NULL),
    (SELECT count(*) FROM public.account_transactions WHERE tenant_id=${tenantId} AND account_id=${ownerAccountId} AND id=${manualWithdrawal} AND transaction_type='withdrawal' AND amount=5 AND related_payment_id IS NULL),
    (SELECT count(*) FROM public.account_transactions WHERE tenant_id=${tenantId} AND account_id=${ownerAccountId} AND description IN ('CB-A fixture deposit','CB-A fixture withdrawal')),
    (SELECT count(*) FROM public.payments WHERE tenant_id=${tenantId}),
    (SELECT count(*) FROM public.notification_messages WHERE tenant_id=${tenantId})
   )`),"1|1|1|2|1|0");
   console.log("PR359_CBA_FIRST_COMPANY_OWNER_ACCOUNT_MOVEMENTS_PASS opening=25 deposit=10 withdrawal=5 subscriber_deposit=12.34 closing=42.34 exact_replay=true separate_receipt=true notifications=0 hosted=false release_authorized=false");
   const inventoryFixture = await verifyFirstCompanyInventoryFlow(ownerCall, readySession.access_token, siteId, tenantId, cloneSql);
   await verifyFirstCompanyBillingFlow(ownerCall, readySession.access_token, siteId, tenantId, ownerAccountId, cloneSql);
   // Use the actual platform-owner device already admitted above, and the
   // company's separate authenticated owner device. Public invoice requests
   // go through the ordinary mounted app without a bearer.
   const paymentCohortCall=async(route:string,bearer:string,input?:object,mutation=false)=>{
    if(bearer===readySession.access_token) return ownerCall(route,bearer,input,mutation);
    assert.equal(bearer,access);
    assert.ok(["admin.ownerAccessCheck","admin.setTenantFeatureControl","admin.resetTenantFeatureControl"].includes(route));
    const target=new URL("/api/trpc/"+route,origin);
    if(input&&!mutation)target.searchParams.set("input",JSON.stringify(superjson.serialize(input)));
    const response=await fetch(target,{
     method:mutation?"POST":"GET",signal:AbortSignal.timeout(15000),
     headers:{"content-type":"application/json","x-powerhub-device-id":offlineDevice,authorization:"Bearer "+bearer},
     ...(mutation?{body:JSON.stringify(superjson.serialize(input))}:{}),
    });
    const payload=await response.json();
    return {status:response.status,data:payload.result?.data?.json,error:payload.error?.json?.data?.code};
   };
   const publicDocumentationCall=async(procedure:string,input:object,mutation=false)=>{
    assert.ok(["invoices.publicByToken","paymentDocumentation.publicContext","paymentDocumentation.publicStatus","paymentDocumentation.publicSubmit"].includes(procedure));
    const target=new URL("/api/trpc/powerhub."+procedure,origin);
    if(!mutation)target.searchParams.set("input",JSON.stringify(superjson.serialize(input)));
    const response=await fetch(target,{
     method:mutation?"POST":"GET",signal:AbortSignal.timeout(15000),
     headers:{"content-type":"application/json"},
     ...(mutation?{body:JSON.stringify(superjson.serialize(input))}:{}),
    });
    const payload=await response.json();
    return {status:response.status,data:payload.result?.data?.json,error:payload.error?.json?.data?.code};
   };
   await verifyFirstCompanyPaymentDocumentationFlow({ownerCall:paymentCohortCall,publicCall:publicDocumentationCall,
    platformBearer:access,ownerBearer:readySession.access_token,tenantId,siteId,accountId:ownerAccountId,cloneSql,appOrigin:origin});
   await verifyFirstCompanyExpensesFlow(ownerCall, readySession.access_token, siteId, tenantId, ownerAccountId, cloneSql);
   await verifyFirstCompanyHrFlow(ownerCall, readySession.access_token, siteId, tenantId, cloneSql);
   // Exercise one inventory issue only after all existing ordinary financial/HR
   // witnesses, while the same synthetic owner is still signed in.
   await verifyFirstCompanyMaintenanceFlow(ownerCall, readySession.access_token, siteId, tenantId,
    inventoryFixture.itemId, inventoryFixture.warehouseId, cloneSql);
   // Release only this synthetic owner's normal HTTP device so the fresh
   // compiled-browser login can claim its own device through the regular flow.
   const ownerDeviceRelease=await fetch(origin+"/api/trpc/auth.releaseDevice",{
    method:"POST",headers:{"content-type":"application/json",authorization:"Bearer "+readySession.access_token,"x-powerhub-device-id":ownerDevice},
    body:JSON.stringify({json:null}),signal:AbortSignal.timeout(15000),
   });
   assert.equal(ownerDeviceRelease.status,200,"disposable first-owner HTTP device release");
   assert.equal((await ownerDeviceRelease.json()).result?.data?.json?.released,true);
   const companyEvidenceDir=process.env.RUNNER_TEMP, companyEvidenceRevision=process.env.GITHUB_SHA??"";
   assert.ok(companyEvidenceDir&&resolve(companyEvidenceDir)===companyEvidenceDir);
   assert.match(companyEvidenceRevision,/^[a-f0-9]{40}$/);
   await writeFile(join(companyEvidenceDir,"cba-local-company-evidence.json"),JSON.stringify({
    format:"powerhub-cba-local-company-evidence-v2",revision:companyEvidenceRevision,
    scope:"independent disposable restore only",
    onboarding:{mountedAdminRoute:true,realLocalAuth:true,packageMatches:true,exactReplay:true},
    handoff:{temporaryPasswordGate:true,oldPasswordDenied:true,ownBranchOnly:true},
    offer:{paymentDocumentation:true,subscriberPortalLogo:true,scopedAddons:true,independentEnableDisable:true,foreignLogoDenied:true,
     otherTenantDenied:true,capabilityGate:true,catalogRestored:true,smsCredits:0,providerSends:0},
    realOfferSelected:false,hostedOwnerVerified:false,hostedDeploymentVerified:false,releaseAuthorized:false,
   },null,2)+"\n",{flag:"wx",mode:0o600});

  } finally {
   const restored=await profilesDb.from("users").update({role:"user",platform_role:null})
    .eq("id",promoted.data.id).eq("auth_user_id",browserFixture.auth_user_id).eq("email",fixtureEmail)
    .eq("role","admin").eq("platform_role",elevatedRole).select("id").single();
   assert.ok(!restored.error&&restored.data?.id===promoted.data.id,"disposable owner fixture restoration failed");
  }
  assert.equal((await readMounted(adminRead,access)).error,"FORBIDDEN","previous owner token must not retain admin access");
  assert.equal((await readMounted(ownerRead,access)).error,"FORBIDDEN","previous owner token must not pass owner acceptance");
  console.log("PR359_CBA_RESTORED_GOTRUE_PLATFORM_OWNER_READ_PASS disposable_profile_transition=true exact_owner_only_read=true platform_admin_denied=true actual_first_owner_verified=false release_authorized=false");

  // Disposable GoTrue logout boundary: use fresh sessions of the same
  // synthetic reader while this mounted device lock is still current. The
  // subsequent browser/device-replacement scenarios deliberately change it.
  // A local logout must not prevent the sibling session from refreshing.
  // Do not infer access-token/key retirement from refresh rejection.
  const goTruePost=async(path:string,body?:Record<string,string>,bearer?:string)=>
   fetch(new URL(path,authUpstream),{method:"POST",redirect:"error",signal:AbortSignal.timeout(15000),
    headers:{apikey:publicAuthKey,"content-type":"application/json",...(bearer?{authorization:"Bearer "+bearer}:{})},
    ...(body?{body:JSON.stringify(body)}:{})});
  const freshSession=async()=>{
   const response=await goTruePost("/auth/v1/token?grant_type=password",{email:fixtureEmail,password:offlinePassword});
   assert.equal(response.status,200,"disposable logout witness sign-in");
   const session=await response.json();
   assert.ok(session.user?.id===browserFixture.auth_user_id&&typeof session.access_token==="string"&&
    typeof session.refresh_token==="string"&&session.refresh_token.length>0,"invalid disposable sign-in response");
   const sessionId=decodeJwt(session.access_token).session_id;
   assert.ok(typeof sessionId==="string"&&strictUuid(sessionId),"GoTrue session claim missing");
   return {sessionId,access:session.access_token as string,refresh:session.refresh_token as string};
  };
  const ended=await freshSession(),sibling=await freshSession();
  assert.ok(ended.sessionId!==sibling.sessionId&&ended.refresh!==sibling.refresh,"sign-ins must create distinct sessions");
  const beforeLogout=await readMounted(firstOwnerProfile,ended.access);
  assert.equal(beforeLogout.status,200,"pre-logout application identity: "+beforeLogout.error);
  assert.equal(beforeLogout.data?.openId,browserFixture.auth_user_id,"pre-logout application identity not established");
  // The GoTrue sidecar uses this unlinked stack's postgres database;
  // the app restoration is a different database with mirrored users only.
  // Never query/write hosted state or infer GoTrue session state from the app clone.
  const authSubject=String(browserFixture.auth_user_id);
  assert.ok(strictUuid(authSubject),"disposable Auth subject required");
  const retained=async()=>{
   const {stdout}=await promisify(execFile)("docker",["--host","unix:///var/run/docker.sock","exec",dbId,
    "psql","-X","-w","-h","/var/run/postgresql","-U","postgres","-d","postgres","-qAt","-v","ON_ERROR_STOP=1","-c",`
    BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY; SET LOCAL statement_timeout='5s';
    SELECT
     (SELECT count(*) FROM auth.sessions WHERE id='${ended.sessionId}'::uuid AND user_id='${authSubject}'::uuid),
     (SELECT count(*) FROM auth.refresh_tokens WHERE session_id='${ended.sessionId}'::uuid AND revoked IS DISTINCT FROM true),
     (SELECT count(*) FROM auth.sessions WHERE id='${sibling.sessionId}'::uuid AND user_id='${authSubject}'::uuid),
     (SELECT count(*) FROM auth.refresh_tokens WHERE session_id='${sibling.sessionId}'::uuid AND revoked IS DISTINCT FROM true)
    WHERE current_database()='postgres' AND current_user='postgres' AND current_setting('transaction_read_only')='on';
    ROLLBACK;`],{timeout:10000,maxBuffer:4096}).catch(()=>{throw new Error("Disposable GoTrue session census failed");});
   const counts=stdout.trim().split("|");
   assert.ok(counts.length===4&&counts.every(v=>/^\d+$/.test(v)),"GoTrue session census incomplete");
   return counts;
  };
  const before=await retained();
  assert.ok(before[0]==="1"&&before[2]==="1","two GoTrue session rows not established; aggregate counts="+before.join("|"));
  // A client may use new session-backed refresh or legacy persisted rows.
  // In either case require denial at the real refresh endpoint after logout.
  const logout=await goTruePost("/auth/v1/logout?scope=local",undefined,ended.access);
  assert.equal(logout.status,204,"scoped disposable GoTrue logout");
  assert.deepEqual(await retained(),["0","0","1",before[3]],"logout did not retire exactly the selected session");
  const declined=await goTruePost("/auth/v1/token?grant_type=refresh_token",{refresh_token:ended.refresh});
  assert.ok([400,401,403].includes(declined.status),"retired session refresh was not rejected");
  const siblingRefresh=await goTruePost("/auth/v1/token?grant_type=refresh_token",{refresh_token:sibling.refresh});
  assert.equal(siblingRefresh.status,200,"sibling session should remain refreshable");
  const refreshed=await siblingRefresh.json();
  assert.ok(refreshed.user?.id===browserFixture.auth_user_id&&typeof refreshed.access_token==="string"&&
   decodeJwt(refreshed.access_token).session_id===sibling.sessionId,"successful refresh must retain the expected session");
  const afterLogout=await readMounted(firstOwnerProfile,ended.access);
  assert.ok(afterLogout.data==null||afterLogout.data.openId===browserFixture.auth_user_id,
   "post-logout application identity must not cross accounts");
  assert.equal((await readMounted(adminRead,ended.access)).data,undefined,"retired ordinary session cannot access admin");
  const unchangedReader=await readMounted(firstOwnerProfile,access);
  assert.equal(unchangedReader.status,200,"scoped logout disturbed the original mounted session");
  assert.equal(unchangedReader.data?.openId,browserFixture.auth_user_id);
  console.log("PR359_CBA_RESTORED_GOTRUE_LOCAL_LOGOUT_PASS selected_session_retired=true refresh_denied=true sibling_refresh_ok=true app_identity_still_visible="+
   (afterLogout.data?.openId===browserFixture.auth_user_id)+" legacy_credentials_retired=false release_authorized=false");


  // Account disable is a separate application control from Auth logout.
  // Exercise the actual shared authorization middleware with a read-only
  // protected fixture route, and show the same JWT cannot outlive that gate.
  const protectedRead=new URL("/cba-offline-proof/eligibility",origin);
  protectedRead.searchParams.set("input",JSON.stringify({json:{siteId:site}}));
  const activeProtected=await readMounted(protectedRead,refreshed.access_token);
  assert.equal(activeProtected.status,200,"active reader before account disable: "+activeProtected.error);
  assert.equal(activeProtected.data?.entitlement?.tenantId,tenant);
  const disabled=await profilesDb.from("users").update({account_status:"disabled"})
   .eq("id",ordinaryProfile.data.id).eq("auth_user_id",authSubject).eq("email",fixtureEmail)
   .eq("account_status","active").select("id").single();
  assert.ok(!disabled.error&&Number(disabled.data?.id)===ordinaryProfile.data.id,"disable exact disposable reader");
  try {
   const disabledRead=await readMounted(protectedRead,refreshed.access_token);
   assert.deepEqual([disabledRead.status,disabledRead.error],[403,"FORBIDDEN"],
    "current signed-in session cannot reach a protected read when its account is disabled");
   const endedDisabledRead=await readMounted(protectedRead,ended.access);
   assert.ok([401,403].includes(endedDisabledRead.status)&&
    ["UNAUTHORIZED","FORBIDDEN"].includes(endedDisabledRead.error),
    "the older access credential cannot reach the protected read");
  } finally {
   const enabled=await profilesDb.from("users").update({account_status:"active"})
    .eq("id",ordinaryProfile.data.id).eq("auth_user_id",authSubject).eq("email",fixtureEmail)
    .eq("account_status","disabled").select("id").single();
   assert.ok(!enabled.error&&Number(enabled.data?.id)===ordinaryProfile.data.id,"restore disposable reader status");
  }
  const enabledRead=await readMounted(protectedRead,refreshed.access_token);
  assert.equal(enabledRead.status,200,"re-enabled fixture reader protected read: "+enabledRead.error);
  assert.equal(enabledRead.data?.entitlement?.siteId,site);
  console.log("PR359_CBA_RESTORED_DISABLED_ACCOUNT_PROTECTED_READ_PASS current_and_ended_access_denied=true restoration_verified=true all_routes_verified=false release_authorized=false");

  const recoverySubscriberResult=await supabaseAdmin().rpc("powerhub_create_subscriber",{
   p_tenant_id:tenant,p_site_id:site,p_user_id:maker,p_full_name:"CB-A expired review recovery fixture",
   p_phone:"0000000995",p_whatsapp_number:null,p_address:null,p_subscription_type:"residential",
   p_client_operation_id:randomUUID(),p_quota_limit:9999,
  });
  assert.ok(!recoverySubscriberResult.error&&Array.isArray(recoverySubscriberResult.data)&&recoverySubscriberResult.data.length===1);
  const recoverySubscriber=Number(recoverySubscriberResult.data[0].subscriber_id);
  assert.ok(Number.isSafeInteger(recoverySubscriber)&&recoverySubscriber>0);
  const reviewSubscriberResult=await supabaseAdmin().rpc("powerhub_create_subscriber",{
   p_tenant_id:tenant,p_site_id:site,p_user_id:maker,p_full_name:"CB-A browser review-only fixture",
   p_phone:"0000000993",p_whatsapp_number:null,p_address:null,p_subscription_type:"residential",
   p_client_operation_id:randomUUID(),p_quota_limit:9999,
  });
  assert.ok(!reviewSubscriberResult.error&&Array.isArray(reviewSubscriberResult.data)&&reviewSubscriberResult.data.length===1,
   "disposable reconnect subscriber creation");
  const reviewSubscriber=Number(reviewSubscriberResult.data[0].subscriber_id);
  assert.ok(Number.isSafeInteger(reviewSubscriber)&&reviewSubscriber>0);
  const browserReviewSubscriberResult=await supabaseAdmin().rpc("powerhub_create_subscriber",{
   p_tenant_id:tenant,p_site_id:site,p_user_id:maker,p_full_name:"CB-A Chromium persisted review fixture",
   p_phone:"0000000994",p_whatsapp_number:null,p_address:null,p_subscription_type:"residential",
   p_client_operation_id:randomUUID(),p_quota_limit:9999,
  });
  assert.ok(!browserReviewSubscriberResult.error&&Array.isArray(browserReviewSubscriberResult.data)
   &&browserReviewSubscriberResult.data.length===1,"disposable Chromium subscriber creation");
  const browserReviewSubscriber=Number(browserReviewSubscriberResult.data[0].subscriber_id);
  assert.ok(Number.isSafeInteger(browserReviewSubscriber)&&browserReviewSubscriber>0);
  let verificationOnlyReconnectVerified=false;
  let sameCycleRecoveryEvidence;
  const submitReview=async(input:unknown,token?:string,deviceId=offlineDevice,prior=offlineBrowserGrant,recoveryGrant?:typeof offlineBrowserGrant)=>{
   const response=await fetch(origin+"/api/trpc/powerhub.offlineReadings.reconnectReview",{
    method:"POST",headers:{"content-type":"application/json","x-powerhub-device-id":deviceId,...(token?{authorization:"Bearer "+token}:{})},
    body:JSON.stringify({json:{...(input as Record<string,unknown>),grant:prior,...(recoveryGrant?{recoveryGrant}:{})}}),signal:AbortSignal.timeout(15000),
   });
   const body=await response.json();
   return {status:response.status,data:body.result?.data?.json,error:body.error?.json?.data?.code};
  };
  const eligibility=async(input:unknown,token?:string,deviceId=offlineDevice)=>{
   const req=await fetch(origin+"/cba-offline-proof/eligibility?input="+encodeURIComponent(JSON.stringify({json:input})),{
    headers:{"x-powerhub-device-id":deviceId,...(token?{authorization:"Bearer "+token}:{})},
    signal:AbortSignal.timeout(15000),
   });
   const body=await req.json();
   return {status:req.status,data:body.result?.data?.json,error:body.error?.json?.data?.code};
  };
  const committedGrant=async(deviceId:string,accessToken?:string)=>{
   const response=await fetch(origin+"/api/trpc/powerhub.offlineReadings.issue",{
    method:"POST",headers:{"content-type":"application/json","x-powerhub-device-id":deviceId,...(accessToken?{authorization:"Bearer "+accessToken}:{})},
    body:JSON.stringify({json:{siteId:site}}),signal:AbortSignal.timeout(15000),
   });
   const body=await response.json();
   return {status:response.status,data:body.result?.data?.json,error:body.error?.json?.data?.code};
  };
  try{
   assert.equal((await eligibility({siteId:site})).error,"UNAUTHORIZED");
   assert.equal((await eligibility({siteId:site,userId:maker},access)).error,"BAD_REQUEST");
   const valid=await eligibility({siteId:site},access);
   assert.equal(valid.status,200,"disposable offline entitlement and cycle: "+valid.error);
   assert.deepEqual([valid.data?.entitlement?.tenantId,valid.data?.entitlement?.siteId,valid.data?.issueEnabled],[tenant,site,false]);
   assert.ok(valid.data?.entitlement?.entitlementUntil>Math.floor(Date.now()/1000));
   assert.ok(valid.data?.cycle?.key&&Date.parse(valid.data.cycle.startAt)<=Date.parse(valid.data.cycle.asOf)&&Date.parse(valid.data.cycle.endAt)>=Date.parse(valid.data.cycle.asOf));
   assert.deepEqual(Object.keys(valid.data).sort(),["cycle","entitlement","issueEnabled"]);
   assert.equal((await eligibility({siteId:otherSite},access)).error,"FORBIDDEN");
   assert.equal((await eligibility({siteId:site},access,randomUUID())).error,"FORBIDDEN");
   assert.equal((await committedGrant(offlineDevice)).error,"UNAUTHORIZED");
   assert.equal((await committedGrant(randomUUID(),access)).error,"FORBIDDEN");
   const historicalExpiry=offlineClockSeconds();
   const grant=await committedGrant(offlineDevice,access);
   assert.equal(grant.status,200,"authenticated committed offline receipt: "+grant.error);
   assert.deepEqual(Object.keys(grant.data).sort(),["binding","expiresAt","roster","token"]);
   assert.equal(offlineBrowserGrant,undefined,"one successful fixture grant");
   offlineBrowserGrant=grant.data;
   assert.ok(offlineBrowserGrant);
   assert.equal(offlineBrowserGrant.binding.userId,authBody.user.id);
   assert.equal(offlineBrowserGrant.binding.deviceId,offlineDevice);
   assert.equal(offlineBrowserGrant.binding.siteId,site);
   assert.equal(offlineBrowserGrant.binding.tenantId,tenant);
   assert.equal((await verifyOfflineReadingGrant(offlineBrowserGrant.token,keys.publicKey,offlineBrowserGrant.binding,offlineClockSeconds()))?.expiresAt,grant.data.expiresAt);
   assert.equal(await verifyOfflineReadingGrant(offlineBrowserGrant.token,keys.publicKey,{...offlineBrowserGrant.binding,deviceId:randomUUID()},offlineClockSeconds()),null);
   assert.equal(await verifyOfflineReadingGrant(offlineBrowserGrant.token,keys.publicKey,{...offlineBrowserGrant.binding,userPk:offlineBrowserGrant.binding.userPk+1},offlineClockSeconds()),null);
   assert.equal(await verifyOfflineReadingGrant(offlineBrowserGrant.token,keys.publicKey,offlineBrowserGrant.binding,grant.data.expiresAt),null);
   assert.ok(grant.data.expiresAt>offlineClockSeconds()&&grant.data.expiresAt<=offlineClockSeconds()+48*3600);
   // A second database session sees the committed receipt; no token or key is logged.
   const [userId,deviceId,expiry]=(await cloneSql("SELECT user_id,device_id,extract(epoch FROM reserved_until)::bigint FROM powerhub_private.cba_offline_reading_device_fences")).split("|");
   assert.deepEqual([userId,deviceId,Number(expiry)],[authBody.user.id,offlineDevice,grant.data.expiresAt]);
   console.log("PR359_CBA_OFFLINE_AUTH_COMMITTED_GRANT_PASS committed_receipt=true persistent_candidate_storage=true separate_observer=true disposable_key=true wrong_device_denied=true signed_numeric_identity=true exact_expiry_denied=true issuance_enabled=false mounted_local_runtime=true");
   // Synthetic historical grant signed by the disposable test key only.
   // Fresh authorization is the real committed HTTP-issued grant above.
   const historicalIssue=Math.max(Math.ceil(Date.parse(offlineBrowserGrant.binding.cycleStartAt)/1000),historicalExpiry-30);
   assert.ok(historicalIssue<historicalExpiry,"fixture needs one prior second in its current cycle");
   const historicalToken=await signOfflineReadingGrant(keys.privateKey,offlineBrowserGrant.binding,historicalIssue,historicalExpiry);
   const historicalRoster=await signOfflineReadingRoster(keys.privateKey,historicalToken,[recoverySubscriber]);
   const historicalGrant={token:historicalToken,binding:offlineBrowserGrant.binding,expiresAt:historicalExpiry,roster:historicalRoster};
   const recoveryDraft={siteId:site,subscriberId:recoverySubscriber,clientOperationId:randomUUID(),
    readingValue:"319.25",readingAt:new Date((historicalExpiry-1)*1000).toISOString()};
   assert.ok(offlineBrowserGrant.roster.ids.includes(recoverySubscriber));
   assert.equal((await submitReview(recoveryDraft,access,offlineDevice,historicalGrant)).error,"FORBIDDEN");
   assert.equal((await submitReview(recoveryDraft,access,randomUUID(),historicalGrant,offlineBrowserGrant)).error,"FORBIDDEN");
   const recovered=await submitReview(recoveryDraft,access,offlineDevice,historicalGrant,offlineBrowserGrant);
   assert.equal(recovered.status,200,"fresh-grant same-cycle recovery: "+recovered.error);
   assert.equal(recovered.data.status,"pending_review");assert.equal(recovered.data.replayed,false);
   const recoveredReplay=await submitReview(recoveryDraft,access,offlineDevice,historicalGrant,offlineBrowserGrant);
   assert.equal(recoveredReplay.status,200);assert.equal(recoveredReplay.data.replayed,true);
   assert.equal(recoveredReplay.data.readingId,recovered.data.readingId);
   assert.equal((await submitReview({...recoveryDraft,readingValue:"319.26"},access,offlineDevice,historicalGrant,offlineBrowserGrant)).error,"CONFLICT");
   assert.equal(await cloneSql("SELECT count(*),count(*) FILTER (WHERE status='pending_review' AND reading_value=319.25),"+
    "(SELECT count(*) FROM public.invoices WHERE subscriber_id="+recoverySubscriber+
    ") FROM public.meter_readings WHERE subscriber_id="+recoverySubscriber),"1|1|0");
   sameCycleRecoveryEvidence={realAuthenticatedHttp:true,syntheticHistoricalGrant:true,freshCommittedGrant:true,expiredAloneDenied:true,foreignDeviceDenied:true,exactReplay:true,changedPayloadDenied:true,pendingReviewRows:1,invoiceRows:0,crossCycleApproved:false};
   console.log("PR359_CBA_A4_EXPIRED_SAME_CYCLE_RECOVERY_PASS real_authenticated_http=true synthetic_historical_grant=true fresh_committed_grant=true expired_alone_denied=true foreign_device_denied=true exact_replay=true invoices=0");
   // Stop issuing new grants after the durable reservation; existing signed
   // drafts must still be recoverable through real authenticated HTTP.
   delete process.env.POWERHUB_CBA_OFFLINE_PRIVATE_JWK;
   assert.equal((await committedGrant(offlineDevice,access)).error,"PRECONDITION_FAILED");
   const draft={siteId:site,subscriberId:reviewSubscriber,clientOperationId:randomUUID(),
    readingValue:"231.25",readingAt:new Date(offlineClockSeconds()*1000).toISOString()};
   assert.equal((await submitReview(draft)).error,"UNAUTHORIZED");
   assert.equal((await submitReview(draft,access,randomUUID())).error,"FORBIDDEN");
   assert.equal((await submitReview({...draft,siteId:otherSite},access)).error,"FORBIDDEN");
   assert.equal((await submitReview({...draft,subscriberId:Number.MAX_SAFE_INTEGER},access)).error,"FORBIDDEN");
   assert.equal((await submitReview({...draft,offlineInvoiceNumberClaim:{}},access)).error,"BAD_REQUEST");
   const attempts=await Promise.all([submitReview(draft,access),submitReview(draft,access)]);
   assert.ok(attempts.every(r=>r.status===200),"review-only write and retry: "+attempts.map(r=>r.error).join(","));
   assert.deepEqual(attempts.map(r=>r.data.replayed).sort(),[false,true]);
   assert.equal(attempts[0].data.readingId,attempts[1].data.readingId);
   assert.ok(attempts.every(r=>r.data.status==="pending_review"));
   assert.equal((await submitReview({...draft,readingValue:"231.26"},access)).error,"CONFLICT");
   const observed=await cloneSql("SELECT count(*),(SELECT count(*) FROM public.invoices WHERE subscriber_id="+reviewSubscriber+
    ") FROM public.meter_readings WHERE subscriber_id="+reviewSubscriber+" AND status='pending_review' AND reading_value=231.25");
   assert.equal(observed,"1|0","exact concurrent review-only replay, no invoice");
   console.log("PR359_CBA_A4_AUTHENTICATED_REVIEW_RECONNECT_CANDIDATE_PASS real_gotrue=true one_reading=true retry_same_id=true changed_retry_denied=true invoices=0 runtime_enabled=false mounted_local_runtime=true");
   verificationOnlyReconnectVerified=true;
   console.log("PR359_CBA_A4_VERIFICATION_ONLY_RECONNECT_PASS issuance_denied=true real_authenticated_http=true original_grant_valid=true exact_replay=true invoices=0");

  }finally{
   const release=await fetch(origin+"/api/trpc/auth.releaseDevice",{
    method:"POST",headers:{"content-type":"application/json",authorization:"Bearer "+access,"x-powerhub-device-id":offlineDevice},
    body:JSON.stringify({json:null}),signal:AbortSignal.timeout(15000),
   });
   assert.equal((await release.json()).result?.data?.json?.released,true,"disposable preflight device release");
  }
  console.log("PR359_CBA_OFFLINE_AUTH_ELIGIBILITY_HTTP_PASS real_gotrue=true actual_cycle=true unauthenticated_denied=true foreign_site_denied=true competing_device_denied=true issuance_enabled=false");
  assert.ok(offlineBrowserGrant,"browser proof requires the real committed disposable grant");
  assert.ok(offlineBrowserGrant.roster.ids.includes(browserReviewSubscriber),
   "Chromium subscriber must be in authenticated roster");
  const offlineBrowserInput=JSON.stringify({...offlineBrowserGrant,publicKey:await exportJWK(keys.publicKey),
   subscriberId:browserReviewSubscriber});
  const mountedEmail="cba-mounted-field-reader@example.invalid";
  const mountedPassword=process.env.CBA_MOUNTED_FIELD_AUTH_PASSWORD;
  assert.ok(mountedPassword&&mountedPassword.length>=48);
  const {data:mountedReader,error:mountedReaderError}=await supabaseAdmin().from("users")
   .select("auth_user_id").eq("email",mountedEmail).single();
  assert.ok(!mountedReaderError&&mountedReader?.auth_user_id&&strictUuid(mountedReader.auth_user_id));
  const mountedSubject=mountedReader.auth_user_id as string;
  assert.notEqual(mountedSubject,browserFixture.auth_user_id);
  const {data:mountedSubscriberRow,error:mountedSubscriberError}=await supabaseAdmin().from("subscribers")
   .select("id").eq("tenant_id",tenant).eq("site_id",site).eq("phone","0000000996").single();
  assert.ok(!mountedSubscriberError&&mountedSubscriberRow);
  const mountedSubscriber=Number(mountedSubscriberRow.id);
  assert.ok(Number.isSafeInteger(mountedSubscriber)&&mountedSubscriber>0);
  const browser=spawn(process.execPath,["scripts/pr359-canonical/run-built-browser-gate.mjs","--real-local-auth"],{
   stdio:["pipe","inherit","inherit","ipc"],
   env:{
    PATH:process.env.PATH,HOME:process.env.HOME,TMPDIR:process.env.TMPDIR,
    GITHUB_ACTIONS:process.env.GITHUB_ACTIONS,GITHUB_REF:process.env.GITHUB_REF,
    GITHUB_SHA:process.env.GITHUB_SHA,RUNNER_TEMP:process.env.RUNNER_TEMP,
    CBA_BROWSER_APP_ORIGIN:origin,CBA_BROWSER_AUTH_PROXY:process.env.SUPABASE_URL,
    CBA_BROWSER_AUTH_KEY:publicAuthKey,CBA_BROWSER_EMAIL:fixtureEmail,
    CBA_BROWSER_PASSWORD:process.env.CBA_MOBILE_AUTH_PASSWORD,CBA_BROWSER_SUBJECT:browserFixture.auth_user_id,
    CBA_MOUNTED_FIELD_SUBJECT:mountedSubject,CBA_MOUNTED_FIELD_PASSWORD:mountedPassword,
    CBA_MOUNTED_FIELD_SUBSCRIBER:String(mountedSubscriber),
    CBA_BUILT_OWNER_PROOF:"1",CBA_BUILT_OWNER_EMAIL:provisioningEmail,CBA_BUILT_OWNER_PASSWORD:replacementPassword,
    CBA_BUILT_OWNER_SUBJECT:provisionedSubject,
   },
  });
  let persistedReviewVerified=false;
  const completeBrowserReview=async(message:unknown)=>{
   const {draft}=z.object({type:z.literal("cba-cached-review-draft"),draft:offlineFieldReviewDraft}).strict().parse(message);
   assert.deepEqual([draft.siteId,draft.subscriberId,draft.readingValue],[site,browserReviewSubscriber,"123.45"]);
   assert.equal((await submitReview(draft)).error,"UNAUTHORIZED");
   const fresh=await fetch(new URL("/auth/v1/token?grant_type=password",authUpstream),{
    method:"POST",headers:{"content-type":"application/json",apikey:publicAuthKey},
    body:JSON.stringify({email:fixtureEmail,password:offlinePassword}),signal:AbortSignal.timeout(15000),
   });
   assert.equal(fresh.status,200,"fresh GoTrue authentication after cold browser reconnect");
   const signedIn=await fresh.json();
   assert.equal(signedIn.user?.id,browserFixture.auth_user_id);
   const freshAccess=signedIn.access_token;
   assert.ok(typeof freshAccess==="string"&&freshAccess.length>20);
   let receipt: unknown;
   try{
    // The original device is explicitly reacquired via the ordinary online auth
    // gate. Candidate proof cannot submit using only the stored grant.
    assert.equal((await eligibility({siteId:site},freshAccess)).status,200,"reacquire the signed device");
    const first=await submitReview(draft,freshAccess);
    const replay=await submitReview(draft,freshAccess);
    assert.deepEqual([first.status,first.data?.status,first.data?.replayed],[200,"pending_review",false]);
    assert.deepEqual([replay.status,replay.data?.readingId,replay.data?.replayed],[200,first.data?.readingId,true]);
    assert.deepEqual(replay.data,{...draft,readingId:first.data.readingId,status:"pending_review",replayed:true});
    // Model a response lost after commit: only the exact authenticated replay is relayed.
    receipt=replay.data;
    const observed=await cloneSql("SELECT count(*),(SELECT count(*) FROM public.invoices WHERE subscriber_id="+browserReviewSubscriber+
     ") FROM public.meter_readings WHERE subscriber_id="+browserReviewSubscriber+" AND status='pending_review' AND reading_value=123.45");
    assert.equal(observed,"1|0","actual cold IndexedDB draft produced one review reading and no invoice");
   }finally{
    const release=await fetch(origin+"/api/trpc/auth.releaseDevice",{
     method:"POST",headers:{"content-type":"application/json",authorization:"Bearer "+freshAccess,"x-powerhub-device-id":offlineDevice},
     body:JSON.stringify({json:null}),signal:AbortSignal.timeout(15000),
    });
    assert.equal((await release.json()).result?.data?.json?.released,true,"browser reconnect device release");
    offlineBrowserGrant=undefined;
   }
   persistedReviewVerified=true;
   console.log("PR359_CBA_A4_PERSISTED_BROWSER_RECONNECT_PASS cold_indexeddb=true fresh_gotrue=true same_device=true one_reading=true exact_replay=true invoices=0 runtime_enabled=false mounted_local_runtime=true");
   return receipt;
  };
  let mountedArmAt:number|undefined,mountedReceiptSealed=false;
  const mountedReviewState=()=>cloneSql("SELECT count(*),count(*) FILTER (WHERE status='pending_review' AND reading_value=80.25),"+
   "(SELECT count(*) FROM public.invoices WHERE subscriber_id="+mountedSubscriber+
   ") FROM public.meter_readings WHERE subscriber_id="+mountedSubscriber);
  let mountedReplayStage=0;
  const checkMountedReview=async(type:unknown,message:unknown)=>{
   assert.ok(mountedReceiptSealed&&!process.env.POWERHUB_CBA_OFFLINE_PRIVATE_JWK);
   const stages=["cba-mounted-field-still-local","cba-mounted-field-pending-review","cba-mounted-field-replay-verified"] as const;
   assert.ok(mountedReplayStage<stages.length);
   const expected=stages[mountedReplayStage];
   assert.equal(type,expected);
   z.object({type:z.literal(expected)}).strict().parse(message);
   assert.equal(await mountedReviewState(),mountedReplayStage===0?"0|0|0":"1|1|0",
    "mounted fixture must have no write while offline and exactly one pending review after either online attempt");
   mountedReplayStage++;
   return expected+"-ack";
  };
  const mountedFence=()=>cloneSql("SELECT device_id,extract(epoch FROM reserved_until)::bigint "+
   "FROM powerhub_private.cba_offline_reading_device_fences WHERE user_id='"+mountedSubject+"'::uuid");
  const mountedStage=async(message:unknown)=>{
   const parsed=z.discriminatedUnion("type",[
    z.object({type:z.literal("cba-mounted-field-arm")}).strict(),
    z.object({type:z.literal("cba-mounted-field-seal"),deviceId:z.string().uuid()}).strict(),
   ]).parse(message);
   if(parsed.type==="cba-mounted-field-arm"){
    assert.ok(persistedReviewVerified&&mountedArmAt===undefined&&!process.env.POWERHUB_CBA_OFFLINE_PRIVATE_JWK);
    assert.equal(await mountedFence(),"","fresh mounted browser identity has no prior offline fence");
    mountedArmAt=offlineClockSeconds();
    process.env.POWERHUB_CBA_OFFLINE_PRIVATE_JWK=JSON.stringify(await exportJWK(keys.privateKey));
   }else{
    assert.ok(mountedArmAt!==undefined&&!mountedReceiptSealed&&strictUuid(parsed.deviceId));
    delete process.env.POWERHUB_CBA_OFFLINE_PRIVATE_JWK;
    const [device,expiry]= (await mountedFence()).split("|");
    assert.equal(device,parsed.deviceId,"durable fence must belong to the issuing browser device");
    assert.ok(Number(expiry)>offlineClockSeconds()&&Number(expiry)<=mountedArmAt+48*3600+30,
     "mounted fixture reservation must be positive and bounded by the issuance window");
    mountedReceiptSealed=true;
   }
   return parsed.type+"-ack";
  };
  browser.on("message",message=>{
   const type=(message as {type?:unknown}|null)?.type;
   if(type==="cba-mounted-field-arm"||type==="cba-mounted-field-seal"){
    void mountedStage(message).then(type=>{if(browser.connected)browser.send({type,passed:true});},
     ()=>{delete process.env.POWERHUB_CBA_OFFLINE_PRIVATE_JWK;if(browser.connected)browser.send({type:type+"-ack",passed:false});});
    return;
   }
   if(type==="cba-mounted-field-still-local"||type==="cba-mounted-field-pending-review"||type==="cba-mounted-field-replay-verified"){
    void checkMountedReview(type,message).then(type=>{if(browser.connected)browser.send({type,passed:true});},
     ()=>{if(browser.connected)browser.send({type:type+"-ack",passed:false});});
    return;
   }
   void completeBrowserReview(message).then(
    receipt=>{if(browser.connected)browser.send({type:"cba-cached-review-receipt",passed:true,receipt,verificationOnlyReconnectVerified,sameCycleRecoveryEvidence});},
    error=>{
     console.error("Disposable persisted reconnect:",error instanceof Error&&!(error instanceof z.ZodError)?error.message:"invalid IPC payload");
     if(browser.connected)browser.send({type:"cba-cached-review-receipt",passed:false});
    },
   );
  });
  browser.stdin.end(offlineBrowserInput);
  const [browserExit]=await once(browser,"exit");
  assert.equal(browserExit,0,"real local browser auth proof");
  assert.equal(persistedReviewVerified,true,"persisted Chromium draft reconnect was not verified");
  assert.equal(mountedReceiptSealed,true,"mounted browser did not issue a real device-bound grant");
  assert.equal(process.env.POWERHUB_CBA_OFFLINE_PRIVATE_JWK,undefined,"disposable key must be withdrawn before offline capture");
  assert.equal(mountedReplayStage,3,"mounted browser reconnect did not complete all database verification stages");
  assert.equal(await mountedReviewState(),"1|1|0","mounted draft must leave one review row and no invoice");
  // After all reading/application checks, exercise the real settlement
  // lifecycle on the disposable clone only, through the same protected API.
  const createSettlement={...settlementScope,actualCash:222,notes:"Disposable CB-A reconciliation lifecycle"};
  const draftResult=await invoke("settlements.create",createSettlement,"POST",maker);
  assert.equal(draftResult.status,200,"settlement draft: "+draftResult.error);
  const settlementId=draftResult.data?.id;
  assert.ok(Number.isSafeInteger(settlementId)&&settlementId>0);
  const listSettlement=async()=>{
   const rows=await invoke("settlements.list",{siteId:site},"GET",checker);
   assert.equal(rows.status,200,"persisted settlement list: "+rows.error);
   assert.equal(rows.data?.length,2,"only stale and current settlement for the fixture site");
   assert.deepEqual(rows.data.find((row:{id:number})=>row.id===priorSettlementId),priorSnapshot);
   const row=rows.data.find((candidate:{id:number})=>candidate.id===settlementId);
   assert.ok(row,"current settlement not found");
   assert.deepEqual([row.id,row.tenantId,row.siteId,row.createdByUserId],[settlementId,tenant,site,maker]);
   assert.deepEqual([Number(row.totalCollected),Number(row.bookProfit),Number(row.bookCashBalance),
    Number(row.actualCash),Number(row.difference),row.ledgerReconciliationStatus],[0,0,223,222,-1,"reconciled"]);
   assert.deepEqual(row.ledgerBreakdown.cashBreakdown,correctionCash.cashBreakdown);
   assert.equal(row.ledgerBreakdown.reconciliation.issueCount,0);
   assert.equal(Object.hasOwn(row.ledgerBreakdown,"sourceFingerprint"),false);
   return row;
  };
  const draft=await listSettlement();
  assert.deepEqual([draft.status,draft.approvedByUserId,draft.lockedAt],["draft",null,null]);
  const setStatus=(status:"submitted"|"approved"|"locked",actor:number,targetSite=site)=>
   invoke("settlements.setStatus",{siteId:targetSite,settlementId,status},"POST",actor);
  assert.equal((await setStatus("approved",checker)).error,"BAD_REQUEST","no approval before submission");
  assert.equal((await setStatus("submitted",visibilityActor)).error,"FORBIDDEN");
  assert.equal((await setStatus("submitted",visibilityActor,otherSite)).error,"NOT_FOUND");
  for(const [status,actor] of [["submitted",maker],["approved",checker],["locked",checker]] as const){
   if(status==="approved") assert.equal((await setStatus(status,maker)).error,"FORBIDDEN","no self-approval");
   const competing=await Promise.all([setStatus(status,actor),setStatus(status,actor)]);
   for(const changed of competing) assert.equal(changed.status,200,status+": "+changed.error);
   const persisted=await listSettlement();
   assert.deepEqual([persisted.status,persisted.approvedByUserId,Boolean(persisted.lockedAt)],
    [status,status==="submitted"?null:checker,status==="locked"]);
   assert.deepEqual(persisted.ledgerBreakdown,draft.ledgerBreakdown,"immutable original snapshot");
   assert.equal((await setStatus(status,actor)).status,200,"immediate exact replay "+status);
   assert.deepEqual(await listSettlement(),persisted,"replay must not update persisted row");
  }
  assert.equal((await setStatus("submitted",maker)).error,"BAD_REQUEST","locked row is immutable");
  assert.equal((await invoke("settlements.create",createSettlement,"POST",maker)).error,"BAD_REQUEST","locked period cannot overlap");
  // A response lost before settlement closed may be retried afterwards.
  // Verify the exact committed result without allowing any new posting or audit.
  const correctionWriteCounts=async()=>Promise.all(
   (["payments","account_transactions","financial_gl_entries","audit_logs"] as const).map(async table=>{
    const result=await supabaseAdmin().from(table).select("id",{count:"exact",head:true})
     .eq("tenant_id",tenant).eq("site_id",site);
    assert.ok(!result.error&&Number.isSafeInteger(result.count),"locked replay count for "+table);
    return result.count;
   })
  );
  const countsBeforeLockedReplay=await correctionWriteCounts();
  for(const {kind,approval,expected,operationId} of fresh){
   const original=postingResults.find(row=>row.operationId===operationId);
   assert.ok(original,"missing original committed correction");
   const replay=await invoke("approve",approval,"POST",checker);
   assert.equal(replay.status,200,kind+" exact approval retry after settlement lock");
   assert.deepEqual([replay.data?.operationId,replay.data?.status,replay.data?.replayed,
    replay.data?.accountingCertification],[operationId,expected,true,"NOT_CERTIFIED"]);
   assert.equal(replay.data?.[kind==="receipt"?"refundGLEntryId":kind==="refund"?"recoveryGLEntryId":"glEntryId"],original.entryId);
  }
  assert.deepEqual(await correctionWriteCounts(),countsBeforeLockedReplay,"locked correction replays cannot post or audit again");
  assert.deepEqual((await listSettlement()).ledgerBreakdown,draft.ledgerBreakdown);
  console.log("PR359_CBA_RESTORED_TRPC_CORRECTION_REPLAY_AFTER_SETTLEMENT_LOCK_PASS families=3 original_entries=true counts_unchanged=true");
  // Exercise the actual BEFORE UPDATE guards, not just the settlement API.
  // Moving a completed receipt out of the locked window still changes the
  // old snapshot; moving its cash transaction before the start also changes
  // the opening balance. Use reads by exact fixture key on both sides.
  const receiptId=sourceIds[0];
  const receipt=()=>supabaseAdmin().from("payments").select("id,amount,status,paid_at")
   .eq("tenant_id",tenant).eq("site_id",site).eq("id",receiptId).single();
  const cashEntry=()=>supabaseAdmin().from("account_transactions").select("id,amount,occurred_at")
   .eq("tenant_id",tenant).eq("site_id",site).eq("related_payment_id",receiptId).single();
  const [receiptBefore,cashBefore]=await Promise.all([receipt(),cashEntry()]);
  assert.ok(!receiptBefore.error&&receiptBefore.data?.status==="completed","completed receipt fixture missing");
  assert.ok(!cashBefore.error&&cashBefore.data,"cash movement fixture missing");
  for(const timestamp of [receiptBefore.data.paid_at,cashBefore.data.occurred_at]){
   const time=Date.parse(timestamp);
   assert.ok(time>=Date.parse(settlementDates.periodStart)&&time<=Date.parse(settlementDates.periodEnd));
  }
  const lockedWriteResults=await Promise.all([
   supabaseAdmin().from("payments").update({paid_at:new Date(now+2*day).toISOString()})
    .eq("tenant_id",tenant).eq("site_id",site).eq("id",receiptId).select("id").single(),
   supabaseAdmin().from("account_transactions").update({occurred_at:new Date(now-63*day).toISOString()})
    .eq("tenant_id",tenant).eq("site_id",site).eq("id",cashBefore.data.id).select("id").single(),
  ]);
  for(const result of lockedWriteResults){
   assert.equal(result.error?.code,"P0001",result.error?.message??"source update unexpectedly committed");
   assert.equal(result.error?.message,"FINANCIAL_PERIOD_LOCKED");
   assert.equal(result.data,null);
  }
  const [receiptAfter,cashAfter]=await Promise.all([receipt(),cashEntry()]);
  assert.ok(!receiptAfter.error&&!cashAfter.error);
  assert.deepEqual(receiptAfter.data,receiptBefore.data);
  assert.deepEqual(cashAfter.data,cashBefore.data);
  console.log("PR359_CBA_RESTORED_SETTLEMENT_LOCKED_SOURCE_BOUNDARY_PASS completed_receipt_reschedule_denied=true opening_cash_rewrite_denied=true unchanged=true");
  const {data:audits,error:auditError}=await supabaseAdmin().from("audit_logs").select("user_id,action,after_data")
   .eq("tenant_id",tenant).eq("site_id",site).eq("entity_type","financial_settlement").eq("entity_id",String(settlementId))
   .order("id",{ascending:true});
  assert.ok(!auditError&&audits,"settlement audit not resolved");
  assert.deepEqual(audits.map(a=>[Number(a.user_id),a.action,a.after_data?.status]),
   [[maker,"create",undefined],[maker,"status_change","submitted"],[checker,"status_change","approved"],[checker,"status_change","locked"]]);
  assert.deepEqual([Number(audits[0].after_data.bookCashBalance),Number(audits[0].after_data.actualCash),Number(audits[0].after_data.difference)],[223,222,-1]);
  assert.deepEqual((await invoke(settlementProcedure,settlementScope,"GET",checker)).data,correctionCash);
  assert.deepEqual((await invoke(glProcedure,glScope,"GET",checker)).data,gl);
  // A separate synthetic tenant keeps the exact correction/reconciliation counts
  // intact. The receipt below uses the mounted application procedure, not a direct RPC.
  // Actual local Auth owner for the read-only pinned transport; the clone
  // mirrors only its verified identity and never receives an Auth password.
  const quickMakerEmail="cba-quick-maker@example.invalid";
  const quickMakerPassword=randomBytes(36).toString("base64url");
  const quickAuthCreate=await fetch(new URL("/auth/v1/admin/users",authUpstream),{
   method:"POST",redirect:"error",signal:AbortSignal.timeout(10000),
   headers:{"content-type":"application/json",apikey:authAdminKey,authorization:"Bearer "+authAdminKey},
   body:JSON.stringify({email:quickMakerEmail,password:quickMakerPassword,email_confirm:true,user_metadata:{name:"CB-A Quick Maker"}}),
  });
  assert.ok(quickAuthCreate.ok,"local quick-receipt Auth fixture creation");
  const quickAuthIdentity=await quickAuthCreate.json();
  assert.ok(typeof quickAuthIdentity.id==="string"&&strictUuid(quickAuthIdentity.id)&&quickAuthIdentity.email===quickMakerEmail);
  // The application-only baseline intentionally omits the historical managed
  // Auth trigger. Prove the real explicit bootstrap instead of inserting a
  // profile by hand, using the same disposable quick-receipt identity/device.
  assert.equal(await cloneSql("SELECT count(*) FROM pg_trigger WHERE tgrelid='auth.users'::regclass AND tgname='on_auth_user_created_powerhub'"),"0");
  await cloneSql(`INSERT INTO auth.users(id,email,aud,role) VALUES('${quickAuthIdentity.id}'::uuid,'cba-quick-maker@example.invalid','authenticated','authenticated')`);
  const quickProfileCount=()=>cloneSql(`SELECT count(*) FROM public.users WHERE auth_user_id='${quickAuthIdentity.id}'::uuid`);
  assert.equal(await quickProfileCount(),"0");
  const signed=await fetch(new URL("/auth/v1/token?grant_type=password",authUpstream),{
   method:"POST",redirect:"error",signal:AbortSignal.timeout(15000),
   headers:{"content-type":"application/json",apikey:publicAuthKey},
   body:JSON.stringify({email:quickMakerEmail,password:quickMakerPassword}),
  });
  assert.equal(signed.status,200,"actual local quick-receipt owner sign-in");
  const signedOwner=await signed.json();
  assert.ok(typeof signedOwner.access_token==="string"&&signedOwner.user?.id===quickAuthIdentity.id);
  const quickBootstrapRead=async(route:string)=>{
   const response=await fetch(new URL("/api/trpc/"+route,origin),{headers:{"x-powerhub-device-id":device,authorization:"Bearer "+signedOwner.access_token},signal:AbortSignal.timeout(15000)});
   const payload=await response.json();return {status:response.status,data:payload.result?.data?.json,error:payload.error?.json?.data?.code};
  };
  const beforeBootstrap=await quickBootstrapRead("powerhub.sites.list");
  assert.equal(beforeBootstrap.error,"INTERNAL_SERVER_ERROR","ordinary read cannot bootstrap a missing app profile");
  assert.equal(await quickProfileCount(),"0");
  const firstBootstrap=await quickBootstrapRead("auth.me");
  assert.equal(firstBootstrap.status,200,"explicit profile bootstrap");
  assert.deepEqual([firstBootstrap.data?.openId,firstBootstrap.data?.role,firstBootstrap.data?.platformRole,firstBootstrap.data?.accountStatus],[quickAuthIdentity.id,"user",null,"active"]);
  assert.equal(await quickProfileCount(),"1");
  assert.equal(await cloneSql(`SELECT count(*) FROM public.tenant_members m JOIN public.users u ON u.id=m.user_id WHERE u.auth_user_id='${quickAuthIdentity.id}'::uuid`),"0");
  const profileHash=()=>cloneSql(`SELECT encode(sha256(convert_to(to_jsonb(u)::text,'UTF8')),'hex') FROM public.users u WHERE u.auth_user_id='${quickAuthIdentity.id}'::uuid`);
  const firstHash=await profileHash();assert.match(firstHash,/^[a-f0-9]{64}$/);
  const replayBootstrap=await quickBootstrapRead("auth.me");
  assert.equal(replayBootstrap.status,200);assert.equal(replayBootstrap.data?.id,firstBootstrap.data?.id);assert.equal(await profileHash(),firstHash);assert.equal(await quickProfileCount(),"1");
  assert.equal((await quickBootstrapRead("admin.rolePolicies")).error,"FORBIDDEN");
  console.log("PR359_CBA_AUTH_PROFILE_NO_TRIGGER_BOOTSTRAP_PASS ordinary_read_no_write=true exact_one_profile=true same_subject_replay=true least_privileged=true hosted=false");
  const quickFixture=await cloneSql(`
   DO $quick_fixture$
   DECLARE t bigint; s bigint; other_s bigint; a bigint; pkg text;
    maker_auth uuid:='${quickAuthIdentity.id}'::uuid; checker_auth uuid:=gen_random_uuid();
    quick_maker bigint; quick_checker bigint;
   BEGIN
    SELECT package_code INTO STRICT pkg FROM public.tenants WHERE id=${tenant};
    INSERT INTO public.tenants(name,slug,status,package_code)
    VALUES('CB-A Quick Deposit','cba-quick-deposit-fixture','active',pkg) RETURNING id INTO t;
    INSERT INTO public.sites(tenant_id,name,code,status)
    VALUES(t,'CB-A Quick Deposit Local','CBA-QD-LOCAL','active') RETURNING id INTO s;
    INSERT INTO public.sites(tenant_id,name,code,status)
    VALUES(t,'CB-A Quick Deposit Other','CBA-QD-OTHER','active') RETURNING id INTO other_s;
    INSERT INTO public.tenant_subscriptions(tenant_id,package_code,status,billing_cycle,started_at,ends_at,
     auto_renew,renewal_count,trial_duration_days,trial_enabled,trial_ends_at)
    VALUES(t,pkg,'active','monthly',now()-interval '1 day',now()+interval '20 days',false,0,NULL,false,NULL);
    INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status,limit_mode,manual_limit)
    VALUES(t,'subscriber_management','enabled','unlimited',NULL);
    INSERT INTO auth.users(id,email,aud,role) VALUES
     (checker_auth,'cba-quick-checker@example.invalid','authenticated','authenticated');
    INSERT INTO public.users(auth_user_id,name,email,role,account_status) VALUES
     (checker_auth,'CB-A Quick Reviewer','cba-quick-checker@example.invalid','user','active')
    ON CONFLICT(auth_user_id) DO NOTHING;
    SELECT id INTO STRICT quick_maker FROM public.users WHERE auth_user_id=maker_auth;
    SELECT id INTO STRICT quick_checker FROM public.users WHERE auth_user_id=checker_auth;
    INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status)
    VALUES(t,quick_maker,'owner',true,'active'),(t,quick_checker,'owner',true,'active');
    INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active)
    VALUES(t,'CB-A Quick Branch Cash','cash',0,'#64748b',true) RETURNING id INTO a;
    INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(t,a,s);
    INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active)
    VALUES(t,'CB-A Quick Other Cash','cash',0,'#64748b',true) RETURNING id INTO a;
    INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(t,a,other_s);
    INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active)
    VALUES(t,'CB-A Quick Shared Wallet','jawwal_pay',0,'#64748b',true),
          (t,'CB-A Quick Inactive Cash','cash',0,'#64748b',false);
   END $quick_fixture$;
   SET LOCAL ROLE service_role;
   DO $quick_subscriber$
   DECLARE t bigint; quick_maker bigint; s record; sub record;
   BEGIN
    SELECT id INTO STRICT t FROM public.tenants WHERE slug='cba-quick-deposit-fixture';
    SELECT id INTO STRICT quick_maker FROM public.users WHERE email='cba-quick-maker@example.invalid';
    FOR s IN SELECT id,code FROM public.sites WHERE tenant_id=t ORDER BY id LOOP
     SELECT * INTO STRICT sub FROM public.powerhub_create_subscriber(t,s.id,quick_maker,'CB-A Quick Subscriber',
      CASE WHEN s.code='CBA-QD-LOCAL' THEN '0000000961' ELSE '0000000962' END,
      NULL,NULL,'residential',gen_random_uuid(),9999);
     IF sub.subscriber_id IS NULL OR sub.replayed IS DISTINCT FROM false THEN
      RAISE EXCEPTION 'CB_A_QUICK_DEPOSIT_SUBSCRIBER';
     END IF;
    END LOOP;
   END $quick_subscriber$;
   RESET ROLE;
   SELECT t.id,
    (SELECT id FROM public.sites WHERE tenant_id=t.id AND code='CBA-QD-LOCAL'),
    (SELECT id FROM public.subscribers WHERE tenant_id=t.id AND phone='0000000961'),
    (SELECT id FROM public.subscribers WHERE tenant_id=t.id AND phone='0000000962'),
    (SELECT id FROM public.company_accounts WHERE tenant_id=t.id AND name='CB-A Quick Branch Cash'),
    (SELECT id FROM public.company_accounts WHERE tenant_id=t.id AND name='CB-A Quick Other Cash'),
    (SELECT id FROM public.company_accounts WHERE tenant_id=t.id AND name='CB-A Quick Shared Wallet'),
    (SELECT id FROM public.company_accounts WHERE tenant_id=t.id AND name='CB-A Quick Inactive Cash'),
    (SELECT id FROM public.users WHERE email='cba-quick-maker@example.invalid'),
    (SELECT id FROM public.users WHERE email='cba-quick-checker@example.invalid')
   FROM public.tenants t WHERE t.slug='cba-quick-deposit-fixture';
  `);
  const quickIds=quickFixture.split("|").map(Number);
  assert.equal(quickIds.length,10);
  assert.ok(quickIds.every(id=>Number.isSafeInteger(id)&&id>0));
  const [quickTenant,quickSite,quickSubscriber,otherSubscriber,quickCash,otherCash,quickWallet,inactiveCash,quickMaker,quickChecker]=quickIds;
  // Exercise supplemental intent DDL and receipt lifecycle in the already-guarded
  // disposable clone; the locks, inserted receipt, and DDL all roll back together.
  const intentSql=readFileSync(new URL("./pr359-cba-quick-deposit-intent-local.sql",import.meta.url),"utf8");
  const intentState=readFileSync(new URL("./pr359-cba-quick-deposit-intent-state-test.sql",import.meta.url),"utf8");
  assert.match(intentSql,/^-- Experimental quick-deposit protocol/);
  const stateBlock=/^DO \$test\$\n[\s\S]+?^\$test\$;$/m.exec(intentState)?.[0];
  assert.ok(stateBlock,"intent rollback test block missing");
  assert.doesNotMatch(intentSql,/^(BEGIN|COMMIT|ROLLBACK);\s*$/mi);
  const bindings={tenant:quickTenant,site:quickSite,actor:quickMaker,other_actor:quickChecker,subscriber:quickSubscriber,account:quickCash};
  const vars=Object.entries(bindings).map(([key,value])=>"SELECT pg_catalog.set_config('cba.fixture."+key+"','"+value+"',true);").join("\n");
  await cloneSql(intentSql+"\n"+vars+"\n"+stateBlock,{rollback:true});
  assert.equal(await cloneSql(`SELECT to_regclass('private.cba_quick_deposit_intents') IS NULL
   AND to_regprocedure('public.powerhub_cba_quick_deposit_intent(bigint,bigint,bigint,uuid,text,jsonb)') IS NULL
   AND NOT EXISTS (SELECT 1 FROM public.payments WHERE tenant_id=${quickTenant} AND site_id=${quickSite})
   AND NOT EXISTS (SELECT 1 FROM public.account_transactions WHERE tenant_id=${quickTenant})
   AND NOT EXISTS (SELECT 1 FROM public.subscriber_balance_ledger WHERE tenant_id=${quickTenant})
   AND NOT EXISTS (SELECT 1 FROM public.offline_sync_operations WHERE tenant_id=${quickTenant} AND operation_type='security_deposit_receipt')`),"t");
  console.log("PR359_CBA_QUICK_DEPOSIT_INTENT_STATE_PASS rollback=true distinct_actor=true");
  const legacyFence=readFileSync(new URL("./pr359-cba-quick-deposit-legacy-fence-local.sql",import.meta.url),"utf8");
  const legacyFenceTest=readFileSync(new URL("./pr359-cba-quick-deposit-legacy-fence-test.sql",import.meta.url),"utf8");
  const throughPrivate=intentSql.replace(
    "FROM public.powerhub_record_security_deposit_receipt(",
    "FROM private.cba_post_security_deposit_receipt(");
  assert.notEqual(throughPrivate,intentSql,"candidate private receipt implementation pin changed");
  assert.equal((throughPrivate.match(/FROM private\.cba_post_security_deposit_receipt\(/g)??[]).length,1);
  const publicReceiptCatalog=`SELECT pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(pg_catalog.to_jsonb(p)::text,'UTF8')),'hex') FROM pg_catalog.pg_proc p
    WHERE p.oid='public.powerhub_record_security_deposit_receipt(bigint,bigint,bigint,bigint,text,numeric,bigint,text,text,uuid)'::regprocedure`;
  const originalReceiptCatalog=await cloneSql(publicReceiptCatalog);
  assert.ok(originalReceiptCatalog);
  await cloneSql(legacyFence+"\n"+throughPrivate+"\n"+vars+"\n"+legacyFenceTest,{rollback:true});
  assert.equal(await cloneSql(publicReceiptCatalog),originalReceiptCatalog,"public receipt body, ACL and metadata survive overlay rollback");
  assert.equal(await cloneSql(`SELECT to_regclass('private.cba_quick_deposit_intents') IS NULL
    AND to_regprocedure('private.cba_post_security_deposit_receipt(bigint,bigint,bigint,bigint,text,numeric,bigint,text,text,uuid)') IS NULL
    AND NOT EXISTS (SELECT 1 FROM public.payments WHERE tenant_id=${quickTenant})
    AND NOT EXISTS (SELECT 1 FROM public.account_transactions WHERE tenant_id=${quickTenant})
    AND NOT EXISTS (SELECT 1 FROM public.subscriber_balance_ledger WHERE tenant_id=${quickTenant})`),"t");
  assert.equal(await cloneSql(`SELECT NOT EXISTS (
    SELECT 1 FROM public.subscribers WHERE tenant_id=${quickTenant} AND phone='0590000982'
  )`),"t","signup composite witness leaves no subscriber");
  console.log("PR359_CBA_QUICK_DEPOSIT_LEGACY_FENCE_PASS rollback=true exact_replay=true");
  console.log("PR359_CBA_SIGNUP_COMPOSITE_UNDER_QUICK_FENCE_PASS exact_replay=true one_receipt=true no_messages=true rollback=true reserved_namespace_denied=true");

  // Hold exactly the scoped advisory lock on an independent backend. The
  // waiter installs the supplemental DDL and runs the real RPC in its own
  // rollback transaction, so no schema or intent is published to the clone.
  const actorLockExpr="pg_catalog.hashtextextended('cba-quick-deposit-actor:"+
    quickTenant+":"+quickSite+":"+quickMaker+"',0)";
  const waiterId=randomUUID();
  assert.ok(strictUuid(waiterId));
  const waitTag="cba-intent-block-"+waiterId,holdTag="cba-intent-hold-"+waiterId;
  const holder=spawn("docker",["--host","unix:///var/run/docker.sock","exec","-i",dbId,
    "psql","-X","-w","-h","/var/run/postgresql","-U","postgres","-d","pr359_runtime_integration_test",
    "-qAt","-v","ON_ERROR_STOP=1"],{stdio:["pipe","pipe","pipe"]});
  let holderFailed=false;
  holder.on("error",()=>{holderFailed=true;});
  holder.stdin.on("error",()=>{holderFailed=true;});
  holder.stderr.resume();
  holder.stdout.resume();
  const holderDone=new Promise<number|null>(resolve=>holder.once("close",resolve));
  async function until<T>(read:()=>Promise<T|null>, label:string):Promise<T>{
    const deadline=Date.now()+3000;
    do {
      const value=await read();
      if(value!==null)return value;
      await new Promise(resolve=>setTimeout(resolve,25));
    } while(Date.now()<deadline);
    throw new Error(label);
  }
  let waiter:Promise<{ok:boolean,value?:string}>|undefined;
  try{
    holder.stdin.write("BEGIN; SET LOCAL idle_in_transaction_session_timeout='9s';"+
      "DO $guard$ BEGIN IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres' OR"+
      " current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()"+
      " THEN RAISE EXCEPTION 'CBA_INTENT_RACE_DISPOSABLE_ONLY'; END IF; END $guard$;"+

      " SELECT pg_catalog.set_config('application_name','"+holdTag+"',true);"+
      " SELECT pg_catalog.pg_advisory_xact_lock("+actorLockExpr+");\n");
    const holderPid=await until(async()=>{
      assert.ok(!holderFailed,"actor lock holder process failed");
      const pid=await cloneSql("SELECT DISTINCT a.pid FROM pg_catalog.pg_stat_activity a JOIN pg_catalog.pg_locks l ON l.pid=a.pid"+
       " WHERE a.application_name='"+holdTag+"' AND l.locktype='advisory' AND l.granted");
      return /^[1-9][0-9]*$/.test(pid)?pid:null;
    },"scoped actor lock holder never acquired");
    waiter=cloneSql("SELECT pg_catalog.set_config('application_name','"+waitTag+"',true);\n"+intentSql+
      "\nSET LOCAL ROLE service_role; SELECT outcome FROM public.powerhub_cba_quick_deposit_intent("+
      quickTenant+","+quickSite+","+quickMaker+",'"+waiterId+"'::uuid,'enroll',"+
      "pg_catalog.jsonb_build_object('subscriberId',"+quickSubscriber+",'accountId',"+quickCash+",'amount',1.13,'method','cash'))",
      {rollback:true}).then(value=>({ok:true,value}),()=>({ok:false}));
    await until(async()=>await cloneSql(
      "SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_stat_activity a JOIN pg_catalog.pg_locks l ON l.pid=a.pid"+
      " WHERE a.application_name='"+waitTag+"' AND l.locktype='advisory' AND NOT l.granted"+
      " AND "+holderPid+"::int=ANY(pg_catalog.pg_blocking_pids(a.pid)))")==="t"?true:null,
      "different operation UUID did not wait on the exact actor backend");
    holder.stdin.end("ROLLBACK;\n");
    assert.equal(await holderDone,0);
    const result=await waiter;
    assert.ok(result.ok&&result.value?.split("\n").at(-1)==="enrolled","intent waiter did not resume");
    assert.equal(await cloneSql("SELECT to_regclass('private.cba_quick_deposit_intents') IS NULL"),"t");
    console.log("PR359_CBA_QUICK_DEPOSIT_ACTOR_SCOPE_LOCK_PASS exact_backend=true rollback=true");
  }finally{
    if(!holder.stdin.destroyed&&!holder.stdin.writableEnded)holder.stdin.end("ROLLBACK;\n");
    await holderDone;
    if(waiter)await waiter;
  }
  // Use separate single-tenant actors: the mutation retention guard refuses
  // ambiguous memberships before the procedure's typed input is available.
  const quickActors=await supabaseAdmin().from("users").select("id,auth_user_id,email,role,account_status,platform_role")
   .in("id",[quickMaker,quickChecker]);
  assert.ok(!quickActors.error&&quickActors.data?.length===2,"quick receipt fixture actors not resolved");
  for(const actor of quickActors.data){
   const id=Number(actor.id);
   assert.ok(!profiles.has(id)&&strictUuid(actor.auth_user_id));
   assert.deepEqual([actor.email,actor.role,actor.account_status,actor.platform_role],[
    id===quickMaker?"cba-quick-maker@example.invalid":"cba-quick-checker@example.invalid","user","active",null,
   ]);
   const at=new Date();
   profiles.set(id,{id,openId:actor.auth_user_id,name:null,email:actor.email,loginMethod:null,role:"user",platformRole:null,
    accountStatus:"active",mustChangePassword:false,temporaryPasswordIssuedAt:null,createdAt:at,updatedAt:at,lastSignedIn:at});
  }
  const quickScope={siteId:quickSite};
  // One socket-bound database transaction spans all deliberate loopback HTTP
  // requests. Supplemental DDL and all financial writes roll back together.
  const lifecycle=spawn("docker",["--host","unix:///var/run/docker.sock","exec","-i",dbId,
   "psql","-X","-w","-h","/var/run/postgresql","-U","postgres","-d","pr359_runtime_integration_test","-qAt","-v","ON_ERROR_STOP=1"],
   {stdio:["pipe","pipe","pipe"]});
  let lifecycleOut="",lifecycleFailed=false,requestInFlight=false,lifecycleCount=0;
  lifecycle.on("error",()=>{lifecycleFailed=true;});
  lifecycle.stdin.on("error",()=>{lifecycleFailed=true;});
  lifecycle.stdout.setEncoding("utf8").on("data",chunk=>{lifecycleOut+=chunk;});
  lifecycle.stderr.resume();
  const lifecycleDone=new Promise<number|null>(resolve=>lifecycle.once("close",resolve));
  async function lifecyclePacket(sql:string){
   assert.ok(!requestInFlight,"disposable lifecycle connection does not multiplex HTTP requests");
   requestInFlight=true;
   const tag="CBA_INTENT_HTTP_"+(++lifecycleCount)+":";
   lifecycle.stdin.write("SELECT '"+tag+"'||("+sql+")::text;\n");
   try{
    return await until(async()=>{
     assert.ok(!lifecycleFailed,"disposable lifecycle connection failed");
     const line=lifecycleOut.split("\n").slice(0,-1).find(x=>x.startsWith(tag));
     return line===undefined?null:JSON.parse(line.slice(tag.length)) as unknown;
    },"disposable lifecycle SQL response missing");
   }finally{requestInFlight=false;}
  }
  try{
   lifecycle.stdin.write("BEGIN; SET LOCAL idle_in_transaction_session_timeout='25s'; SET LOCAL statement_timeout='6s';"+
    "DO $guard$ BEGIN IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres' OR"+
    " current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()"+
    " THEN RAISE EXCEPTION 'CBA_INTENT_LIFECYCLE_DISPOSABLE_ONLY'; END IF; END $guard$;\n"+
    legacyFence+"\n"+throughPrivate+"\nSET LOCAL ROLE service_role;\n");
   assert.equal(await lifecyclePacket("'true'::jsonb"),true);
   const lifecycleRevision=process.env.GITHUB_SHA;
   assert.ok(lifecycleRevision&&/^[a-f0-9]{40}$/.test(lifecycleRevision));
   const readyScope={tenantId:quickTenant,siteId:quickSite};
   let readiness:Parameters<typeof chooseQuickDepositWriter>[3]=null;
   recoveryTransport=async args=>{
    assert.equal(args.p_tenant_id,quickTenant);
    assert.equal(args.p_site_id,quickSite);
    assert.equal(args.p_user_id,quickMaker);
    assert.ok(["enroll","submit","cancel","pending","ack"].includes(args.p_action));
    assert.ok(args.p_operation_id===null||strictUuid(args.p_operation_id));
    const operation=args.p_operation_id===null?"NULL":"'"+args.p_operation_id+"'::uuid";
    const body=args.p_receipt_input===null?"NULL":"pg_catalog.convert_from(pg_catalog.decode('"+
      Buffer.from(JSON.stringify(args.p_receipt_input),"utf8").toString("hex")+"','hex'),'UTF8')::jsonb";
    const mode=chooseQuickDepositWriter("intent",{tenantId:args.p_tenant_id,siteId:args.p_site_id},lifecycleRevision,readiness);
    return runSelectedQuickDepositWriter(mode,async()=>{throw Error("Legacy writer is unavailable in the intent fixture");},async()=>{
     const data=await lifecyclePacket("SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(p)) "+
      "FROM public.powerhub_cba_quick_deposit_intent("+quickTenant+","+quickSite+","+quickMaker+","+operation+",'"+
      args.p_action+"',"+body+") p");
     return {data,error:null};
    });
   };
   const first=randomUUID(),second=randomUUID();
   const draft={subscriberId:quickSubscriber,accountId:quickCash,amount:1.13,method:"cash"};
   const cmd=(action:string,operationId:string,input?:typeof draft)=>
    invoke("quickRecoveryProof."+action,{...quickScope,operationId,...(input?{input}:{})},"POST",quickMaker);
   const beforeAdmission=lifecycleCount;
   assert.ok((await cmd("enroll",first,draft)).error,"missing readiness must reject enrollment");
   assert.equal(lifecycleCount,beforeAdmission,"blocked HTTP request must not reach either writer");
   // The sealed one-socket fixture has no other writer. Verify the local
   // installed overlay and no legacy payment before admitting intent here.
   assert.equal(await lifecyclePacket(`SELECT to_jsonb(
    current_user='service_role'
    AND to_regprocedure('private.cba_post_security_deposit_receipt(bigint,bigint,bigint,bigint,text,numeric,bigint,text,text,uuid)') IS NOT NULL
    AND position('CBA_LEGACY_QUICK_DEPOSIT_REPLAY_ONLY' IN pg_get_functiondef(
      'public.powerhub_record_security_deposit_receipt(bigint,bigint,bigint,bigint,text,numeric,bigint,text,text,uuid)'::regprocedure))>0
    AND NOT EXISTS (SELECT 1 FROM public.payments WHERE tenant_id=${quickTenant})
   )`),true);
   readiness={...readyScope,fenceRevision:lifecycleRevision,legacyReplayOnly:true,
    legacyWritersDrained:true,unresolvedLegacyReceipts:0}; // This disposable fixture, not a production probe.
   assert.equal((await cmd("enroll",first,draft)).data?.outcome,"enrolled");
   assert.deepEqual((await invoke("quickRecoveryProof.pending",quickScope,"GET",quickMaker)).data,{outcome:"enrolled",operationId:first});
   assert.equal((await cmd("cancel",first)).data?.outcome,"cancelled");
   assert.equal((await cmd("submit",first)).data?.outcome,"cancelled");
   assert.equal((await cmd("enroll",second,draft)).data?.outcome,"enrolled");
   // Model a client losing the committed response after headers; deliberately
   // never decode it. Recovery must locate the receipt by the enrolled intent.
   const discarded=await fetch(origin+"/trpc/quickRecoveryProof.submit",{
    method:"POST",headers:{"content-type":"application/json","x-powerhub-device-id":device,"x-cba-fixture-user":String(quickMaker)},
    body:JSON.stringify({json:{...quickScope,operationId:second}}),signal:AbortSignal.timeout(15000),
   });
   assert.equal(discarded.status,200);
   await discarded.body?.cancel();
   const posted=await invoke("quickRecoveryProof.pending",quickScope,"GET",quickMaker);
   assert.deepEqual(posted.data,{outcome:"posted",operationId:second,paymentId:posted.data?.paymentId,paymentNo:"DEP-"+second});
   assert.ok(Number.isSafeInteger(posted.data?.paymentId)&&Number(posted.data?.paymentId)>0);
   const retainedRows=()=>lifecyclePacket(`SELECT pg_catalog.jsonb_build_object(
    'payments',(SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=${quickTenant}),
    'cash',(SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=${quickTenant}),
    'liabilities',(SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=${quickTenant}),
    'journals',(SELECT count(*) FROM public.financial_gl_entries WHERE tenant_id=${quickTenant}),
    'invoices',(SELECT count(*) FROM public.invoices WHERE tenant_id=${quickTenant}),
    'messages',(SELECT count(*) FROM public.notification_messages WHERE tenant_id=${quickTenant}))`);
   const beforeReplay=await retainedRows();
   assert.deepEqual((await cmd("submit",second)).data,posted.data);
   assert.deepEqual((await invoke("quickRecoveryProof.pending",quickScope,"GET",quickMaker)).data,posted.data);
   assert.deepEqual((await cmd("acknowledge",second)).data,posted.data);
   assert.deepEqual((await invoke("quickRecoveryProof.pending",quickScope,"GET",quickMaker)).data,{outcome:"none"});
   assert.deepEqual(await retainedRows(),beforeReplay,"HTTP recovery and acknowledgement must not modify financial rows");
   const retainedPayment=Number(posted.data?.paymentId);
   assert.deepEqual(await lifecyclePacket(`SELECT pg_catalog.jsonb_build_object(
    'payments',(SELECT count(*) FROM public.payments WHERE tenant_id=${quickTenant}),
    'exactPayment',(SELECT count(*) FROM public.payments WHERE tenant_id=${quickTenant}
      AND id=${retainedPayment} AND site_id=${quickSite} AND amount=1.13
      AND payment_purpose='security_deposit' AND invoice_id IS NULL),
    'cashMovement',(SELECT count(*) FROM public.account_transactions WHERE tenant_id=${quickTenant}
      AND related_payment_id=${retainedPayment} AND account_id=${quickCash}
      AND transaction_type='deposit' AND amount=1.13),
    'liability',(SELECT count(*) FROM public.subscriber_balance_ledger WHERE tenant_id=${quickTenant}
      AND payment_id=${retainedPayment} AND balance_type='security_deposit'
      AND entry_type='receipt' AND direction='credit' AND amount=1.13),
    'journals',(SELECT count(*) FROM public.financial_gl_entries WHERE tenant_id=${quickTenant}),
    'invoices',(SELECT count(*) FROM public.invoices WHERE tenant_id=${quickTenant}),
    'messages',(SELECT count(*) FROM public.notification_messages WHERE tenant_id=${quickTenant}))`),
    {payments:1,exactPayment:1,cashMovement:1,liability:1,journals:0,invoices:0,messages:0});
   lifecycle.stdin.end("ROLLBACK;\n");
   assert.equal(await lifecycleDone,0);
  }finally{
   if(!lifecycle.stdin.destroyed&&!lifecycle.stdin.writableEnded)lifecycle.stdin.end("ROLLBACK;\n");
   await lifecycleDone;
  }
  assert.equal(await cloneSql(`SELECT to_regclass('private.cba_quick_deposit_intents') IS NULL AND
    NOT EXISTS (SELECT 1 FROM public.payments WHERE tenant_id=${quickTenant})`),"t");
  console.log("PR359_CBA_QUICK_DEPOSIT_HTTP_LIFECYCLE_PASS rollback=true exactly_one_receipt=true");
  console.log("PR359_CBA_QUICK_DEPOSIT_HTTP_DISCARDED_RESPONSE_PASS exact_recovery=true financial_rows_unchanged=true invoices=0 messages=0 candidate_only=true");
  console.log("PR359_CBA_QUICK_DEPOSIT_HTTP_ADMISSION_PASS blocked_without_readiness=true transport_zero=true exactly_one_receipt=true hosted_verified=false");
  const recoveryOperation=randomUUID();
  assert.ok(strictUuid(recoveryOperation));
  let recoveryDbCalls=0;
  // Fixture-only recovery and explicit acknowledgement use the same real policy.
  // Each synthetic posted receipt is built and inspected inside one rollback;
  // no supplemental schema or payment survives the loopback HTTP request.
  recoveryTransport=async args=>{
   assert.equal(args.p_tenant_id,quickTenant);
   assert.equal(args.p_site_id,quickSite);
   assert.ok(args.p_user_id===quickMaker||args.p_user_id===quickChecker);

   assert.equal(args.p_receipt_input,null);
   const ack=args.p_action==="ack";
   if(ack)assert.equal(args.p_operation_id,recoveryOperation);
   else {assert.equal(args.p_action,"pending");assert.equal(args.p_operation_id,null);}
   recoveryDbCalls++;
   const operation=ack?`'${recoveryOperation}'::uuid`:"NULL";
   const action=ack?"ack":"pending";
   const rows=await cloneSql(intentSql+`
    SET LOCAL ROLE service_role;
    DO $prepare_recovery$
    BEGIN
     PERFORM public.powerhub_cba_quick_deposit_intent(${quickTenant},${quickSite},${quickMaker},'${recoveryOperation}'::uuid,'enroll',
      pg_catalog.jsonb_build_object('subscriberId',${quickSubscriber},'accountId',${quickCash},'amount',1.13,'method','cash'));
     PERFORM public.powerhub_cba_quick_deposit_intent(${quickTenant},${quickSite},${quickMaker},'${recoveryOperation}'::uuid,'submit');
    END $prepare_recovery$;
    SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(p))
    FROM public.powerhub_cba_quick_deposit_intent(${quickTenant},${quickSite},${args.p_user_id},${operation},'${action}') p;
    ${ack?`SELECT p.outcome FROM public.powerhub_cba_quick_deposit_intent(${quickTenant},${quickSite},${args.p_user_id},NULL,'pending') p;`:""}
   `,{rollback:true});
   const values=rows.split("\n");
   assert.equal(values.length,ack?2:1);
   if(ack) assert.equal(values[1],"none","ack frees only the exact actor's slot");
   return {data:JSON.parse(values[0]) as unknown,error:null};
  };
  const recoveryProcedure="quickRecoveryProof.pending";
  assert.equal((await invoke(recoveryProcedure,quickScope,"GET")).error,"UNAUTHORIZED");
  assert.equal((await invoke(recoveryProcedure,quickScope,"GET",visibilityActor)).error,"FORBIDDEN");
  assert.equal((await invoke(recoveryProcedure,{...quickScope,userId:quickMaker},"GET",quickChecker)).error,"BAD_REQUEST");
  const ackProcedure="quickRecoveryProof.acknowledge",ackInput={...quickScope,operationId:recoveryOperation};
  assert.equal((await invoke(ackProcedure,ackInput,"POST")).error,"UNAUTHORIZED");
  assert.equal((await invoke(ackProcedure,ackInput,"POST",visibilityActor)).error,"FORBIDDEN");
  assert.equal((await invoke(ackProcedure,{...ackInput,operationId:"bad"},"POST",quickMaker)).error,"BAD_REQUEST");
  assert.equal(recoveryDbCalls,0,"invalid or unauthorized input cannot reach the recovery transport");
  const recovered=await invoke(recoveryProcedure,quickScope,"GET",quickMaker);
  assert.equal(recovered.status,200);
  assert.deepEqual(recovered.data,{outcome:"posted",operationId:recoveryOperation,paymentId:recovered.data?.paymentId,paymentNo:"DEP-"+recoveryOperation});
  assert.ok(Number.isSafeInteger(recovered.data?.paymentId)&&Number(recovered.data?.paymentId)>0);
  const peerRecovery=await invoke(recoveryProcedure,quickScope,"GET",quickChecker);
  assert.equal(peerRecovery.status,200);
  assert.deepEqual(peerRecovery.data,{outcome:"none"});
  const wrongAck=await invoke(ackProcedure,ackInput,"POST",quickChecker);
  assert.equal(wrongAck.error,"INTERNAL_SERVER_ERROR","another actor cannot acknowledge this exact operation");
  assert.ok(!wrongAck.data,"a rejected acknowledgement cannot expose the receipt");
  const acknowledged=await invoke(ackProcedure,ackInput,"POST",quickMaker);
  assert.equal(acknowledged.status,200);
  assert.equal(acknowledged.data?.outcome,"posted");
  assert.equal(acknowledged.data?.operationId,recoveryOperation);
  assert.equal(acknowledged.data?.paymentNo,"DEP-"+recoveryOperation);
  assert.ok(Number.isSafeInteger(acknowledged.data?.paymentId)&&Number(acknowledged.data?.paymentId)>0);
  assert.equal(recoveryDbCalls,4);
  assert.equal(await cloneSql(`SELECT to_regclass('private.cba_quick_deposit_intents') IS NULL
   AND NOT EXISTS (SELECT 1 FROM public.payments WHERE tenant_id=${quickTenant})
   AND NOT EXISTS (SELECT 1 FROM public.offline_sync_operations WHERE tenant_id=${quickTenant} AND operation_type='security_deposit_receipt')`),"t");
  console.log("PR359_CBA_QUICK_DEPOSIT_RECOVERY_HTTP_PASS authorized_receipt=true distinct_actor_empty=true unauthorized_transport_zero=true rollback=true");
  console.log("PR359_CBA_QUICK_DEPOSIT_ACK_HTTP_PASS exact_receipt=true distinct_actor_rejected=true fresh_lookup_clear=true rollback=true");
  const quickAccounts="quickSecurityDeposits.accounts",quickReceive="quickSecurityDeposits.receive";
  assert.equal((await invoke(quickAccounts,quickScope,"GET")).error,"UNAUTHORIZED");
  assert.equal((await invoke(quickAccounts,quickScope,"GET",visibilityActor)).error,"FORBIDDEN");
  const availableAccounts=await invoke(quickAccounts,quickScope,"GET",quickMaker);
  assert.equal(availableAccounts.status,200,"quick receipt account choices");
  assert.deepEqual(availableAccounts.data,[
   {id:quickCash,name:"CB-A Quick Branch Cash",cash:true},
   {id:quickWallet,name:"CB-A Quick Shared Wallet",cash:false},
  ]);

  const formAccountRoute="subscribers.securityDepositReceiptAccounts";
  assert.equal((await invoke(formAccountRoute,quickScope,"GET")).error,"UNAUTHORIZED");
  assert.equal((await invoke(formAccountRoute,quickScope,"GET",visibilityActor)).error,"FORBIDDEN");
  const formAccounts=await invoke(formAccountRoute,quickScope,"GET",quickMaker);
  assert.equal(formAccounts.status,200,"new subscriber deposit account choices");
  assert.deepEqual(formAccounts.data,[{id:quickCash,name:"CB-A Quick Branch Cash",accountType:"cash"}]);
  console.log("PR359_CBA_RESTORED_NEW_SUBSCRIBER_RECEIPT_ACCOUNT_LIST_PASS explicit_link_only=true balance_not_exposed=true");

  const quickInput={...quickScope,subscriberId:quickSubscriber,companyAccountId:quickCash,
   amount:37.25,paymentMethod:"cash",referenceNo:"CB-A-QUICK-HTTP",clientOperationId:"a"+randomUUID().slice(1)};
  assert.equal((await invoke(quickReceive,quickInput,"POST")).error,"UNAUTHORIZED");
  assert.equal((await invoke(quickReceive,quickInput,"POST",visibilityActor)).error,"FORBIDDEN");
  const crossBranchSubscriber=await invoke(quickReceive,{...quickInput,subscriberId:otherSubscriber},"POST",quickMaker);
  assert.equal(crossBranchSubscriber.error,"NOT_FOUND","cross-branch subscriber should reach the receipt scope guard");
  for(const account of [otherCash,inactiveCash]){
   assert.equal((await invoke(quickReceive,{...quickInput,companyAccountId:account},"POST",quickMaker)).error,"NOT_FOUND");
  }
  assert.equal((await invoke(quickReceive,{...quickInput,paymentMethod:"jawwal_pay"},"POST",quickMaker)).error,"BAD_REQUEST");
  assert.equal((await invoke(quickReceive,{...quickInput,amount:37.251},"POST",quickMaker)).error,"BAD_REQUEST");
  // The exact legacy receipt is not confirmed while its writer transaction is
  // open. Prove visibility in a separate backend, then roll back the holder
  // before the existing HTTP commit of the very same UUID.
  const statusSql=readFileSync(new URL("./pr359-cba-quick-deposit-status-local.sql",import.meta.url),"utf8");
  const receiptConfirmed="public.powerhub_cba_quick_deposit_receipt_confirmed";
  const receiptHoldTag="cba-status-hold-"+quickInput.clientOperationId;
  const receiptHolder=spawn("docker",["--host","unix:///var/run/docker.sock","exec","-i",dbId,
   "psql","-X","-w","-h","/var/run/postgresql","-U","postgres","-d","pr359_runtime_integration_test","-qAt","-v","ON_ERROR_STOP=1"],{stdio:["pipe","pipe","pipe"]});
  let receiptHolderFailed=false;
  receiptHolder.on("error",()=>{receiptHolderFailed=true;});
  receiptHolder.stdin.on("error",()=>{receiptHolderFailed=true;});
  receiptHolder.stdout.resume();receiptHolder.stderr.resume();
  const receiptHolderDone=new Promise<number|null>(resolve=>receiptHolder.once("close",resolve));
  try{
   receiptHolder.stdin.write("BEGIN; SET LOCAL idle_in_transaction_session_timeout='12s'; SET LOCAL statement_timeout='6s';"+
    "DO $guard$ BEGIN IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres' OR session_user<>'postgres' OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()"+
    " OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle' OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'"+
    " THEN RAISE EXCEPTION 'CB_A_STATUS_HOLDER_DISPOSABLE_ONLY'; END IF; END $guard$;"+
    " SELECT pg_catalog.set_config('application_name','"+receiptHoldTag+"',true);"+
    " SET LOCAL ROLE service_role; SELECT payment_id FROM public.powerhub_record_security_deposit_receipt("+
    quickTenant+","+quickSite+","+quickMaker+","+quickSubscriber+",'DEP-"+quickInput.clientOperationId+"',37.25,"+quickCash+",'cash','CB-A-QUICK-HTTP','"+quickInput.clientOperationId+"'::uuid);"+
    " SELECT 'cba-status-holder-ready';\n");
   await until(async()=>{
    assert.ok(!receiptHolderFailed,"receipt writer backend failed");
    return await cloneSql("SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_stat_activity WHERE application_name='"+receiptHoldTag+"' AND state='idle in transaction' AND query LIKE '%cba-status-holder-ready%')")==="t"?true:null;
   },"receipt writer did not reach uncommitted boundary");
   const statusProbe=()=>cloneSql(statusSql+` SET LOCAL ROLE service_role; SELECT ${receiptConfirmed}(${quickTenant},${quickSite},${quickMaker},'${quickInput.clientOperationId}'::uuid);`,{rollback:true});
   assert.equal(await statusProbe(),"f","uncommitted writer cannot confirm");
   receiptHolder.stdin.end("ROLLBACK;\n");assert.equal(await receiptHolderDone,0);
   assert.equal(await statusProbe(),"f","rolled back writer cannot confirm");
   assert.equal(await cloneSql(`SELECT NOT EXISTS(SELECT FROM public.payments WHERE client_operation_id='${quickInput.clientOperationId}') AND NOT EXISTS(SELECT FROM public.offline_sync_operations WHERE client_operation_id='${quickInput.clientOperationId}')`),"t");
   console.log("PR359_CBA_QUICK_RECEIPT_STATUS_UNCOMMITTED_PASS separate_backend=true unknown_before_commit=true rollback_preserved=true");
  }finally{
   if(!receiptHolder.stdin.destroyed&&!receiptHolder.stdin.writableEnded)receiptHolder.stdin.end("ROLLBACK;\n");
   await receiptHolderDone;
  }
  const quickResponses=await Promise.all([invoke(quickReceive,{...quickInput,clientOperationId:quickInput.clientOperationId.toUpperCase()},"POST",quickMaker),invoke(quickReceive,quickInput,"POST",quickMaker)]);
  for(const response of quickResponses) assert.equal(response.status,200,"quick receipt commit/replay: "+response.error);
  const paymentId=quickResponses[0].data?.paymentId,paymentNo="DEP-"+quickInput.clientOperationId;
  assert.ok(Number.isSafeInteger(paymentId)&&paymentId>0);
  assert.deepEqual(quickResponses.map(row=>row.data).sort((a,b)=>Number(a.replayed)-Number(b.replayed)),[
   {paymentId,paymentNo,replayed:false},{paymentId,paymentNo,replayed:true},
  ]);
  assert.equal((await invoke(quickReceive,{...quickInput,amount:37.26},"POST",quickMaker)).error,"CONFLICT");
  const quickJoined=await cloneSql(`
   SELECT p.site_id,p.subscriber_id,trim_scale(p.amount),p.payment_purpose,p.invoice_id,p.collected_by_user_id,
     a.account_id,a.site_id,a.transaction_type,trim_scale(a.amount),a.created_by_user_id,
     l.balance_type,l.entry_type,l.direction,trim_scale(l.amount),l.metadata->>'companyAccountId'
   FROM public.payments p
   JOIN public.account_transactions a ON a.tenant_id=p.tenant_id AND a.related_payment_id=p.id
   JOIN public.subscriber_balance_ledger l ON l.tenant_id=p.tenant_id AND l.site_id=p.site_id AND l.payment_id=p.id
   WHERE p.tenant_id=${quickTenant} AND p.id=${paymentId}
     AND p.payment_no='${paymentNo}' AND p.client_operation_id='${quickInput.clientOperationId}'
     AND p.reference_no='CB-A-QUICK-HTTP' AND p.invoice_applied_amount=0 AND p.subscriber_credit_amount=0
     AND l.subscriber_id=p.subscriber_id;
  `);
  assert.deepEqual(quickJoined.split("|"),[
   quickSite,quickSubscriber,37.25,"security_deposit","",quickMaker,quickCash,quickSite,"deposit",37.25,quickMaker,
   "security_deposit","receipt","credit",37.25,quickCash,
  ].map(String));
  const statusSignature=receiptConfirmed+"(bigint,bigint,bigint,uuid)";
  const neverSubmitted=randomUUID();
  const statusProcedure="quickRecoveryProof.receiptStatus";
  const statusInput={...quickScope,operationId:quickInput.clientOperationId,expectedAuthUserId:profiles.get(quickMaker)!.openId};
  let statusCalls=0;
  statusTransport=async (name,{p_tenant_id,p_site_id,p_actor_id,p_operation_id})=>{
   statusCalls++;
   assert.equal(name,"powerhub_cba_quick_deposit_receipt_confirmed");
   const row=await cloneSql(statusSql+`
     SET LOCAL ROLE service_role;
     SELECT ${receiptConfirmed}(${p_tenant_id},${p_site_id},${p_actor_id},'${p_operation_id}'::uuid);
   `,{rollback:true});
   assert.match(row,/^[tf]$/);
   return {data:row==="t",error:null};
  };
  assert.equal((await invoke(statusProcedure,statusInput,"GET")).error,"UNAUTHORIZED");
  assert.equal((await invoke(statusProcedure,{...statusInput,expectedAuthUserId:profiles.get(visibilityActor)!.openId},"GET",visibilityActor)).error,"FORBIDDEN");
  assert.equal((await invoke(statusProcedure,{...statusInput,actorId:quickMaker},"GET",quickChecker)).error,"BAD_REQUEST");
  assert.equal(statusCalls,0);
  assert.deepEqual((await invoke(statusProcedure,statusInput,"GET",quickMaker)).data,{state:"confirmed"});
  assert.equal((await invoke(statusProcedure,statusInput,"GET",quickChecker)).error,"CONFLICT");
  assert.deepEqual((await invoke(statusProcedure,{...statusInput,expectedAuthUserId:profiles.get(quickChecker)!.openId},"GET",quickChecker)).data,{state:"unresolved"});
  assert.deepEqual((await invoke(statusProcedure,{...statusInput,operationId:neverSubmitted},"GET",quickMaker)).data,{state:"unresolved"});
  assert.equal(statusCalls,3);
  const sqlStatusTransport=statusTransport;
  statusTransport=async()=>({data:"true",error:null});
  assert.deepEqual((await invoke(statusProcedure,statusInput,"GET",quickMaker)).data,{state:"unresolved"});
  statusTransport=async()=>{throw new Error("synthetic unavailable status transport");};
  assert.deepEqual((await invoke(statusProcedure,statusInput,"GET",quickMaker)).data,{state:"unresolved"});
  statusTransport=sqlStatusTransport;
  console.log("PR359_CBA_QUICK_DEPOSIT_STATUS_PROTECTED_HTTP_PASS authorized_exact=true unauthorized_transport_zero=true ambiguous_unresolved=true rollback=true production_router=false");
  const scopedReceiptProof=()=>cloneSql(statusSql+`
   DO $acl$
   BEGIN
    IF NOT has_function_privilege('service_role','${statusSignature}','EXECUTE')
       OR has_function_privilege('anon','${statusSignature}','EXECUTE')
       OR has_function_privilege('authenticated','${statusSignature}','EXECUTE')
    THEN RAISE EXCEPTION 'CB_A_QUICK_DEPOSIT_STATUS_ACL_DRIFT'; END IF;
   END $acl$;
   SET LOCAL ROLE service_role;
   SELECT ${receiptConfirmed}(${quickTenant},${quickSite},${quickMaker},'${quickInput.clientOperationId}'::uuid),
    ${receiptConfirmed}(${quickTenant},${quickSite},${quickChecker},'${quickInput.clientOperationId}'::uuid),
    ${receiptConfirmed}(${quickTenant},(SELECT s.site_id FROM public.subscribers s WHERE s.tenant_id=${quickTenant} AND s.id=${otherSubscriber}),${quickMaker},'${quickInput.clientOperationId}'::uuid),
    ${receiptConfirmed}(${tenant},${quickSite},${quickMaker},'${quickInput.clientOperationId}'::uuid),
    ${receiptConfirmed}(${quickTenant},${quickSite},${quickMaker},'${neverSubmitted}'::uuid);
  `,{rollback:true});
  assert.equal(await scopedReceiptProof(),"t|f|f|f|f","exact own committed quick receipt only");
  const mismatchedRegistry=await cloneSql(statusSql+`
   WITH affected AS (
    UPDATE public.offline_sync_operations SET response=pg_catalog.jsonb_build_object('paymentId',0)
    WHERE tenant_id=${quickTenant} AND site_id=${quickSite}
      AND client_operation_id='${quickInput.clientOperationId}' AND operation_type='security_deposit_receipt'
    RETURNING 1
   ) SELECT count(*) FROM affected;
   SET LOCAL ROLE service_role;
   SELECT ${receiptConfirmed}(${quickTenant},${quickSite},${quickMaker},'${quickInput.clientOperationId}'::uuid);
  `,{rollback:true});
  assert.equal(mismatchedRegistry,"1\nf","inconsistent writer registry must never confirm a receipt");
  // These mutations are disposable and rolled back independently. A
  // nonempty but invalid receipt record must not authorize confirmation.
  for(const [label,change] of [
   ["registry format",`UPDATE public.offline_sync_operations SET request_fingerprint='unusable-fixture-record'
      WHERE tenant_id=${quickTenant} AND site_id=${quickSite}
        AND client_operation_id='${quickInput.clientOperationId}'`],
   ["registry valid-looking wrong hash",`UPDATE public.offline_sync_operations SET request_fingerprint=CASE WHEN request_fingerprint=repeat('a',32) THEN repeat('b',32) ELSE repeat('a',32) END
      WHERE tenant_id=${quickTenant} AND site_id=${quickSite} AND client_operation_id='${quickInput.clientOperationId}'`],
   ["registry duplicate actor",`INSERT INTO public.offline_sync_operations(tenant_id,site_id,user_id,client_operation_id,operation_type,entity_type,entity_id,response,request_fingerprint)
      SELECT tenant_id,site_id,${quickChecker},client_operation_id,operation_type,entity_type,entity_id,response,request_fingerprint FROM public.offline_sync_operations
      WHERE tenant_id=${quickTenant} AND site_id=${quickSite} AND user_id=${quickMaker} AND client_operation_id='${quickInput.clientOperationId}'`],
   ["registry case alias",`INSERT INTO public.offline_sync_operations(tenant_id,site_id,user_id,client_operation_id,operation_type,entity_type,entity_id,response,request_fingerprint)
      SELECT tenant_id,site_id,user_id,upper(client_operation_id),operation_type,entity_type,entity_id,response,request_fingerprint FROM public.offline_sync_operations
      WHERE tenant_id=${quickTenant} AND site_id=${quickSite} AND user_id=${quickMaker} AND client_operation_id='${quickInput.clientOperationId}'`],
   ["cash movement actor",`UPDATE public.account_transactions SET created_by_user_id=${quickChecker}
      WHERE tenant_id=${quickTenant} AND site_id=${quickSite} AND related_payment_id=${paymentId}`],
   ["liability actor",`UPDATE public.subscriber_balance_ledger SET created_by_user_id=${quickChecker}
      WHERE tenant_id=${quickTenant} AND site_id=${quickSite} AND payment_id=${paymentId}`],
   ["cash movement reference",`UPDATE public.account_transactions SET reference_no='mismatched-fixture-reference'
      WHERE tenant_id=${quickTenant} AND site_id=${quickSite} AND related_payment_id=${paymentId}`],
   ["liability reference",`UPDATE public.subscriber_balance_ledger SET metadata=metadata-'referenceNo'
      WHERE tenant_id=${quickTenant} AND site_id=${quickSite} AND payment_id=${paymentId}
        AND metadata ? 'referenceNo'`],
  ]) {
   const observed=await cloneSql(statusSql+`
    WITH affected AS (${change} RETURNING 1) SELECT count(*) FROM affected;
    SET LOCAL ROLE service_role;
    SELECT ${receiptConfirmed}(${quickTenant},${quickSite},${quickMaker},'${quickInput.clientOperationId}'::uuid);
   `,{rollback:true});
   assert.equal(observed,"1\nf","divergent "+label+" must not confirm a receipt");
  }
  assert.equal(await scopedReceiptProof(),"t|f|f|f|f","registry correction probe rolled back");
  assert.equal(await cloneSql(`SELECT to_regprocedure('${statusSignature}') IS NULL`),"t");
  console.log("PR359_CBA_QUICK_DEPOSIT_STATUS_EXACT_RECEIPT_PASS own_confirmed=true wrong_scope_denied=true unknown_unresolved=true rollback=true mounted=false");
  const quickCounts=await cloneSql(`
   SELECT (SELECT count(*) FROM public.payments WHERE tenant_id=${quickTenant}),
    (SELECT count(*) FROM public.account_transactions WHERE tenant_id=${quickTenant}),
    (SELECT count(*) FROM public.subscriber_balance_ledger WHERE tenant_id=${quickTenant}),
    (SELECT count(*) FROM public.audit_logs WHERE tenant_id=${quickTenant} AND action='security_deposit_received'),
    (SELECT count(*) FROM public.offline_sync_operations WHERE tenant_id=${quickTenant} AND operation_type='security_deposit_receipt'),
    (SELECT count(*) FROM public.financial_gl_entries WHERE tenant_id=${quickTenant}),
    (SELECT count(*) FROM public.invoices WHERE tenant_id=${quickTenant}),
    (SELECT count(*) FROM public.notification_messages WHERE tenant_id=${quickTenant});
  `);
  assert.equal(quickCounts,"1|1|1|1|1|0|0|0");
  console.log("PR359_CBA_RESTORED_TRPC_QUICK_DEPOSIT_PASS selected_account=true branch_scope=true one_payment_one_movement_one_liability=true concurrent_exact_replay=true changed_intent_denied=true automatic_gl=0 invoices=0 messages=0");
  // The counter receipt does not post to GL or create an opening. Posting is
  // a separate authorized action using the approved, synthetic zero opening.
  const postSourceProcedure="reports.financialGLPostSource";
  const postSourceInput={...quickScope,sourceType:"payment",sourceId:paymentId};
  assert.equal((await invoke(postSourceProcedure,postSourceInput,"POST")).error,"UNAUTHORIZED");
  assert.equal((await invoke(postSourceProcedure,postSourceInput,"POST",visibilityActor)).error,"FORBIDDEN");
  assert.equal((await invoke(postSourceProcedure,postSourceInput,"POST",quickChecker)).error,"BAD_REQUEST","a real receipt is not an approved opening");
  const quickFinanceAnchor=await cloneSql(`
   SELECT to_char(paid_at AT TIME ZONE 'Asia/Gaza','YYYY-MM'),
    (date_trunc('month',paid_at AT TIME ZONE 'Asia/Gaza')::date-1)::text
   FROM public.payments WHERE tenant_id=${quickTenant} AND site_id=${quickSite} AND id=${paymentId};
  `);
  const [quickPeriod,quickAsOf]=quickFinanceAnchor.split("|");
  assert.match(quickPeriod,/^[0-9]{4}-[0-9]{2}$/);
  assert.match(quickAsOf,/^[0-9]{4}-[0-9]{2}-[0-9]{2}$/);
  const draftOpening=await invoke("reports.financialGLOpeningCreate",{
   ...quickScope,asOfDate:quickAsOf,evidenceReference:"ZERO-OPENING:CB-A-QUICK-DEPOSIT",
   description:"Synthetic empty opening for a disposable receipt proof",operationKey:"cba-quick-deposit-opening",lines:[],
  },"POST",quickMaker);
  assert.equal(draftOpening.status,200,"synthetic zero opening: "+draftOpening.error);
  assert.equal(draftOpening.data?.status,"draft");
  const openingId=Number(draftOpening.data?.openingId);
  assert.ok(Number.isSafeInteger(openingId)&&openingId>0);
  const postOpeningInput={...quickScope,openingId};
  assert.equal((await invoke("reports.financialGLOpeningPost",postOpeningInput,"POST",quickMaker)).error,"BAD_REQUEST","opening maker cannot self-approve");
  const postOpening=await invoke("reports.financialGLOpeningPost",postOpeningInput,"POST",quickChecker);
  assert.equal(postOpening.status,200,"reviewer posts zero opening: "+postOpening.error);
  assert.equal(postOpening.data?.status,"posted");
  const postedQuick=await Promise.all([
   invoke(postSourceProcedure,postSourceInput,"POST",quickChecker),
   invoke(postSourceProcedure,postSourceInput,"POST",quickChecker),
  ]);
  for(const response of postedQuick) assert.equal(response.status,200,"quick source GL posting/replay: "+response.error);
  const quickEntryId=Number(postedQuick[0].data?.entryId);
  assert.ok(Number.isSafeInteger(quickEntryId)&&quickEntryId>0);
  assert.deepEqual(postedQuick.map(({data})=>[Number(data.entryId),data.status,data.sourceType,Number(data.sourceId)]),
   [[quickEntryId,"posted","payment",paymentId],[quickEntryId,"posted","payment",paymentId]]);
  assert.deepEqual(postedQuick.map(({data})=>data.alreadyPosted).sort(),[false,true]);
  const quickGL=await cloneSql(`
   SELECT e.id,e.posted_by_user_id,e.source_revision,l.account_code,l.side,trim_scale(l.amount)
   FROM public.financial_gl_entries e JOIN public.financial_gl_lines l
     ON l.tenant_id=e.tenant_id AND l.site_id=e.site_id AND l.entry_id=e.id
   WHERE e.tenant_id=${quickTenant} AND e.site_id=${quickSite}
     AND e.source_type='payment' AND e.source_id='${paymentId}'
   ORDER BY e.id,l.account_code;
  `);
  assert.deepEqual(quickGL.split("\n"),[
   [quickEntryId,quickChecker,1,"1010","debit",37.25].join("|"),
   [quickEntryId,quickChecker,1,"2260","credit",37.25].join("|"),
  ]);
  // Simulate a lost receipt confirmation recovered only after the reviewer
  // has posted the source. Replay is read-only even across that transition.
  const postedReceiptSnapshot=()=>cloneSql(`
   SELECT encode(sha256(convert_to(jsonb_build_array(
    (SELECT jsonb_agg(to_jsonb(s) ORDER BY s.id) FROM public.subscribers s WHERE s.tenant_id=${quickTenant}),
    (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=${quickTenant}),
    (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.account_transactions a WHERE a.tenant_id=${quickTenant}),
    (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=${quickTenant}),
    (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.financial_gl_entries e WHERE e.tenant_id=${quickTenant}),
    (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.financial_gl_lines l WHERE l.tenant_id=${quickTenant}),
    (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.audit_logs a WHERE a.tenant_id=${quickTenant}),
    (SELECT count(*) FROM public.invoices WHERE tenant_id=${quickTenant}),
    (SELECT count(*) FROM public.notification_messages WHERE tenant_id=${quickTenant})
   )::text,'UTF8')),'hex');
  `);
  const beforePostedReplay=await postedReceiptSnapshot();
  assert.equal(await scopedReceiptProof(),"t|f|f|f|f","readback remains positive after separate GL posting");
  assert.equal(await postedReceiptSnapshot(),beforePostedReplay,"status lookup changed financial documents");
  assert.match(beforePostedReplay,/^[0-9a-f]{64}$/,"receipt snapshot must be one bounded digest");
  const afterPostingReplay=await invoke(quickReceive,quickInput,"POST",quickMaker);
  assert.equal(afterPostingReplay.status,200,"quick receipt retry after GL posting: "+afterPostingReplay.error);
  assert.deepEqual(afterPostingReplay.data,{paymentId,paymentNo,replayed:true});
  assert.equal((await invoke(quickReceive,{...quickInput,amount:37.26},"POST",quickMaker)).error,"CONFLICT");
  assert.equal(await postedReceiptSnapshot(),beforePostedReplay,"receipt retry after posting changed the receipt, ledger, or audit");
  console.log("PR359_CBA_RESTORED_QUICK_DEPOSIT_AFTER_GL_REPLAY_PASS original_receipt=true changed_amount_denied=true exact_documents_unchanged=true");
  // Install only the exact read-only status routine for this disposable native
  // GoTrue/REST witness, reload discovery, then remove it before returning.
  await cloneSql(statusSql+"\nNOTIFY pgrst, 'reload schema';");
  try{
   assert.equal(statusInput.expectedAuthUserId,quickAuthIdentity.id);
   // Reuse the device already claimed by the exact same application actor.
   // A separate fresh-device request must still be denied.
   async function pinnedCall(input:typeof statusInput,token?:string,deviceId=device){
    const url=new URL("/cba-pinned-receipt-proof/receiptStatus",origin);
    url.searchParams.set("input",JSON.stringify({json:input}));
    const response=await fetch(url,{headers:{"x-powerhub-device-id":deviceId,...(token?{authorization:"Bearer "+token}:{})},signal:AbortSignal.timeout(15000)});
    const body=await response.json();
    return {status:response.status,data:body.result?.data?.json,error:body.error?.json?.data?.code};
   }
   assert.equal((await pinnedCall(statusInput)).error,"UNAUTHORIZED");
   // Schema cache discovery is async. Only the read-only exact positive may be retried.
   const exact=await until(async()=>{
    const result=await pinnedCall(statusInput,signedOwner.access_token);
    assert.equal(result.status,200,"candidate real Auth request: "+result.error);
    return result.data?.state==="confirmed"?result:null;
   },"candidate pinned receipt did not become visible");
   assert.deepEqual(exact.data,{state:"confirmed"});
   const differentDevice=await pinnedCall(statusInput,signedOwner.access_token,randomUUID());
   assert.equal(differentDevice.error,"FORBIDDEN","second device must not recover a receipt");
   assert.deepEqual((await pinnedCall(statusInput,signedOwner.access_token)).data,{state:"confirmed"});
   assert.deepEqual((await pinnedCall({...statusInput,expectedAuthUserId:profiles.get(quickChecker)!.openId},signedOwner.access_token)).data,{state:"unresolved"});
   assert.equal((await pinnedCall({...statusInput,siteId:site},signedOwner.access_token)).error,"FORBIDDEN");
   assert.deepEqual((await pinnedCall({...statusInput,operationId:neverSubmitted},signedOwner.access_token)).data,{state:"unresolved"});
   assert.equal(await postedReceiptSnapshot(),beforePostedReplay,"pinned Auth receipt lookup changed financial rows");
   console.log("PR359_CBA_QUICK_RECEIPT_PINNED_GOTRUE_REST_PASS actual_auth=true own_exact=true same_device_confirmed=true second_device_denied=true unauthenticated_denied=true other_auth_unresolved=true foreign_site_denied=true unknown_unresolved=true no_financial_effect=true canonical_hosted_binding=false production_router=false");
  }finally{
   await cloneSql(`DROP FUNCTION ${statusSignature}; NOTIFY pgrst, 'reload schema';`);
  }
  assert.equal(await cloneSql(`SELECT to_regprocedure('${statusSignature}') IS NULL`),"t");

  const quickReport=await invoke(glProcedure,{...quickScope,period:quickPeriod},"GET",quickChecker);
  assert.equal(quickReport.status,200,"quick receipt reconciliation: "+quickReport.error);
  const quickLiability=quickReport.data?.securityDepositAccounting;
  assert.deepEqual([quickLiability?.ledgerNet,quickLiability?.glLiabilityNet,quickLiability?.liabilityDifference,
   quickLiability?.candidateNumericallyMatched,quickReport.data?.accountingCertification],[37.25,37.25,0,true,"NOT_CERTIFIED"]);
  const quickDocumentReport=await invoke(documentProcedure,{...quickScope,period:quickPeriod},"GET",quickChecker);
  assert.equal(quickDocumentReport.status,200,"quick receipt document audit: "+quickDocumentReport.error);
  assert.deepEqual([quickDocumentReport.data?.sourceCount,quickDocumentReport.data?.mismatchCount,
   quickDocumentReport.data?.orphanGLEntryCount],[1,0,0]);
  console.log("PR359_CBA_RESTORED_TRPC_QUICK_DEPOSIT_GL_PASS separately_approved_zero_opening=true debit=1010 credit=2260 liability_difference=0 payment_journals=1 exact_replay=true not_certified=true");
  // Use the actual signup endpoint after the separate quick-receipt proof.
  // The approved zero opening remains test-only and is shared by both sources.
  const signupRoute="subscribers.create";
  const signupOp=randomUUID(), signupDepositOp=randomUUID();
  const signupInput={...quickScope,fullName:"CB-A Decimal Signup Deposit",phone:"0590000981",
   subscriptionType:"residential",serviceStatus:"active",clientOperationId:signupOp,
   securityDepositAmount:1.13,securityDepositCompanyAccountId:quickCash,securityDepositPaymentMethod:"cash",
   securityDepositPaymentNo:"DEP-"+signupDepositOp,securityDepositOperationId:signupDepositOp};
  assert.equal((await invoke(signupRoute,{...signupInput,securityDepositAmount:1.131},"POST",quickMaker)).error,"BAD_REQUEST");
  const submitGuard=createSubscriberDepositSubmitGuard();
  const signupScope=JSON.stringify([quickMaker,quickTenant,quickSite]);
  const original=submitGuard.begin(signupScope,signupInput);
  if(original.blocked) throw new Error("fresh signup draft unexpectedly blocked");
  const signupResponse=await fetch(origin+"/trpc/"+signupRoute,{
   method:"POST",headers:{"content-type":"application/json","x-powerhub-device-id":device,"x-cba-fixture-user":String(quickMaker)},
   body:JSON.stringify({json:original.draft}),signal:AbortSignal.timeout(15000),
  });
  assert.equal(signupResponse.status,200,"signup should succeed before discarding the confirmation");
  await signupResponse.body?.cancel();
  original.settle(new TypeError("modeled connection loss before reading the confirmation"));
  const committedSignup=await postedReceiptSnapshot();
  assert.match(committedSignup,/^[0-9a-f]{64}$/);
  const freshDepositId=randomUUID();
  const remountedEditorDraft={...signupInput,clientOperationId:randomUUID(),
   securityDepositOperationId:freshDepositId,securityDepositPaymentNo:"DEP-"+freshDepositId};
  assert.equal(submitGuard.begin(signupScope,{...remountedEditorDraft,securityDepositAmount:1.14}).blocked,true);
  assert.equal(submitGuard.begin(signupScope,{...remountedEditorDraft,securityDepositCompanyAccountId:quickCash+1}).blocked,true);
  const retrySignup=submitGuard.begin(signupScope,remountedEditorDraft);
  if(retrySignup.blocked) throw new Error("exact economic intent must permit retry");
  assert.deepEqual(retrySignup.draft,signupInput,"retry must reuse original operation identifiers");
  const signup=await invoke(signupRoute,retrySignup.draft,"POST",quickMaker);
  assert.equal(signup.status,200,"signup retry after discarded confirmation: "+signup.error);
  assert.equal(signup.data?.replayed,true,"discarded signup must have committed before the retry");
  assert.equal(await postedReceiptSnapshot(),committedSignup,"signup replay changed a subscriber, financial, or audit row");
  retrySignup.settle();
  assert.equal(submitGuard.pending(signupScope),false);
  const signupId=Number(signup.data?.id), signupPaymentId=Number(signup.data?.securityDepositPaymentId);
  assert.ok([signupId,signupPaymentId].every(n=>Number.isSafeInteger(n)&&n>0));
  assert.notEqual(signupId,quickSubscriber);
  assert.notEqual(signupPaymentId,paymentId);
  const signupCounts=await cloneSql(`
   SELECT
    (SELECT count(*) FROM public.payments WHERE tenant_id=${quickTenant} AND subscriber_id=${signupId}
       AND id=${signupPaymentId} AND amount=1.13 AND invoice_id IS NULL AND payment_purpose='security_deposit'),
    (SELECT count(*) FROM public.account_transactions WHERE tenant_id=${quickTenant} AND related_payment_id=${signupPaymentId}
       AND account_id=${quickCash} AND amount=1.13 AND transaction_type='deposit'),
    (SELECT count(*) FROM public.subscriber_balance_ledger WHERE tenant_id=${quickTenant} AND payment_id=${signupPaymentId}
       AND amount=1.13 AND balance_type='security_deposit' AND entry_type='receipt'),
    (SELECT count(*) FROM public.account_transactions WHERE tenant_id=${quickTenant} AND related_payment_id=${signupPaymentId}),
    (SELECT count(*) FROM public.financial_gl_entries WHERE tenant_id=${quickTenant} AND source_type='payment' AND source_id='${signupPaymentId}'),
    (SELECT count(*) FROM public.notification_messages WHERE tenant_id=${quickTenant})
   `);
  assert.equal(signupCounts,"1|1|1|1|0|0");
  console.log("PR359_CBA_RESTORED_SIGNUP_LOST_CONFIRMATION_PASS same_mounted_directory=true original_ids=true changed_intent_blocked=true exact_rows_unchanged=true");
  const signupPost={...quickScope,sourceType:"payment",sourceId:signupPaymentId};
  const signupJournal=await invoke(postSourceProcedure,signupPost,"POST",quickChecker);
  assert.equal(signupJournal.status,200,"signup deposit journal: "+signupJournal.error);
  assert.equal(signupJournal.data?.alreadyPosted,false);
  const signupJournalReplay=await invoke(postSourceProcedure,signupPost,"POST",quickChecker);
  assert.equal(signupJournalReplay.status,200,"signup journal replay: "+signupJournalReplay.error);
  assert.equal(signupJournalReplay.data?.alreadyPosted,true);
  assert.equal(signupJournalReplay.data?.entryId,signupJournal.data?.entryId);
  const signupGL=await cloneSql(`
   SELECT l.account_code,l.side,trim_scale(l.amount)
   FROM public.financial_gl_entries e JOIN public.financial_gl_lines l
    ON l.tenant_id=e.tenant_id AND l.site_id=e.site_id AND l.entry_id=e.id
   WHERE e.tenant_id=${quickTenant} AND e.site_id=${quickSite}
     AND e.source_type='payment' AND e.source_id='${signupPaymentId}'
   ORDER BY l.account_code;
  `);
  assert.deepEqual(signupGL.split("\n"),["1010|debit|1.13","2260|credit|1.13"]);
  const beforeSignupPostedReplay=await postedReceiptSnapshot();
  const signupPostedReplay=await invoke(signupRoute,signupInput,"POST",quickMaker);
  assert.equal(signupPostedReplay.status,200,"signup retry after separate deposit posting: "+signupPostedReplay.error);
  assert.deepEqual(signupPostedReplay.data,{...signup.data,replayed:true});
  assert.equal(await postedReceiptSnapshot(),beforeSignupPostedReplay,
   "signup retry after posting changed the receipt, ledger, or audit");
  const signupDocumentReport=await invoke(documentProcedure,{...quickScope,period:quickPeriod},"GET",quickChecker);
  assert.equal(signupDocumentReport.status,200,"combined signup and quick receipt document audit");
  assert.deepEqual([signupDocumentReport.data?.sourceCount,signupDocumentReport.data?.mismatchCount,
   signupDocumentReport.data?.orphanGLEntryCount],[2,0,0]);
  console.log("PR359_CBA_RESTORED_SIGNUP_DEPOSIT_AFTER_GL_REPLAY_PASS exact_documents_unchanged=true matched_sources=2 orphan_journals=0");
  const signupReport=await invoke(glProcedure,{...quickScope,period:quickPeriod},"GET",quickChecker);
  const signupLiability=signupReport.data?.securityDepositAccounting;
  assert.equal(signupReport.status,200,"combined signup and quick receipt reconciliation");
  assert.deepEqual([signupLiability?.ledgerNet,signupLiability?.glLiabilityNet,signupLiability?.liabilityDifference,
   signupLiability?.candidateNumericallyMatched,signupReport.data?.accountingCertification],[38.38,38.38,0,true,"NOT_CERTIFIED"]);
  console.log("PR359_CBA_RESTORED_TRPC_SIGNUP_DEPOSIT_GL_PASS amount=1.13 signup_and_quick_liability=38.38 difference=0 exact_replay=true not_certified=true");
  const runnerTemp=process.env.RUNNER_TEMP;
  assert.ok(runnerTemp&&resolve(runnerTemp)===runnerTemp);
  const revision=process.env.GITHUB_SHA;
  assert.match(revision??"",/^[a-f0-9]{40}$/);
  const balance=(code:string)=>gl.checks.find((line:{code:string})=>line.code===code).glBalance;
  // Export only scoped proof outcomes and synthetic aggregate fixture values.
  // No identities, credentials, settlement records, or release approvals.
  await writeFile(join(runnerTemp,"cba-local-financial-evidence.json"),JSON.stringify({
   format:"powerhub-cba-local-financial-evidence-v3",revision,scope:"independent disposable restore only",
   cash:balance("1010"),electronic:balance("1020"),receivables:balance("1200"),
   refundableDepositLiability:deposit.glLiabilityNet,operatingCollections:correctionCash.totalCollected,
   unappliedCreditControl:creditCash.subscriberCreditCreated,
   accountingCertification:gl.accountingCertification,accountingMappingApproved:deposit.accountingMappingApproved,
   staleSettlementApprovalDenied:staleApproval.error==="BAD_REQUEST",staleSettlementAuditRows:staleAudits.length,
   currentSettlementStatus:"locked",currentSettlementVariance:Number(audits[0].after_data.difference),
   currentSettlementAuditRows:audits.length,concurrentTransitionStages:3,
   lockedSourceWritesDenied:lockedWriteResults.length,correctionFamilyPostings,
   correctionAuditFamilies:correctionAuditFamilies.slice().sort(),
   documentSourceCount:document.sourceCount,documentMismatchCount:document.mismatchCount,documentOrphanCount:document.orphanGLEntryCount,
   signupDepositMountedRetryVerified:true,
   quickDepositReceipt:{selectedAccount:true,concurrentExactReplay:true,automaticGL:false,
    separatePostingVerified:true,numericalLiabilityDifference:quickLiability.liabilityDifference},
   releaseAuthorized:false,
  },null,2)+"\n",{flag:"wx",mode:0o600});
  console.log("PR359_CBA_RESTORED_TRPC_SETTLEMENT_CONCURRENT_TRANSITIONS_PASS stages=3 duplicate_requests=3 audit=4");
  console.log("PR359_CBA_RESTORED_TRPC_SETTLEMENT_LIFECYCLE_PASS variance=-1 audit=4 replays=3; separate reviewer; unchanged GL; disposable clone only");
 }finally{
  delete process.env.POWERHUB_CBA_OFFLINE_PRIVATE_JWK;
  delete process.env.POWERHUB_CBA_OFFLINE_PUBLIC_JWK;
  delete process.env.POWERHUB_CBA_LOCAL_OFFLINE_READINGS;
  if(appServer?.listening)await close(appServer);
  if(proxy.listening)await close(proxy);
 }
}
main().catch(e=>{console.error("CB_A_RESTORED_TRPC_FAILED",e instanceof Error?e.message:"unknown");process.exitCode=1;});
