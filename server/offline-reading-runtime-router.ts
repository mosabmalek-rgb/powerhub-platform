// Mounted local candidate runtime. Hosted activation requires a separate
// schema/release decision; no credentials or keys are accepted from a client.
import { TRPCError } from "@trpc/server";
import {getVerifiedCandidateReadContext} from "./_core/supabase-auth";
import type {TrpcContext} from "./_core/context";
import {enforceSingleDeviceSession,readMaintenanceSettingForRequest,enforceTenantWritableForRequest} from "./_core/request-security-transport";
import {isActivePlatformAdmin,isActivePlatformSupport} from "./platform-admin";
import type {ReviewedRuntimeTuple} from "./cba-launch-runtime-observer-candidate";
import { z } from "zod";
import { protectedProcedure, router } from "./_core/trpc";
import { resolveSupabaseAdminProjectUrl, supabaseAdmin } from "./supabase-admin";
import { resolveSupabaseOfflineReadingEntitlement } from "./powerhub-supabase";
import { resolveMobileReadingCycle } from "./mobile-api";
import { loadMobileDeltaScope, mobileBootstrapIds, mobileDeltaFence } from "./mobile-delta-service";
import { issueOfflineReadingCandidate } from "./offline-reading-issuer-candidate";
import { offlineFieldReviewDraft, reconnectFieldReviewCandidate } from "./offline-field-review-reconnect-candidate";
import { verifyOfflineReadingGrant } from "../shared/offline-reading-grant";
import { OFFLINE_READING_ROSTER_LIMIT, signOfflineReadingRoster } from "../shared/offline-reading-roster";

const id=z.number().int().positive().max(Number.MAX_SAFE_INTEGER);
const uuid=z.string().regex(/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/).length(36);
const binding=z.object({userId:uuid,userPk:id,tenantId:id,siteId:id,deviceId:uuid,
 cycleKey:z.string().max(80),cycleStartAt:z.string().max(64),cycleEndAt:z.string().max(64)}).strict();
const grantInput=z.object({token:z.string().min(1).max(2048),binding,expiresAt:id,
 roster:z.object({ids:z.array(id).max(OFFLINE_READING_ROSTER_LIMIT),
 signature:z.string().regex(/^[0-9a-f]{128}$/)}).strict()}).strict();
const now=()=>Math.floor(Date.now()/1000);
const unavailable=()=>new TRPCError({code:"PRECONDITION_FAILED",message:"تصريح القراءات دون اتصال غير مهيأ في هذه البيئة."});
const serviceUnavailable=()=>new TRPCError({code:"SERVICE_UNAVAILABLE"});
const denied=()=>new TRPCError({code:"FORBIDDEN"});

export function offlineReadingRuntimeAllowed(env:NodeJS.ProcessEnv=process.env):boolean{
 if(env.POWERHUB_CBA_LOCAL_OFFLINE_READINGS!=="1"||
    !["test","development"].includes(env.NODE_ENV??"")||env.VERCEL||env.VERCEL_ENV||
    env.POWERHUB_CLOUDFLARE_PAGES!==undefined||env.CF_PAGES!==undefined||env.POWERHUB_CLEAN_LAUNCH_PHASE!==undefined||!env.SUPABASE_URL)return false;
 try{
  const url=new URL(resolveSupabaseAdminProjectUrl(env));
  return url.protocol==="http:"&&["127.0.0.1","[::1]","localhost"].includes(url.hostname)&&
   !url.username&&!url.password&&url.pathname==="/"&&!url.search&&!url.hash;
 }catch{return false;}
}

const coordinate=(value:unknown)=>typeof value==="string"&&/^[A-Za-z0-9_-]{43}$/.test(value);

