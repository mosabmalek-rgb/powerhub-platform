// Unmounted read-only bridge. An observed decision does not authorize handlers.
import {z} from "zod";
import {authenticateSupabaseRequestForCandidate} from "./_core/supabase-auth";
import type {TrpcContext} from "./_core/context";
import {resolveSupabaseAuthProjectConfig} from "./supabase-project-config";
import {requireCandidateDepositCorrectionAccess} from "./financial-deposit-correction-candidate-router";
import {resolveSupabaseOfflineReadingEntitlement} from "./powerhub-supabase";
const origin="https://wfsaitbkrxjufhihjyim.supabase.co";
const hex=(n:number)=>z.string().length(n).regex(/^[0-9a-f]+$/).refine(v=>!/^0+$/.test(v));
const tuple=z.object({origin:z.literal(origin),projectRef:z.literal("wfsaitbkrxjufhihjyim"),epoch:z.literal(2),revision:hex(40),repairedSha:hex(64),catalogSha:hex(64),sourceInventorySha:hex(64),preparedInventorySha:hex(64)}).strict();
export type ReviewedRuntimeTuple=Readonly<z.infer<typeof tuple>>;
type Pinned=Awaited<ReturnType<typeof authenticateSupabaseRequestForCandidate>>;
type Actor=Pick<NonNullable<TrpcContext["user"]>,"id"|"openId">;
const scope=z.object({lane:z.enum(["finance","offline"]),siteId:z.number().int().positive().max(Number.MAX_SAFE_INTEGER)}).strict();
function result(decision:"unverified"|"denied"|"admitted-diagnostic"){
 return {decision,databaseDecisionObserved:decision!=="unverified",executionAuthorized:false as const,releaseAuthorized:false as const};
}
// The reviewed tuple belongs to an internal server-side release artifact,
// never browser input. A positive diagnostic is not mutation authority.
export async function observePinnedLaunchLane(pinned:Pinned,actor:Actor,siteId:number,lane:"finance"|"offline",reviewed:ReviewedRuntimeTuple){
 const tr=tuple.safeParse(reviewed),scoped=scope.safeParse({lane,siteId});
 if(!tr.success||!scoped.success||!Number.isSafeInteger(actor.id)||actor.id<=0||!/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(actor.openId)||
  !pinned.isCurrent()||pinned.authProjectUrl!==origin||pinned.user.id!==actor.id||pinned.user.openId!==actor.openId||pinned.user.accountStatus!=="active"||pinned.user.mustChangePassword!==false)return result("unverified");
 const expected=Object.freeze(tr.data);
 // Preserve the existing permission errors and reuse the same pinned admin.
 if(lane==="finance")await requireCandidateDepositCorrectionAccess(actor.id,siteId,pinned.admin);
 else await resolveSupabaseOfflineReadingEntitlement(actor.id,siteId,pinned.admin);
 if(!pinned.isCurrent())return result("unverified");
 try{
  const {data,error}=await pinned.admin.rpc("powerhub_cba_launch_lane_status_candidate",{
   p_lane:lane,p_origin:expected.origin,p_project_ref:expected.projectRef,p_epoch:expected.epoch,p_revision:expected.revision,p_repaired_sha:expected.repairedSha,p_catalog_sha:expected.catalogSha,p_source_inventory_sha:expected.sourceInventorySha,p_prepared_inventory_sha:expected.preparedInventorySha,
  });
  if(!pinned.isCurrent()||error!==null||typeof data!=="boolean")return result("unverified");
  return result(data?"admitted-diagnostic":"denied");
 }catch{return result("unverified");}
}
// Intended only after existing protectedProcedure device, maintenance and
// retention middleware. No route is mounted, and messaging stays closed.
export async function observeAuthenticatedLaunchLane(ctx:Pick<TrpcContext,"req"|"user">,siteId:number,lane:"finance"|"offline",reviewed:ReviewedRuntimeTuple){
 if(!ctx.user||!tuple.safeParse(reviewed).success||!scope.safeParse({siteId,lane}).success)return result("unverified");
 try{
  const cfg=resolveSupabaseAuthProjectConfig(process.env,{requireBrowserUrl:true});
  if(!process.env.SUPABASE_URL?.trim()||cfg.url!==origin)return result("unverified");
 }catch{return result("unverified");}
 const pinned=await authenticateSupabaseRequestForCandidate(ctx.req);
 return observePinnedLaunchLane(pinned,ctx.user,siteId,lane,reviewed);
}
