// Unmounted CI/disposable-only handler factory. The closed permanent status
// is only an extra precondition; the locked database RPC remains authority.
import {TRPCError} from "@trpc/server";
import {z} from "zod";
import type {TrpcContext} from "./_core/context";
import type {authenticateSupabaseRequestForCandidate} from "./_core/supabase-auth";
import {resolveSupabaseAdminProjectUrl} from "./supabase-admin";
import {candidateDepositRuntimeAllowed,createFinancialDepositCorrectionRouter,requireCandidateDepositCorrectionAccess} from "./financial-deposit-correction-candidate-router";
import type {ReviewedRuntimeTuple} from "./cba-launch-runtime-observer-candidate";
type Pinned=Awaited<ReturnType<typeof authenticateSupabaseRequestForCandidate>>;
const hex=(n:number)=>z.string().length(n).regex(/^[0-9a-f]+$/).refine(v=>!/^0+$/.test(v));
const shape=z.object({origin:z.literal("https://wfsaitbkrxjufhihjyim.supabase.co"),projectRef:z.literal("wfsaitbkrxjufhihjyim"),epoch:z.literal(2),revision:hex(40),repairedSha:hex(64),catalogSha:hex(64),sourceInventorySha:hex(64),preparedInventorySha:hex(64)}).strict();
const unavailable=()=>new TRPCError({code:"PRECONDITION_FAILED",message:"تصحيح التأمين التجريبي غير متاح في هذه البيئة."});
const drift=()=>new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"لم يتأكد التصحيح. راجع العملية أو أعدها بنفس معرف العملية؛ لا تنشئ معرفًا جديدًا."});
export function createPinnedFinancialDepositCorrectionCandidateRouter(pinnedFor:(req:TrpcContext["req"])=>Pinned|undefined,reviewed:ReviewedRuntimeTuple){
 const parse=shape.safeParse(reviewed),expected=parse.success?Object.freeze(parse.data):null;
 return createFinancialDepositCorrectionRouter(async(ctx,siteId)=>{
  function local(){try{return process.env.GITHUB_ACTIONS==="true"&&process.env.GITHUB_REF==="refs/heads/test/cba-runtime-integration-20261207"&&candidateDepositRuntimeAllowed()?new URL(resolveSupabaseAdminProjectUrl()).origin:null;}catch{return null;}}
  const origin=local(),pinned=pinnedFor(ctx.req);
  if(!expected||!origin||!pinned||!pinned.isCurrent()||pinned.authProjectUrl!==origin||pinned.user.id!==ctx.user.id||pinned.user.openId!==ctx.user.openId||pinned.user.accountStatus!=="active"||pinned.user.mustChangePassword!==false)throw unavailable();
  const assertCurrent=()=>{if(!pinned.isCurrent()||local()!==origin)throw drift();};
  const access=await requireCandidateDepositCorrectionAccess(ctx.user.id,siteId,pinned.admin);assertCurrent();
  let response;try{response=await pinned.admin.rpc("powerhub_cba_launch_lane_status_candidate",{p_lane:"finance",p_origin:expected.origin,p_project_ref:expected.projectRef,p_epoch:expected.epoch,p_revision:expected.revision,p_repaired_sha:expected.repairedSha,p_catalog_sha:expected.catalogSha,p_source_inventory_sha:expected.sourceInventorySha,p_prepared_inventory_sha:expected.preparedInventorySha});}catch{throw unavailable();}
  assertCurrent();if(response.error!==null||response.data!==true)throw unavailable();
  return {access,admin:()=>{assertCurrent();return pinned.admin;},assertCurrent};
 },async()=>false);
}