// Reconnect only verifies an existing signed grant. Keep the independently
// pinned public key usable when issuance is deliberately disabled by removing
// the private key. The same local activation guard still applies.
export async function loadOfflineReadingRuntimeVerificationKey(env:NodeJS.ProcessEnv=process.env){
 if(!offlineReadingRuntimeAllowed(env))throw unavailable();
 try{
  const pub=JSON.parse(env.POWERHUB_CBA_OFFLINE_PUBLIC_JWK??"");
  if(pub?.kty!=="EC"||pub.crv!=="P-256"||!coordinate(pub.x)||!coordinate(pub.y)||"d" in pub)throw unavailable();
  return await crypto.subtle.importKey("jwk",{kty:"EC",crv:"P-256",x:pub.x,y:pub.y},
   {name:"ECDSA",namedCurve:"P-256"},false,["verify"]);
 }catch{throw unavailable();}
}

// Never turn a coercible but malformed transport result into a durable receipt.
export function parseOfflineReadingWriterReceipt(data:unknown){
 if(!Array.isArray(data)||data.length!==1||!data[0]||typeof data[0]!=="object")throw serviceUnavailable();
 const row=data[0] as Record<string,unknown>;
 const raw=row.reading_id;
 const id=typeof raw==="number"||typeof raw==="string"&&/^[1-9][0-9]*$/.test(raw)&&raw===raw.trim()?Number(raw):NaN;
 if(!Number.isSafeInteger(id)||id<=0||typeof row.replayed!=="boolean"||
    !(row.status==="pending_review"||(row.replayed&&(row.status==="approved"||row.status==="rejected"))))
  throw serviceUnavailable();
 return {id,status:row.status,replayed:row.replayed};
}

