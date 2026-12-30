// Mounted local candidate runtime. Hosted activation requires a separate
// schema/release decision; no credentials or keys are accepted from a client.
import { TRPCError } from "@trpc/server";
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
async function cycleAt(tenantId:number,siteId:number,at:string){
 const {cycle,error}=await resolveMobileReadingCycle(tenantId,siteId,at);
 return error?null:cycle;
}
export const offlineReadingRuntimeRouter=router({
 issue:protectedProcedure.input(z.object({siteId:id}).strict()).mutation(async({ctx,input})=>{
  const deviceId=deviceHeader(ctx.req.headers["x-powerhub-device-id"]);
  const keys=await loadOfflineReadingRuntimeKeys();
  const prepared:{value?:{scope:Awaited<ReturnType<typeof loadMobileDeltaScope>>;
    fence:Awaited<ReturnType<typeof mobileDeltaFence>>;ids:readonly number[]}}={};
  const grant=await issueOfflineReadingCandidate({userPk:ctx.user.id,userId:ctx.user.openId},deviceId,input.siteId,keys.privateKey,{
   now,resolveEntitlement:resolveSupabaseOfflineReadingEntitlement,
   resolveCycle:async(tenantId,siteId,at)=>{
    const cycle=await cycleAt(tenantId,siteId,at);
    return cycle?{cycle_key:cycle.key,cycle_start_at:cycle.startAt,cycle_end_at:cycle.endAt}:null;
   },
   prepare:async({tenantId,siteId,userPk})=>{
    const [scope,fence]=await Promise.all([loadMobileDeltaScope(tenantId,userPk,siteId),mobileDeltaFence(tenantId,siteId)]);
    const page=await mobileBootstrapIds({tenantId,branchId:siteId,userId:userPk,
     distributed:scope.distributionEnabled,after:0,ceiling:fence.ceiling,limit:OFFLINE_READING_ROSTER_LIMIT});
    if(page.hasMore||page.ids.length>OFFLINE_READING_ROSTER_LIMIT||
      page.ids.some((id,i)=>!Number.isSafeInteger(id)||id<=(i===0?0:page.ids[i-1])))throw unavailable();
    prepared.value={scope,fence,ids:Object.freeze([...page.ids])};
    return true;
   },
   reserve:async({userId,deviceId,issuedAt,expiresAt})=>{
    const {data,error}=await supabaseAdmin().rpc("powerhub_cba_reserve_offline_reading_device",{
     p_user:userId,p_device:deviceId,p_issued:new Date(issuedAt*1000).toISOString(),p_until:new Date(expiresAt*1000).toISOString(),
    });
    if(error||!Array.isArray(data)||data.length>1)throw serviceUnavailable();
    if(!data.length)return null;
    const row=data[0],until=Date.parse(row.reserved_until)/1000;
    if(row.user_id!==userId||row.device_id!==deviceId||!Number.isSafeInteger(until))throw serviceUnavailable();
    return {userId:row.user_id,deviceId:row.device_id,reservedUntil:until};
   },
  });
  if(!grant)throw denied();
  const {tenantId,siteId,userPk}=grant.binding;
  if(!prepared.value)throw unavailable();
  const {scope,fence,ids}=prepared.value;
  // The fence must already be committed before issuing a signed roster.
  // Recheck mutable access and roster bounds against the earlier snapshot.
  const [after,latestFence,access,liveCycle]=await Promise.all([
   loadMobileDeltaScope(tenantId,userPk,siteId),mobileDeltaFence(tenantId,siteId),
   resolveSupabaseOfflineReadingEntitlement(userPk,siteId),cycleAt(tenantId,siteId,new Date().toISOString()),
  ]);
  if(scope.scopeVersion!==after.scopeVersion||access.tenantId!==tenantId||access.siteId!==siteId||
     latestFence.highwater!==fence.highwater||latestFence.ceiling!==fence.ceiling||
     access.entitlementUntil<grant.expiresAt||!liveCycle||liveCycle.key!==grant.binding.cycleKey||
     liveCycle.startAt!==grant.binding.cycleStartAt||liveCycle.endAt!==grant.binding.cycleEndAt)throw unavailable();
  const roster=await signOfflineReadingRoster(keys.privateKey,grant.token,ids);
  const verified=await verifyOfflineReadingGrant(grant.token,keys.publicKey,grant.binding,now());
  if(verified?.expiresAt!==grant.expiresAt)throw unavailable();
  // The client must use its independently provisioned public pin, not a key
  // supplied by this endpoint. The signed grant cannot authenticate a request.
  return {...grant,roster};
 }),
 reconnectReview:protectedProcedure.input(offlineFieldReviewDraft.extend({grant:grantInput,recoveryGrant:grantInput.optional()}).strict()).mutation(async({ctx,input})=>{
  // Keep siteId at the ordinary protectedProcedure input boundary so the
  // existing tenant-retention middleware sees the same site as the writer.
  const {grant,recoveryGrant,...draft}=input;
  const deviceId=deviceHeader(ctx.req.headers["x-powerhub-device-id"]);
  const publicKey=await loadOfflineReadingRuntimeVerificationKey();
  return reconnectFieldReviewCandidate({userId:ctx.user.openId,userPk:ctx.user.id,deviceId},draft,grant,{
   key:publicKey,now,resolveEntitlement:resolveSupabaseOfflineReadingEntitlement,resolveCycle:cycleAt,
   writePendingReview:async(scope,draft)=>{
    const {data,error}=await supabaseAdmin().rpc("powerhub_mobile_create_field_reading",{
     p_tenant_id:scope.tenantId,p_site_id:scope.siteId,p_user_id:scope.userPk,p_subscriber_id:draft.subscriberId,
     p_client_operation_id:draft.clientOperationId,p_reading_at:draft.readingAt,p_reading_value:draft.readingValue,
     p_capture_method:"manual",p_image_key:null,p_image_hash:null,p_notes:null,p_is_reading_reset:false,p_field_verified:false,
     p_actor_tenant_role:"technician",p_latitude:null,p_longitude:null,
    });
    if(error?.code==="P0001"&&error.message==="MOBILE_READING_OUT_OF_ORDER")throw new TRPCError({code:"CONFLICT",message:"توجد قراءة معتمدة أحدث من تاريخ القراءة الحالية؛ يلزم مراجعة التاريخ دون تغيير المسودة."});
    if(error?.code==="23505")throw new TRPCError({code:"CONFLICT"});
    if(error?.code==="42501")throw denied();
    if(error)throw serviceUnavailable();
    return parseOfflineReadingWriterReceipt(data);
   },
  },recoveryGrant);
 }),
});
