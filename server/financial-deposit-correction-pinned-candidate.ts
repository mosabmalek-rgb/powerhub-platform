// Unmounted CI/disposable-only handler factory. The closed permanent status
// is only an extra precondition; the locked database RPC remains authority.
import {TRPCError} from "@trpc/server";
import {z} from "zod";
import {getVerifiedCandidateReadContext} from "./_core/supabase-auth";
import {enforceSingleDeviceSession,readMaintenanceSettingForRequest,enforceTenantWritableForRequest} from "./_core/request-security-transport";
import {isActivePlatformAdmin,isActivePlatformSupport} from "./platform-admin";
import {resolveSupabaseAdminProjectUrl} from "./supabase-admin";
import {candidateDepositRuntimeAllowed,createFinancialDepositCorrectionRouter,requireCandidateDepositCorrectionAccess} from "./financial-deposit-correction-candidate-router";
import type {ReviewedRuntimeTuple} from "./cba-launch-runtime-observer-candidate";
const hex=(n:number)=>z.string().length(n).regex(/^[0-9a-f]+$/).refine(v=>!/^0+$/.test(v));
const shape=z.object({origin:z.literal("https://wfsaitbkrxjufhihjyim.supabase.co"),projectRef:z.literal("wfsaitbkrxjufhihjyim"),epoch:z.literal(2),revision:hex(40),repairedSha:hex(64),catalogSha:hex(64),sourceInventorySha:hex(64),preparedInventorySha:hex(64)}).strict();
const unavailable=()=>new TRPCError({code:"PRECONDITION_FAILED",message:"تصحيح التأمين التجريبي غير متاح في هذه البيئة."});
const drift=()=>new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"لم يتأكد التصحيح. راجع العملية أو أعدها بنفس معرف العملية؛ لا تنشئ معرفًا جديدًا."});
export function createPinnedFinancialDepositCorrectionCandidateRouter(reviewed:ReviewedRuntimeTuple){
 const parse=shape.safeParse(reviewed),expected=parse.success?Object.freeze(parse.data):null;
 return createFinancialDepositCorrectionRouter(async(ctx,siteId,operation)=>{
  function local(){try{return process.env.GITHUB_ACTIONS==="true"&&process.env.GITHUB_REF==="refs/heads/test/cba-runtime-integration-20261207"&&candidateDepositRuntimeAllowed()?new URL(resolveSupabaseAdminProjectUrl()).origin:null;}catch{return null;}}
  const origin=local(),pinned=getVerifiedCandidateReadContext(ctx.req),deviceId=ctx.req?.headers?.["x-powerhub-device-id"];
  if(!expected||!origin||!pinned||pinned.authProjectUrl!==origin||ctx.user!==pinned.user||pinned.user.accountStatus!=="active"||pinned.user.mustChangePassword!==false||typeof deviceId!=="string"||!/^[0-9a-f-]{36}$/i.test(deviceId))throw unavailable();
  const assertCurrent=()=>{if(getVerifiedCandidateReadContext(ctx.req)!==pinned||ctx.user!==pinned.user||ctx.req.headers["x-powerhub-device-id"]!==deviceId||local()!==origin)throw drift();};
  assertCurrent();await enforceSingleDeviceSession(ctx,"verified-candidate");assertCurrent();
  const skipPlatform=isActivePlatformAdmin(ctx.user)||isActivePlatformSupport(ctx.user);
  if(!skipPlatform){
   const maintenance=await readMaintenanceSettingForRequest(ctx,"verified-candidate");assertCurrent();
   if(maintenance?.is_enabled)throw new TRPCError({code:"PRECONDITION_FAILED",message:maintenance.message||"المنصة تحت الصيانة مؤقتاً. يرجى المحاولة لاحقاً."});
  }
  const access=await requireCandidateDepositCorrectionAccess(ctx.user.id,siteId,pinned.admin,assertCurrent);assertCurrent();
  if(operation==="mutation"&&!skipPlatform){await enforceTenantWritableForRequest(ctx,{siteId,tenantId:access.tenantId},"verified-candidate");assertCurrent();}
  let response;try{response=await pinned.admin.rpc("powerhub_cba_launch_lane_status_candidate",{p_lane:"finance",p_origin:expected.origin,p_project_ref:expected.projectRef,p_epoch:expected.epoch,p_revision:expected.revision,p_repaired_sha:expected.repairedSha,p_catalog_sha:expected.catalogSha,p_source_inventory_sha:expected.sourceInventorySha,p_prepared_inventory_sha:expected.preparedInventorySha});}catch{throw unavailable();}
  assertCurrent();if(response.error!==null||response.data!==true)throw unavailable();
  return {access,admin:()=>{assertCurrent();return pinned.admin;},assertCurrent};
 },async()=>false);
}