// The public pin is independently configured; a malformed or mismatched key
// pair cannot reserve a device or issue a token. Never log JWK parsing errors.
export async function loadOfflineReadingRuntimeKeys(env:NodeJS.ProcessEnv=process.env){
 if(!offlineReadingRuntimeAllowed(env))throw unavailable();
 try{
  const priv=JSON.parse(env.POWERHUB_CBA_OFFLINE_PRIVATE_JWK??"");
  const pub=JSON.parse(env.POWERHUB_CBA_OFFLINE_PUBLIC_JWK??"");
  if(priv?.kty!=="EC"||pub?.kty!=="EC"||priv.crv!=="P-256"||pub.crv!=="P-256"||
    !coordinate(priv.d)||!coordinate(pub.x)||!coordinate(pub.y)||priv.x!==pub.x||priv.y!==pub.y||"d" in pub)throw unavailable();
  const algorithm={name:"ECDSA",namedCurve:"P-256"};
  const privateKey=await crypto.subtle.importKey("jwk",{kty:"EC",crv:"P-256",x:priv.x,y:priv.y,d:priv.d},algorithm,false,["sign"]);
  const publicKey=await loadOfflineReadingRuntimeVerificationKey(env);
  const challenge=crypto.getRandomValues(new Uint8Array(32));
  const signature=await crypto.subtle.sign({name:"ECDSA",hash:"SHA-256"},privateKey,challenge);
  if(!await crypto.subtle.verify({name:"ECDSA",hash:"SHA-256"},publicKey,signature,challenge))throw unavailable();
  return {privateKey,publicKey};
 }catch{throw unavailable();}
}
function deviceHeader(value:unknown){
 const result=uuid.safeParse(value);
 if(!result.success)throw denied();
 return result.data;
}
type Admin=ReturnType<typeof supabaseAdmin>;
type CandidateContext=Pick<TrpcContext,"req"|"user">;
type Actor={id:number;openId:string};
type FenceRequest={userId:string;deviceId:string;issuedAt:number;expiresAt:number};
type Draft=z.infer<typeof offlineFieldReviewDraft>;
type FieldGrant=z.infer<typeof grantInput>;
type WriterScope={tenantId:number;siteId:number;userPk:number};
async function cycleAt(tenantId:number,siteId:number,at:string,pinnedAdmin?:Admin){
 const {cycle,error}=await (pinnedAdmin?resolveMobileReadingCycle(tenantId,siteId,at,pinnedAdmin):resolveMobileReadingCycle(tenantId,siteId,at));
 return error?null:cycle;
}
async function reserveOfflineReading(admin:Admin,{userId,deviceId,issuedAt,expiresAt}:FenceRequest){
 const {data,error}=await admin.rpc("powerhub_cba_reserve_offline_reading_device",{
  p_user:userId,p_device:deviceId,p_issued:new Date(issuedAt*1000).toISOString(),p_until:new Date(expiresAt*1000).toISOString(),
 });
 if(error||!Array.isArray(data)||data.length>1)throw serviceUnavailable();
 if(!data.length)return null;
 const row=data[0],until=Date.parse(row.reserved_until)/1000;
 if(row.user_id!==userId||row.device_id!==deviceId||!Number.isSafeInteger(until))throw serviceUnavailable();
 return {userId:row.user_id,deviceId:row.device_id,reservedUntil:until};
}
async function offlineWrite(admin:Admin,scope:WriterScope,draft:Draft,pinned:boolean){
 const args={p_tenant_id:scope.tenantId,p_site_id:scope.siteId,p_user_id:scope.userPk,p_subscriber_id:draft.subscriberId,p_client_operation_id:draft.clientOperationId,p_reading_at:draft.readingAt,p_reading_value:draft.readingValue};
 const {data,error}=pinned?await admin.rpc("powerhub_cba_reconnect_offline_reading_candidate",args):await admin.rpc("powerhub_mobile_create_field_reading",{
  ...args,p_capture_method:"manual",p_image_key:null,p_image_hash:null,p_notes:null,p_is_reading_reset:false,p_field_verified:false,p_actor_tenant_role:"technician",p_latitude:null,p_longitude:null,
 });
 if(error?.code==="P0001"&&error.message==="MOBILE_READING_OUT_OF_ORDER")throw new TRPCError({code:"CONFLICT",message:"توجد قراءة معتمدة أحدث من تاريخ القراءة الحالية؛ يلزم مراجعة التاريخ دون تغيير المسودة."});
 if(error?.code==="23505")throw new TRPCError({code:"CONFLICT"});
 if(error?.code==="42501")throw denied();
 if(error)throw serviceUnavailable();
 return parseOfflineReadingWriterReceipt(data);
}
const localTransport={
 assertCurrent:()=>{},
 resolveEntitlement:(u:number,s:number)=>resolveSupabaseOfflineReadingEntitlement(u,s),
 resolveCycle:(t:number,s:number,a:string)=>cycleAt(t,s,a),
 loadScope:(t:number,u:number,s:number)=>loadMobileDeltaScope(t,u,s),
 loadFence:(t:number,s:number)=>mobileDeltaFence(t,s),
 loadRoster:(x:Parameters<typeof mobileBootstrapIds>[0])=>mobileBootstrapIds(x),
 reserve:(x:FenceRequest)=>reserveOfflineReading(supabaseAdmin(),x),
 writePendingReview:(s:WriterScope,d:Draft)=>offlineWrite(supabaseAdmin(),s,d,false),
};
type OfflineTransport=typeof localTransport;
// Unmounted CI-only transport. Keep the same verified actor, device, tenant,
// site, and admin object throughout. Never fall back to an ordinary online RPC.
export function createPinnedOfflineReadingRuntimeTransport(ctx:CandidateContext,siteId:number,deviceId:string):OfflineTransport{
 const pinned=ctx.req?.headers?getVerifiedCandidateReadContext(ctx.req):undefined;
 if(!pinned||ctx.user!==pinned.user||ctx.req.headers["x-powerhub-device-id"]!==deviceId)throw unavailable();
 const admin=pinned.admin,actor=Object.freeze({id:pinned.user.id,openId:pinned.user.openId});let tenantId:number|undefined;
 const assertCurrent=()=>{
  let origin:string;try{origin=new URL(resolveSupabaseAdminProjectUrl(process.env)).origin;}catch{throw unavailable();}
  if(process.env.GITHUB_ACTIONS!=="true"||process.env.GITHUB_REF!=="refs/heads/test/cba-runtime-integration-20261207"||!offlineReadingRuntimeAllowed()||getVerifiedCandidateReadContext(ctx.req)!==pinned||ctx.user!==pinned.user||ctx.req.headers["x-powerhub-device-id"]!==deviceId||pinned.authProjectUrl!==origin||pinned.user.id!==actor.id||pinned.user.openId!==actor.openId||pinned.user.accountStatus!=="active"||pinned.user.mustChangePassword!==false)throw unavailable();
 };
 if(!id.safeParse(actor.id).success||!uuid.safeParse(actor.openId).success||!id.safeParse(siteId).success||!uuid.safeParse(deviceId).success)throw denied();
 assertCurrent();
 const checked=async<T>(fn:()=>Promise<T>):Promise<T>=>{assertCurrent();try{return await fn();}finally{assertCurrent();}};
 const site=(s:number)=>{if(s!==siteId)throw denied();};const actorPk=(u:number)=>{if(u!==actor.id)throw denied();};const tenant=(t:number)=>{if(tenantId===undefined||t!==tenantId)throw denied();};
 const transport:OfflineTransport={assertCurrent,
  resolveEntitlement:(u,s)=>checked(async()=>{actorPk(u);site(s);const value=await resolveSupabaseOfflineReadingEntitlement(u,s,admin);if(value.siteId!==siteId||(tenantId!==undefined&&value.tenantId!==tenantId))throw denied();tenantId=value.tenantId;return value;}),
  resolveCycle:(t,s,a)=>checked(()=>{tenant(t);site(s);return cycleAt(t,s,a,admin);}),
  loadScope:(t,u,s)=>checked(()=>{tenant(t);actorPk(u);site(s);return loadMobileDeltaScope(t,u,s,admin);}),
  loadFence:(t,s)=>checked(()=>{tenant(t);site(s);return mobileDeltaFence(t,s,admin);}),
  loadRoster:x=>checked(()=>{tenant(x.tenantId);actorPk(x.userId);site(x.branchId);return mobileBootstrapIds(x,admin);}),
  reserve:x=>checked(()=>{if(tenantId===undefined||x.userId!==actor.openId||x.deviceId!==deviceId)throw denied();return reserveOfflineReading(admin,x);}),
  writePendingReview:(s,d)=>checked(()=>{tenant(s.tenantId);actorPk(s.userPk);site(s.siteId);site(d.siteId);return offlineWrite(admin,s,d,true);}),
 };
 return Object.freeze(transport);
}
// Shared issue/reconnect orchestration. Only the existing local route supplies
// localTransport; the candidate may be exercised on an isolated verified peer.
export async function issueOfflineReadingRuntime(actor:Actor,deviceId:string,siteId:number,keys:Awaited<ReturnType<typeof loadOfflineReadingRuntimeKeys>>,transport:OfflineTransport){
 if(!offlineReadingRuntimeAllowed())throw unavailable();
 transport.assertCurrent();
 const prepared:{value?:{scope:Awaited<ReturnType<typeof loadMobileDeltaScope>>;fence:Awaited<ReturnType<typeof mobileDeltaFence>>;ids:readonly number[]}}={};
 const grant=await issueOfflineReadingCandidate({userPk:actor.id,userId:actor.openId},deviceId,siteId,keys.privateKey,{
  now,resolveEntitlement:transport.resolveEntitlement,
  resolveCycle:async(tenantId,siteId,at)=>{
   const cycle=await transport.resolveCycle(tenantId,siteId,at);
   return cycle?{cycle_key:cycle.key,cycle_start_at:cycle.startAt,cycle_end_at:cycle.endAt}:null;
  },
  prepare:async({tenantId,siteId,userPk})=>{
   const [scope,fence]=await Promise.all([transport.loadScope(tenantId,userPk,siteId),transport.loadFence(tenantId,siteId)]);
   const page=await transport.loadRoster({tenantId,branchId:siteId,userId:userPk,distributed:scope.distributionEnabled,after:0,ceiling:fence.ceiling,limit:OFFLINE_READING_ROSTER_LIMIT});
   if(page.hasMore||page.ids.length>OFFLINE_READING_ROSTER_LIMIT||page.ids.some((id,i)=>!Number.isSafeInteger(id)||id<=(i===0?0:page.ids[i-1])))throw unavailable();
   prepared.value={scope,fence,ids:Object.freeze([...page.ids])};
   return true;
  },
  reserve:transport.reserve,
 });
 if(!grant)throw denied();
 const {tenantId,siteId:boundSite,userPk}=grant.binding;
 if(!prepared.value)throw unavailable();
 const {scope,fence,ids}=prepared.value;
 const [after,latestFence,access,liveCycle]=await Promise.all([
  transport.loadScope(tenantId,userPk,boundSite),transport.loadFence(tenantId,boundSite),
  transport.resolveEntitlement(userPk,boundSite),transport.resolveCycle(tenantId,boundSite,new Date().toISOString()),
 ]);
 if(scope.scopeVersion!==after.scopeVersion||access.tenantId!==tenantId||access.siteId!==boundSite||
    latestFence.highwater!==fence.highwater||latestFence.ceiling!==fence.ceiling||
    access.entitlementUntil<grant.expiresAt||!liveCycle||liveCycle.key!==grant.binding.cycleKey||
    liveCycle.startAt!==grant.binding.cycleStartAt||liveCycle.endAt!==grant.binding.cycleEndAt)throw unavailable();
 const roster=await signOfflineReadingRoster(keys.privateKey,grant.token,ids);
 const verified=await verifyOfflineReadingGrant(grant.token,keys.publicKey,grant.binding,now());
 if(verified?.expiresAt!==grant.expiresAt)throw unavailable();
 transport.assertCurrent();
 return {...grant,roster};
}
export async function reconnectOfflineReadingRuntime(actor:Actor,deviceId:string,draft:Draft,grant:FieldGrant,recoveryGrant:FieldGrant|undefined,publicKey:CryptoKey,transport:OfflineTransport){
 if(!offlineReadingRuntimeAllowed())throw unavailable();
 transport.assertCurrent();
 const result=await reconnectFieldReviewCandidate({userId:actor.openId,userPk:actor.id,deviceId},draft,grant,{
  key:publicKey,now,resolveEntitlement:transport.resolveEntitlement,resolveCycle:transport.resolveCycle,writePendingReview:transport.writePendingReview,
 },recoveryGrant);
 transport.assertCurrent();return result;
}
export const offlineReadingRuntimeRouter=router({
 issue:protectedProcedure.input(z.object({siteId:id}).strict()).mutation(async({ctx,input})=>{
  const deviceId=deviceHeader(ctx.req.headers["x-powerhub-device-id"]);
  const keys=await loadOfflineReadingRuntimeKeys();
  return issueOfflineReadingRuntime(ctx.user,deviceId,input.siteId,keys,localTransport);
 }),
 reconnectReview:protectedProcedure.input(offlineFieldReviewDraft.extend({grant:grantInput,recoveryGrant:grantInput.optional()}).strict()).mutation(async({ctx,input})=>{
  // Preserve ordinary tenant-retention/device middleware scope.
  const {grant,recoveryGrant,...draft}=input;
  const deviceId=deviceHeader(ctx.req.headers["x-powerhub-device-id"]);
  const publicKey=await loadOfflineReadingRuntimeVerificationKey();
  return reconnectOfflineReadingRuntime(ctx.user,deviceId,draft,grant,recoveryGrant,publicKey,localTransport);
 }),
});

