// Candidate application binding. Never authorize hosted financial execution.
import { TRPCError } from "@trpc/server";
import { z } from "zod";
import { protectedProcedure, router } from "./_core/trpc";
import type { TrpcContext } from "./_core/context";
import { resolveSupabaseAdminProjectUrl, supabaseAdmin } from "./supabase-admin";
import { requireSupabaseSiteRole } from "./powerhub-supabase";

const id=z.number().int().positive().max(Number.MAX_SAFE_INTEGER);
const operation=z.string().uuid().transform(v=>v.toLowerCase());
const kind=z.enum(["receipt","refund","application"]);
const scope=z.object({siteId:id,operationId:operation});
const sourceRequest=scope.extend({sourceId:id,reason:z.string().trim().min(10).max(500)});
const documentRequest=sourceRequest.extend({reference:z.string().trim().min(8).max(160)});
const requestInput=z.discriminatedUnion("kind",[
 documentRequest.extend({kind:z.literal("receipt")}).strict(),
 documentRequest.extend({kind:z.literal("refund")}).strict(),
 sourceRequest.extend({kind:z.literal("application")}).strict(),
]);
const approvalInput=scope.extend({kind,confirmIndependentReview:z.literal(true)}).strict();
const previewInput=scope.strict();
type Kind=z.infer<typeof kind>;
const terminal={receipt:"compensated",refund:"recovered",application:"corrected"} as const;

