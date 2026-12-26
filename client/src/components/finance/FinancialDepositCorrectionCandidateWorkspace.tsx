import { useRef, useState } from "react";
import { useAuth } from "@/_core/hooks/useAuth";
import { Button } from "@/components/ui/button";
import { Input } from "@/components/ui/input";
import { trpc } from "@/lib/trpc";
import { hasAuthoritativeServerRead } from "@/lib/authoritative-server-read";
import { getPowerHubConnectivitySnapshot,usePowerHubConnectivity } from "@/lib/offline-connectivity";

type Kind="receipt"|"refund"|"application";
type Props={siteId:number;kind:Kind;sourceId:number;glEntryId:number};
const uuid=/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const label:Record<Kind,string>={receipt:"رد تعويضي لإيصال التأمين",refund:"استعادة مبلغ رد التأمين",application:"عكس تطبيق التأمين"};
export default function FinancialDepositCorrectionCandidateWorkspace(props:Props){
 const {user}=useAuth();
 if(!import.meta.env.DEV||!user)return null;
 return <ScopedWorkspace key={JSON.stringify([user.id,props.siteId,props.kind,props.sourceId,props.glEntryId])} {...props}/>;
}
function ScopedWorkspace({siteId,kind,sourceId,glEntryId}:Props){
 const {isOnline,isChecking}=usePowerHubConnectivity();
 const reachable=isOnline&&!isChecking&&getPowerHubConnectivitySnapshot()===true;
 const [operation,setOperation]=useState("");
 const [reason,setReason]=useState("");
 const [reference,setReference]=useState("");
 const [requestConfirmed,setRequestConfirmed]=useState(false);
 const [reviewConfirmed,setReviewConfirmed]=useState(false);
 const [loadReview,setLoadReview]=useState(false);
 const [locked,setLocked]=useState(false);
 const [notice,setNotice]=useState("");
 const running=useRef(false);
 const api=trpc.powerhub.depositCorrectionsCandidate;
 const availability=api.availability.useQuery({siteId},{enabled:reachable,staleTime:0,refetchOnWindowFocus:true});
 const available=reachable&&hasAuthoritativeServerRead(availability)&&availability.data?.siteId===siteId&&availability.data?.available===true;
 const op=operation.trim().toLowerCase();
 const validOp=uuid.test(op);
 const queryArgs={siteId,kind,operationId:validOp?op:"00000000-0000-4000-8000-000000000000"};
 const review=api.review.useQuery(queryArgs,{enabled:available&&validOp&&loadReview,staleTime:0,retry:false});
 const details=review.data;
 const reviewReady=available&&loadReview&&hasAuthoritativeServerRead(review)&&details?.operationId===op&&details.siteId===siteId
  &&details.kind===kind&&details.sourceId===sourceId&&details.originalGLId===glEntryId&&details.candidateOnly===true
  &&details.accountingCertification==="NOT_CERTIFIED";
 const preview=api.previewApplication.useQuery({siteId,operationId:queryArgs.operationId},{
  enabled:reviewReady&&kind==="application"&&details?.canApprove===true,staleTime:0,retry:false,
 });
 const previewReady=kind!=="application"||(hasAuthoritativeServerRead(preview)&&preview.data?.operationId===op
  &&preview.data?.originalGLId===glEntryId&&preview.data?.amount===details?.amount&&preview.data?.cashDelta===0
  &&preview.data?.paymentDelta===0&&preview.data?.paymentCompletionEventDelta===0);
 const request=api.request.useMutation({retry:false});
 const approve=api.approve.useMutation({retry:false});
 const busy=request.isPending||approve.isPending;
 const canRequest=available&&validOp&&!loadReview&&requestConfirmed&&reason.trim().length>=10&&reason.trim().length<=500
  &&(kind==="application"||(reference.trim().length>=8&&reference.trim().length<=160))&&!busy;
 const canApprove=reviewReady&&details?.canApprove===true&&previewReady&&reviewConfirmed&&!busy;
 async function submit(){
  if(!canRequest||running.current||getPowerHubConnectivitySnapshot()!==true)return;
  running.current=true;setLocked(true);setNotice("");
  const base={siteId,sourceId,operationId:op,reason:reason.trim()};
  try{
   const result=await request.mutateAsync(kind==="application"?{...base,kind}:{...base,kind,reference:reference.trim()});
   setNotice(result.status==="pending_review"?"تم حفظ الطلب المحلي للمراجعة المستقلة.":"الطلب مسجل سابقًا؛ لم تُنشأ حركة جديدة.");
   setRequestConfirmed(false);setLoadReview(true);
  }catch{setNotice("لم يتأكد حفظ الطلب. احتفظ بالمعرّف نفسه والبيانات نفسها عند إعادة المحاولة.");}
  finally{running.current=false;}
 }
 async function confirm(){
  if(!canApprove||running.current||getPowerHubConnectivitySnapshot()!==true)return;
  running.current=true;setLocked(true);setNotice("");
  try{
   const result=await approve.mutateAsync({siteId,kind,operationId:op,confirmIndependentReview:true});
   setNotice(result.replayed?"تم إثبات التصحيح المحلي السابق دون تكرار.":"اكتمل التصحيح المحلي؛ لا يمثل اعتمادًا محاسبيًا.");
   setReviewConfirmed(false);await review.refetch();
  }catch(error){
   const code=(error as {data?:{code?:unknown}}|null)?.data?.code;
   setNotice(kind!=="application"&&code==="CONFLICT"
    ?"الحساب المالي مشغول. لم يُرحّل التصحيح؛ أعد المحاولة بنفس المعرّف."
    :"لم يتأكد الاعتماد. أعِد جلب الطلب ولا تغير معرّف العملية.");
   setReviewConfirmed(false);await review.refetch();
  }
  finally{running.current=false;}
 }
 if(!available)return <p role="status" className="text-xs text-amber-200">مساحة التصحيح المحلية غير متاحة أو الاتصال والصلاحيات غير مؤكدين.</p>;
 return <section className="mt-2 space-y-3 rounded border border-amber-500/40 p-3" aria-label="مساحة التصحيح المحلية">
  <h5 className="font-semibold">اختبار محلي فقط — {label[kind]}</h5>
  <p className="text-xs text-amber-200">المصدر #{sourceId} / GL #{glEntryId}. لا تستخدم بيانات حقيقية؛ لا يوجد اعتماد مالي أو إذن إنتاج.</p>
  <label className="block">معرّف العملية
   <Input aria-label="معرّف العملية" dir="ltr" value={operation} disabled={locked||busy||loadReview} onChange={e=>{setOperation(e.target.value);setReviewConfirmed(false);}}/>
  </label>
  <Button type="button" size="sm" variant="outline" disabled={locked||busy||loadReview||typeof crypto.randomUUID!=="function"}
   onClick={()=>setOperation(crypto.randomUUID())}>إنشاء معرّف جديد</Button>
  <p className="text-xs">احتفظ بالمعرّف لإعادة المحاولة أو مشاركته مع المراجع المستقل.</p>
  {!loadReview?<>
   <label className="block">سبب التصحيح<Input aria-label="سبب التصحيح" value={reason} maxLength={500} disabled={locked||busy} onChange={e=>{setReason(e.target.value);setRequestConfirmed(false);}}/></label>
   {kind!=="application"?<label className="block">مرجع المستند الفعلي<Input aria-label="مرجع المستند الفعلي" value={reference} maxLength={160} disabled={locked||busy} onChange={e=>{setReference(e.target.value);setRequestConfirmed(false);}}/></label>:null}
   <label className="flex gap-2"><input type="checkbox" checked={requestConfirmed} disabled={busy} onChange={e=>setRequestConfirmed(e.target.checked)}/>أؤكد مطابقة مستند المصدر المحلي.</label>
   <div className="flex flex-wrap gap-2">
    <Button type="button" size="sm" disabled={!canRequest} onClick={()=>void submit()}>حفظ طلب محلي</Button>
    <Button type="button" size="sm" variant="outline" disabled={!validOp||busy} onClick={()=>{setLoadReview(true);setReviewConfirmed(false);}}>جلب طلب قائم</Button>
   </div>
  </>:<>
   {reviewReady&&details?<div className="space-y-1">
    <p>المبلغ: {details.amount} — مقدم الطلب: #{details.requestedBy}</p>
    <p>السبب: {details.reason}</p>
    {details.reference?<p>مرجع المستند: {details.reference}</p>:null}
    <p>الحالة: {details.status}</p>
    {kind==="application"&&details.canApprove&&previewReady&&preview.data?<p>الذمم: {preview.data.receivableBefore} ← {preview.data.receivableAfter}؛ التأمين: {preview.data.depositBefore} ← {preview.data.depositAfter}؛ الحركة النقدية: صفر.</p>:null}
    {details.canApprove?<label className="flex gap-2"><input type="checkbox" checked={reviewConfirmed} disabled={!previewReady||busy} onChange={e=>setReviewConfirmed(e.target.checked)}/>راجعت المستند والمبلغ والمصدر باستقلالية.</label>:<p>لا يمكن لهذا الحساب اعتماد الطلب في حالته الحالية.</p>}
    <Button type="button" size="sm" disabled={!canApprove} onClick={()=>void confirm()}>اعتماد محلي مستقل</Button>
   </div>:<p role="status">لم تُثبت تفاصيل الطلب لهذا المصدر والفرع.</p>}
   <Button type="button" size="sm" variant="outline" disabled={busy} onClick={()=>{setReviewConfirmed(false);void review.refetch();}}>تحديث الطلب</Button>
  </>}
  {notice?<p role="status">{notice}</p>:null}
 </section>;
}