const launchHex=(n:number)=>z.string().length(n).regex(/^[0-9a-f]+$/).refine(v=>!/^0+$/.test(v));
const launchTuple=z.object({origin:z.literal("https://wfsaitbkrxjufhihjyim.supabase.co"),projectRef:z.literal("wfsaitbkrxjufhihjyim"),epoch:z.literal(2),revision:launchHex(40),repairedSha:launchHex(64),catalogSha:launchHex(64),sourceInventorySha:launchHex(64),preparedInventorySha:launchHex(64)}).strict();
// Unmounted CI-only factory. The existing protectedProcedure remains intact;
// additional pinned dependencies do not grant any independent authority.
export function createPinnedOfflineReadingCandidateRouter(reviewed:ReviewedRuntimeTuple){
 const parsed=launchTuple.safeParse(reviewed),expected=parsed.success?Object.freeze(parsed.data):null;
 async function prepare(ctx:CandidateContext,siteId:number,deviceId:string){
  if(!expected||!ctx.user)throw unavailable();
  const transport=createPinnedOfflineReadingRuntimeTransport(ctx,siteId,deviceId),pinned=getVerifiedCandidateReadContext(ctx.req);
  if(!pinned||ctx.user!==pinned.user)throw unavailable();
  const actor=Object.freeze({id:ctx.user.id,openId:ctx.user.openId});const assertCurrent=transport.assertCurrent;
  const observe=async()=>{
   assertCurrent();let response;try{response=await pinned.admin.rpc("powerhub_cba_launch_lane_status_candidate",{p_lane:"offline",p_origin:expected.origin,p_project_ref:expected.projectRef,p_epoch:expected.epoch,p_revision:expected.revision,p_repaired_sha:expected.repairedSha,p_catalog_sha:expected.catalogSha,p_source_inventory_sha:expected.sourceInventorySha,p_prepared_inventory_sha:expected.preparedInventorySha});}catch{throw unavailable();}
   assertCurrent();if(response.error!==null||response.data!==true)throw unavailable();
  };
  await enforceSingleDeviceSession(ctx,"verified-candidate");assertCurrent();
  const skipPlatform=isActivePlatformAdmin(ctx.user)||isActivePlatformSupport(ctx.user);
  if(!skipPlatform){const maintenance=await readMaintenanceSettingForRequest(ctx,"verified-candidate");assertCurrent();if(maintenance?.is_enabled)throw new TRPCError({code:"PRECONDITION_FAILED",message:maintenance.message||"المنصة تحت الصيانة مؤقتاً. يرجى المحاولة لاحقاً."});}
  const access=await transport.resolveEntitlement(actor.id,siteId);assertCurrent();
  if(!skipPlatform){await enforceTenantWritableForRequest(ctx,{siteId,tenantId:access.tenantId},"verified-candidate");assertCurrent();}
  await observe();return {transport,actor,observe};
 }
 return router({
  issue:protectedProcedure.input(z.object({siteId:id}).strict()).mutation(async({ctx,input})=>{
   const deviceId=deviceHeader(ctx.req.headers["x-powerhub-device-id"]);const p=await prepare(ctx,input.siteId,deviceId);
   const keys=await loadOfflineReadingRuntimeKeys();p.transport.assertCurrent();
   const grant=await issueOfflineReadingRuntime(p.actor,deviceId,input.siteId,keys,p.transport);
   // A committed reservation may exist; never hand back a token after an
   // observed revocation or change of the exact verified request/device.
   await p.observe();p.transport.assertCurrent();return grant;
  }),
  reconnectReview:protectedProcedure.input(offlineFieldReviewDraft.extend({grant:grantInput,recoveryGrant:grantInput.optional()}).strict()).mutation(async({ctx,input})=>{
   const {grant,recoveryGrant,...draft}=input,deviceId=deviceHeader(ctx.req.headers["x-powerhub-device-id"]);const p=await prepare(ctx,draft.siteId,deviceId);
   const key=await loadOfflineReadingRuntimeVerificationKey();p.transport.assertCurrent();
   const result=await reconnectOfflineReadingRuntime(p.actor,deviceId,draft,grant,recoveryGrant,key,p.transport);p.transport.assertCurrent();return result;
  }),
 });
}