// Two independent server-side restrictions: explicit local opt-in and the
// existing SQL database-name guard. Neither trusts request data or browser env.
export function candidateDepositRuntimeAllowed(env:NodeJS.ProcessEnv=process.env):boolean {
 if(env.POWERHUB_CBA_LOCAL_DEPOSIT_CORRECTIONS!=="1"||
    !["test","development"].includes(env.NODE_ENV??"")||
    env.VERCEL||env.VERCEL_ENV||
    env.POWERHUB_CLOUDFLARE_PAGES!==undefined||env.CF_PAGES!==undefined||env.POWERHUB_CLEAN_LAUNCH_PHASE!==undefined||!env.SUPABASE_URL)return false;
 try{
  const url=new URL(resolveSupabaseAdminProjectUrl(env));
  return url.protocol==="http:"&&["127.0.0.1","[::1]","localhost"].includes(url.hostname)&&
   !url.username&&!url.password&&url.pathname==="/"&&!url.search&&!url.hash;
 }catch{return false;}
}
export async function requireCandidateDepositCorrectionAccess(userId:number,siteId:number,pinnedAdmin?:ReturnType<typeof supabaseAdmin>,assertCurrent:()=>void=()=>{}){
 const check=(cap:"collectPayments"|"viewFinancialReports")=>pinnedAdmin?requireSupabaseSiteRole(userId,siteId,["owner","manager","accountant"],cap,pinnedAdmin):requireSupabaseSiteRole(userId,siteId,["owner","manager","accountant"],cap);
 assertCurrent();
 const access=await check("collectPayments");
 assertCurrent();
 const financial=await check("viewFinancialReports");
 assertCurrent();
 if(financial.tenantId!==access.tenantId)throw new TRPCError({code:"FORBIDDEN",message:"تغير نطاق صلاحيات الفرع."});
 return access;
}
async function authorized(userId:number,siteId:number){
 if(!candidateDepositRuntimeAllowed())throw new TRPCError({code:"PRECONDITION_FAILED",message:"تصحيح التأمين التجريبي غير متاح في هذه البيئة."});
 return requireCandidateDepositCorrectionAccess(userId,siteId);
}
function unconfirmed():never{
 throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"لم يتأكد التصحيح. راجع العملية أو أعدها بنفس معرف العملية؛ لا تنشئ معرفًا جديدًا."});
}
export function rejectCandidateApprovalError(error:{code?:string;message?:string},kind:Kind):never{
 if(kind!=="application"&&error.code==="40001"&&error.message==="CBA_DEPOSIT_APPROVAL_ACCOUNT_BUSY")
  throw new TRPCError({code:"CONFLICT",message:"الحساب المالي مشغول بعملية أخرى. لم يُرحّل التصحيح؛ أعد المحاولة بنفس المعرّف."});
 return unconfirmed();
}
const responseBase=z.object({operationId:operation,replayed:z.boolean()});
const requestResponse=responseBase.extend({status:z.enum(["pending_review","compensated","recovered","corrected"]),executionAuthorized:z.literal(false).optional()}).strict();
const receiptApproval=responseBase.extend({status:z.literal("compensated"),refundPaymentId:id,refundGLEntryId:id,accountingCertification:z.literal("NOT_CERTIFIED")}).strict();
const refundApproval=responseBase.extend({status:z.literal("recovered"),recoveryPaymentId:id,recoveryGLEntryId:id,accountingCertification:z.literal("NOT_CERTIFIED")}).strict();
const applicationApproval=responseBase.extend({status:z.literal("corrected"),glEntryId:id,amount:z.number().positive().finite(),accountingCertification:z.literal("NOT_CERTIFIED")}).strict();
export function confirmCandidateRequest(raw:unknown,kind:Kind,operationId:string){
 const parsed=requestResponse.safeParse(raw);
 if(!parsed.success||parsed.data.operationId!==operationId||
   (parsed.data.status!=="pending_review"&&(parsed.data.status!==terminal[kind]||!parsed.data.replayed))||
   (kind==="application"&&parsed.data.executionAuthorized!==false))return unconfirmed();
 return {...parsed.data,kind,candidateOnly:true as const,accountingCertification:"NOT_CERTIFIED" as const,executionAuthorized:false as const};
}
export function confirmCandidateApproval(raw:unknown,kind:Kind,operationId:string){
 const parsed=(kind==="receipt"?receiptApproval:kind==="refund"?refundApproval:applicationApproval).safeParse(raw);
 if(!parsed.success||parsed.data.operationId!==operationId)return unconfirmed();
 return {...parsed.data,kind,candidateOnly:true as const,executionAuthorized:false as const};
}
const previewResponse=z.object({
 operationId:operation,status:z.literal("preview_only"),executionAuthorized:z.literal(false),
 accountingCertification:z.literal("NOT_CERTIFIED"),amount:z.number().positive().finite(),
 period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),invoiceId:id,subscriberId:id,originalGLId:id,
 invoiceCreditBefore:z.number(),invoiceCreditAfter:z.number(),receivableBefore:z.number(),receivableAfter:z.number(),
 depositBefore:z.number(),depositAfter:z.number(),cashDelta:z.literal(0),paymentDelta:z.literal(0),
 paymentCompletionEventDelta:z.literal(0),
 lotRestorations:z.array(z.object({allocationId:id,receiptId:id,amount:z.number().positive().finite()}).strict()).min(1),
 proposedLines:z.array(z.object({code:z.enum(["1200","2260"]),side:z.enum(["debit","credit"]),amount:z.number().positive().finite()}).strict()).length(2),
}).strict();
export function confirmCandidatePreview(raw:unknown,operationId:string){
 const parsed=previewResponse.safeParse(raw);
 if(!parsed.success||parsed.data.operationId!==operationId)return unconfirmed();
 const v=parsed.data;
 // Reconcile amounts in integer minor units; avoid binary floating-point
 // subtraction and reject malformed or unrepresentable financial evidence.
 const cents=(n:number)=>{
  const c=Math.round(n*100);
  return Number.isSafeInteger(c)&&Math.abs(n-c/100)<1e-7?c:null;
 };
 const values=[v.amount,v.invoiceCreditBefore,v.invoiceCreditAfter,v.receivableBefore,v.receivableAfter,v.depositBefore,v.depositAfter,...v.lotRestorations.map(l=>l.amount)].map(cents);
 if(values.some(n=>n===null))return unconfirmed();
 const [amount,creditBefore,creditAfter,dueBefore,dueAfter,depositBefore,depositAfter,...lots]=values as number[];
 const lotTotal=lots.reduce((a,b)=>a+b,0);
 if(amount<=0||creditBefore<0||creditAfter<0||dueBefore<0||dueAfter<0||depositBefore<0||depositAfter<0||creditBefore-creditAfter!==amount||
    dueAfter-dueBefore!==amount||depositAfter-depositBefore!==amount||
    lots.some(n=>n<=0)||!Number.isSafeInteger(lotTotal)||lotTotal!==amount||
    new Set(v.lotRestorations.map(l=>l.allocationId)).size!==v.lotRestorations.length)return unconfirmed();
 if(v.proposedLines[0].code!=="1200"||v.proposedLines[0].side!=="debit"||
    v.proposedLines[1].code!=="2260"||v.proposedLines[1].side!=="credit"||
    v.proposedLines.some(l=>l.amount!==v.amount))return unconfirmed();
 return {...v,candidateOnly:true as const};
}
const reviewInput=scope.extend({kind}).strict();
const reviewTables={
 receipt:{table:"financial_deposit_receipt_corrections_cba",source:"original_payment_id",reference:"refund_document_reference"},
 refund:{table:"financial_deposit_refund_recoveries_cba",source:"refund_payment_id",reference:"recovery_reference"},
 application:{table:"financial_deposit_application_corrections_cba",source:"adjustment_id",reference:null},
} as const;
const positiveId=z.number().int().positive().max(Number.MAX_SAFE_INTEGER);
const reviewRow=z.object({
 operation_id:operation,tenant_id:positiveId,site_id:positiveId,original_gl_id:positiveId,
 requested_by:positiveId,reason:z.string().trim().min(10).max(500),amount:z.number().positive().finite(),
}).passthrough();
export function confirmCandidateReview(raw:unknown,kind:Kind,tenantId:number,siteId:number,operationId:string,userId:number,approvedBy:unknown){
 const parsed=reviewRow.safeParse(raw);
 if(!parsed.success||parsed.data.operation_id!==operationId||parsed.data.tenant_id!==tenantId||parsed.data.site_id!==siteId)return unconfirmed();
 const v=parsed.data;
 const source=positiveId.safeParse(v[reviewTables[kind].source]);
 const referenceKey=reviewTables[kind].reference;
 const reference=referenceKey?z.string().trim().min(8).max(160).safeParse(v[referenceKey]):null;
 const approved=approvedBy===null?null:positiveId.safeParse(approvedBy);
 if(!source.success||(reference&&!reference.success)||(approved&&!approved.success))return unconfirmed();
 const checker=approved?.success?approved.data:null;
 if(checker!==null&&checker===v.requested_by)return unconfirmed();
 return {siteId,kind,operationId,sourceId:source.data,originalGLId:v.original_gl_id,amount:v.amount,
  reason:v.reason,reference:reference?.success?reference.data:null,requestedBy:v.requested_by,approvedBy:checker,
  status:checker===null?"pending_review" as const:terminal[kind],
  canApprove:checker===null&&v.requested_by!==userId,
  candidateOnly:true as const,accountingCertification:"NOT_CERTIFIED" as const,executionAuthorized:false as const};
}
type CandidateHandlerContext=Pick<TrpcContext,"req">&{user:NonNullable<TrpcContext["user"]>};
export type CandidateFinanceHandlerBinding={access:Awaited<ReturnType<typeof requireCandidateDepositCorrectionAccess>>;admin:()=>ReturnType<typeof supabaseAdmin>;assertCurrent:()=>void};
// Shared exact handlers; only the existing local binding is mounted.
export function createFinancialDepositCorrectionRouter(bind:(ctx:CandidateHandlerContext,siteId:number,operation:"query"|"mutation")=>Promise<CandidateFinanceHandlerBinding>,available:(ctx:CandidateHandlerContext,siteId:number)=>Promise<boolean>){return router({
 availability:protectedProcedure.input(z.object({siteId:id}).strict()).query(async({ctx,input})=>{
  return {siteId:input.siteId,available:await available(ctx,input.siteId)};
 }),
 review:protectedProcedure.input(reviewInput).query(async({ctx,input})=>{
  const binding=await bind(ctx,input.siteId,"query");const {access}=binding;binding.assertCurrent();
  const definition=reviewTables[input.kind];
  const fields=["operation_id","tenant_id","site_id","original_gl_id","requested_by","reason","amount",definition.source,
    ...(definition.reference?[definition.reference,"approved_by"]:[])].join(",");
  const admin=binding.admin();binding.assertCurrent();
  const {data,error}=await admin.from(definition.table).select(fields)
   .eq("tenant_id",access.tenantId).eq("site_id",input.siteId).eq("operation_id",input.operationId).maybeSingle();
  binding.assertCurrent();
  if(error)return unconfirmed();
  if(!data)throw new TRPCError({code:"NOT_FOUND",message:"لا يوجد طلب تصحيح مطابق في هذا الفرع."});
  const row=data as unknown as Record<string,unknown>;
  let approvedBy:unknown=row.approved_by;
  if(input.kind==="application"){
   binding.assertCurrent();
   const execution=await admin.from("financial_deposit_application_executions_cba").select("operation_id,approved_by")
    .eq("operation_id",input.operationId).maybeSingle();
   binding.assertCurrent();
   if(execution.error||(execution.data&&execution.data.operation_id!==input.operationId))return unconfirmed();
   approvedBy=execution.data?execution.data.approved_by:null;
  }
  return confirmCandidateReview(row,input.kind,access.tenantId,input.siteId,input.operationId,ctx.user.id,approvedBy);
 }),
 request:protectedProcedure.input(requestInput).mutation(async({ctx,input})=>{
  const binding=await bind(ctx,input.siteId,"mutation");const {access}=binding;binding.assertCurrent();
  const args={p_tenant:access.tenantId,p_site:input.siteId,p_maker:ctx.user.id,p_operation:input.operationId,p_reason:input.reason};
  const admin=binding.admin();binding.assertCurrent();
  const result=input.kind==="receipt"
   ?await admin.rpc("powerhub_cba_deposit_receipt_correction_request",{...args,p_payment:input.sourceId,p_reference:input.reference})
   :input.kind==="refund"
    ?await admin.rpc("powerhub_cba_deposit_refund_recovery_request",{...args,p_refund:input.sourceId,p_reference:input.reference})
    :await admin.rpc("powerhub_cba_deposit_application_correction_request",{...args,p_adjustment:input.sourceId});
  binding.assertCurrent();
  if(result.error)return unconfirmed();
  return confirmCandidateRequest(result.data,input.kind,input.operationId);
 }),
 approve:protectedProcedure.input(approvalInput).mutation(async({ctx,input})=>{
  const binding=await bind(ctx,input.siteId,"mutation");const {access}=binding;binding.assertCurrent();
  const args={p_tenant:access.tenantId,p_site:input.siteId,p_checker:ctx.user.id,p_operation:input.operationId};
  const admin=binding.admin();binding.assertCurrent();
  const result=input.kind==="receipt"
   ?await admin.rpc("powerhub_cba_deposit_receipt_correction_approve",args)
   :input.kind==="refund"
    ?await admin.rpc("powerhub_cba_deposit_refund_recovery_approve",args)
    :await admin.rpc("powerhub_cba_deposit_application_correction_approve",args);
  binding.assertCurrent();
  if(result.error)return rejectCandidateApprovalError(result.error,input.kind);
  return confirmCandidateApproval(result.data,input.kind,input.operationId);
 }),
 previewApplication:protectedProcedure.input(previewInput).query(async({ctx,input})=>{
  const binding=await bind(ctx,input.siteId,"query");const {access}=binding;binding.assertCurrent();
  const result=await binding.admin().rpc("powerhub_cba_deposit_application_correction_preview",{
   p_tenant:access.tenantId,p_site:input.siteId,p_operation:input.operationId,p_reviewer:ctx.user.id,
  });
  binding.assertCurrent();
  if(result.error)return unconfirmed();
  return confirmCandidatePreview(result.data,input.operationId);
 }),
});}
export const financialDepositCorrectionCandidateRouter=createFinancialDepositCorrectionRouter(
 async(ctx,siteId)=>({access:await authorized(ctx.user.id,siteId),admin:supabaseAdmin,assertCurrent:()=>{}}),
 async(ctx,siteId)=>{if(!candidateDepositRuntimeAllowed())return false;await authorized(ctx.user.id,siteId);return true;});
