import { normalizeArabicDecimal } from "@/lib/arabic-decimal";
import { useAuth } from "@/_core/hooks/useAuth";
import { getPowerHubDeviceId, getValidOfflineAuthLease, readOfflineAuthRevocationFence } from "@/lib/offline-auth";
import { createOfflineCaptureLeaseAdmission } from "@/lib/offline-capture-lease-admission";
import { usePowerHubConnectivity } from "@/lib/offline-connectivity";
import { trpc } from "@/lib/trpc";
import { withOfflineSyncLock } from "@/lib/offline-sync-lock";
import { inspectCandidateReadingGrant, enqueueCandidateGrantReading } from "@/lib/offline-reading-grant-candidate";
import { acknowledgePendingFieldReading, readPendingFieldReadings, type ManualReadingDraft } from "@/lib/offline-field-review-store-candidate";
import { fieldGrantMatchesScope, importFieldReadingPublicPin, readStoredFieldGrant, saveStoredFieldGrant, archiveExpiredFieldGrantAndSave, readArchivedFieldGrants, type FieldReadingScope } from "@/lib/offline-reading-runtime-store";
import type { OfflineReadingBinding } from "@shared/offline-reading-grant";
import { useEffect, useLayoutEffect, useRef, useState } from "react";

const pinConfiguration=import.meta.env.VITE_POWERHUB_CBA_OFFLINE_PUBLIC_JWK;
export const offlineFieldReadingUiConfigured=Boolean(pinConfiguration);
type Scope=Omit<FieldReadingScope,"deviceId">;
type Snapshot={ids:readonly number[];pending:number;expiresAt:number;valid:boolean;expired:boolean;bindingKey:string|null};
type ReadingInput={bindingKey:string;subscriber:string;value:string};
const cycleBindingKey=(b:OfflineReadingBinding|undefined)=>b
 ?JSON.stringify([b.userId,b.userPk,b.tenantId,b.siteId,b.deviceId,b.cycleKey,b.cycleStartAt,b.cycleEndAt]):null;

function FieldQueue({identity,online}:{identity:Scope;online:boolean}){
 const issue=trpc.powerhub.offlineReadings.issue.useMutation();
 const reconnect=trpc.powerhub.offlineReadings.reconnectReview.useMutation();
 const [snapshot,setSnapshot]=useState<Snapshot|null>(null);
 const [historicalPending,setHistoricalPending]=useState<number|null|undefined>(undefined);
 const [input,setInput]=useState<ReadingInput|null>(null);
 const visibleInput=input&&input.bindingKey===snapshot?.bindingKey?input:null;
 const changeInput=(field:"subscriber"|"value",value:string)=>{
  const bindingKey=snapshot?.bindingKey;
  if(bindingKey===undefined||bindingKey===null)return;
  setInput(prior=>{
   const current=prior?.bindingKey===bindingKey?prior:{bindingKey,subscriber:"",value:""};
   if(field==="subscriber")return current.subscriber===value?current:{...current,subscriber:value,value:""};
   return {...current,value};
  });
 };
 const [busy,setBusy]=useState(false);
 const [message,setMessage]=useState("");
 const alive=useRef(true);
 // React state may not be committed before a second event in the same turn.
 const operationInFlight=useRef(false);
 const latestOnline=useRef(online);
 const inspection=useRef(0);
 const identityFence=useRef(readOfflineAuthRevocationFence());
 // Remember a deadline observed by this document while its durable clock
 // update is in progress. A delayed inspection must not show the old roster.
 const observedExpiryMs=useRef(0);
 // Keep advancing from the last trusted-in-this-document time sample even
 // if the wall clock is moved back while the network request is in flight.
 const clockSample=useRef<{wall:number; monotonic:number}|null>(null);
 const observedNow=(authenticatedFloorMs=0)=>{
  const monotonic=performance.now();
  const last=clockSample.current;
  const elapsed=last?Math.max(0,monotonic-last.monotonic):0;
  const wall=Math.max(Date.now(),observedExpiryMs.current,authenticatedFloorMs,last?last.wall+elapsed:0);
  clockSample.current={wall,monotonic};
  return wall;
 };
 useLayoutEffect(()=>{
  latestOnline.current=online;
  setSnapshot(null);setHistoricalPending(undefined);
  return()=>{inspection.current++;};
 },[online]);
 useLayoutEffect(()=>{alive.current=true;return()=>{alive.current=false;inspection.current++;};},[]);
 const context=async()=>{
  const publicKey=await importFieldReadingPublicPin(pinConfiguration);
  if(!publicKey||!navigator.locks)throw new Error("لم تُهيأ حماية القراءات على هذا الجهاز.");
  const deviceId=await getPowerHubDeviceId();
  if(!alive.current)throw new Error("تغير نطاق الحساب.");
  if(!latestOnline.current&&!await getValidOfflineAuthLease(identity.userId))throw new Error("انتهت صلاحية الدخول المحلية.");
  return {scope:{...identity,deviceId},publicKey};
 };
 const inspect=async()=>{
  const attempt=++inspection.current;
  const fence=readOfflineAuthRevocationFence();
  const current=()=>alive.current&&attempt===inspection.current&&fence!==undefined&&fence===identityFence.current&&readOfflineAuthRevocationFence()===fence;
  try{
   const {scope,publicKey}=await context();
   const grant=await readStoredFieldGrant(scope);
   if(!current())return;
   if(!grant){setSnapshot(null);setHistoricalPending(null);return;}
   const grantState=await inspectCandidateReadingGrant(grant.token,{...grant,publicKey},Math.floor(observedNow()/1000));
   if(!current())return;
   // Storage metadata is not authorization. Only an authenticated grant
   // (including authenticated expiry) can select a local draft scope.
   if(!grantState){setSnapshot(null);setHistoricalPending(null);return;}
   // Keep unsent drafts across expiry without exposing the roster.
   const drafts=await readPendingFieldReadings(grant.binding);
   const leaseValid=latestOnline.current||Boolean(await getValidOfflineAuthLease(scope.userId));
   if(!current())return;
   if(!leaseValid){setSnapshot(null);setHistoricalPending(null);return;}
   const valid=grantState.state==="valid"&&observedNow(grantState.observedAt*1000)<grant.expiresAt*1000;
   const bindingKey=cycleBindingKey(grant.binding);
   const ids=valid?grantState.grant.roster:[];
   if(valid)setInput(prior=>prior&&prior.bindingKey===bindingKey&&
    (prior.subscriber===""||ids.includes(Number(prior.subscriber)))?prior:null);
   setSnapshot({ids,pending:drafts.length,expiresAt:grant.expiresAt,valid,bindingKey,
    expired:grantState.state==="expired"||(grantState.state==="valid"&&!valid)});
   // Only expose a count after authenticating the active scope and each
   // archived grant; these drafts are never added to the active sync list.
   try{
    const archives=await readArchivedFieldGrants(scope,grant.binding.tenantId,publicKey,Math.floor(observedNow()/1000));
    let count=0;
    for(const archived of archives){
     if(!current())return;
     count+=(await readPendingFieldReadings(archived.binding)).length;
    }
    const sameLease=latestOnline.current||Boolean(await getValidOfflineAuthLease(scope.userId));
    if(current())setHistoricalPending(sameLease?count:undefined);
   }catch{if(current())setHistoricalPending(null);}
  }catch{
   if(current()){setSnapshot(null);setHistoricalPending(null);}
  }
 };
 useEffect(()=>{
  const refresh=()=>{void inspect();};
  refresh();
  const timer=window.setInterval(refresh,5000);
  const storageChanged=()=>{
   if(readOfflineAuthRevocationFence()!==identityFence.current){inspection.current++;setSnapshot(null);setHistoricalPending(null);}
  };
  window.addEventListener("focus",refresh);
  window.addEventListener("storage",storageChanged);
  return()=>{window.clearInterval(timer);window.removeEventListener("focus",refresh);window.removeEventListener("storage",storageChanged);};
 },[online,identity.userId,identity.userPk,identity.siteId]);
 const deadline=snapshot?.valid?snapshot.expiresAt*1000:null;
 useEffect(()=>{
  if(deadline===null)return;
  const timer=window.setTimeout(()=>{
   observedExpiryMs.current=Math.max(observedExpiryMs.current,deadline);
   setSnapshot(current=>current?.expiresAt===deadline/1000
    ?{...current,ids:[],valid:false,expired:true}:current);
   void inspect(); // Persist the expiry observation in the existing grant clock store.
  },Math.max(0,deadline-observedNow()));
  return()=>window.clearTimeout(timer);
 },[deadline]);
 const perform=async(action:"issue"|"capture"|"sync"|"recover"|"rollover")=>{
  if(operationInFlight.current||!alive.current)return;
  operationInFlight.current=true;
  const issueFence=action==="issue"||action==="rollover"?readOfflineAuthRevocationFence():undefined;
  setBusy(true);setMessage("");
  try{
   const {scope,publicKey}=await context();
   // All operations use a shared cross-tab lock. The general financial
   // queue is never read or written here.
   const result=await withOfflineSyncLock({userId:scope.userPk,siteId:scope.siteId},async()=>{
    const prior=await readStoredFieldGrant(scope);
    const pins=prior?{...prior,publicKey}:null;
    if(!alive.current)throw new Error("تغير نطاق الحساب.");
    if(action==="issue"||action==="rollover"){
     const stillCurrent=()=>alive.current&&latestOnline.current&&navigator.onLine===true&&
      issueFence!==undefined&&issueFence===identityFence.current&&readOfflineAuthRevocationFence()===issueFence;
     if(!stillCurrent())throw new Error("يجب الاتصال بالخادم بجلسة صالحة لإصدار التصريح.");
     if(prior&&pins){
      const priorState=await inspectCandidateReadingGrant(prior.token,pins,Math.floor(observedNow()/1000));
      if(!priorState)throw new Error("تعذر التحقق من التصريح المحفوظ؛ لم يُستبدل التصريح أو تُحذف المسودات.");
      if(!stillCurrent())throw new Error("تغير نطاق الحساب أو الاتصال.");
      const pending=(await readPendingFieldReadings(prior.binding)).length;
      if(action==="rollover"){
       if(priorState.state!=="expired"||!pending)throw new Error("لا توجد مسودات من تصريح منتهٍ للحفظ للمراجعة.");
      }else if(pending)throw new Error("أرسل المسودات القائمة قبل تجديد التصريح.");
     }else if(action==="rollover"){
      throw new Error("لم يتأكد التصريح التاريخي؛ بقيت المسودات محفوظة.");
     }
     if(!stillCurrent())throw new Error("تغير نطاق الحساب أو الاتصال.");
     const grant=await issue.mutateAsync({siteId:scope.siteId});
     if(!stillCurrent()||!fieldGrantMatchesScope(grant,scope))throw new Error("لم يُحفظ تصريح مطابق. أعد التحقق.");
     if(action==="rollover"){
      if(!prior||!await archiveExpiredFieldGrantAndSave(scope,prior,grant,publicKey,stillCurrent))
       throw new Error("تعذر إصدار تصريح لدورة جديدة؛ بقي التصريح والمسودات السابقة محفوظين. استرد مسودات الدورة الحالية أولًا.");
      return "حُفظت المسودات التاريخية دون إرسال في هذه العملية. لم يتأكد استلامها. تم حفظ تصريح الدورة الجديدة.";
     }
     if(!await saveStoredFieldGrant(scope,grant,publicKey,prior?.token??null,stillCurrent))throw new Error("لم يُحفظ تصريح مطابق. أعد التحقق.");
     return "تم حفظ تصريح القراءات لهذا الجهاز والفرع.";
    }
    if(!prior||!pins)throw new Error("لا يوجد تصريح محفوظ.");
    const recovering=action==="recover";
    if(recovering){
     const state=await inspectCandidateReadingGrant(prior.token,pins,Math.floor(observedNow()/1000));
     if(!latestOnline.current||navigator.onLine!==true||state?.state!=="expired")
      throw new Error("استرداد المسودات المنتهية يتطلب اتصالًا وتصريحًا منتهيًا.");
     observedNow(state.observedAt*1000);
    }else{
     const state=await inspectCandidateReadingGrant(prior.token,pins,Math.floor(observedNow()/1000));
     if(state?.state!=="valid"||observedNow(state.observedAt*1000)>=prior.expiresAt*1000)
      throw new Error("لا يوجد تصريح صالح؛ المسودات محفوظة دون إرسال.");
    }
    if(action==="capture"){
     if(latestOnline.current||navigator.onLine!==false||!await getValidOfflineAuthLease(scope.userId))
      throw new Error("الإدخال المحلي متاح فقط عند انقطاع الاتصال وبجلسة محلية صالحة.");
     // Another tab may have saved a new cycle before this page could refresh.
     if(!visibleInput||visibleInput.bindingKey!==cycleBindingKey(prior.binding))
      throw new Error("تغيرت دورة القراءة. اختر المشترك وأدخل القراءة من جديد.");
     const draft:ManualReadingDraft={subscriberId:Number(visibleInput.subscriber),readingValue:normalizeArabicDecimal(visibleInput.value),
      clientOperationId:crypto.randomUUID(),readingAt:new Date().toISOString()};
     const admission=createOfflineCaptureLeaseAdmission(scope.userId,()=>alive.current&&!latestOnline.current);
     if(!alive.current||!await enqueueCandidateGrantReading(prior.token,pins,draft,admission))throw new Error("لم تُحفظ القراءة. تحقق من المشترك والقيمة والتصريح.");
     if(alive.current)setInput(current=>current===visibleInput?{...visibleInput,value:""}:current);
     return "تم حفظ القراءة محليًا للمراجعة فقط.";
    }
    if(!latestOnline.current||navigator.onLine!==true)throw new Error("أعد الاتصال وتسجيل الدخول قبل الإرسال.");
    const rows=await readPendingFieldReadings(prior.binding);
    // Fresh authorization remains in memory. Never replace the historical
    // grant while any of its drafts are awaiting exact acknowledgement.
    let recoveryGrant:Awaited<ReturnType<typeof issue.mutateAsync>>|undefined;
    let recoveryRoster:ReadonlySet<number>|undefined;
    if(recovering&&rows.length){
     if(!alive.current||!latestOnline.current||navigator.onLine!==true)throw new Error("تغير نطاق الحساب أو الاتصال.");
     const renewed=await issue.mutateAsync({siteId:scope.siteId});
     if(!alive.current||!latestOnline.current||navigator.onLine!==true||
       !fieldGrantMatchesScope(renewed,scope)||
       Object.entries(prior.binding).some(([key,v])=>renewed.binding[key as keyof typeof renewed.binding]!==v)||
       renewed.token===prior.token||renewed.expiresAt<=prior.expiresAt)
      throw new Error("تعذر الحصول على تصريح جديد لنفس الدورة والنطاق؛ المسودات محفوظة.");
     const verified=await inspectCandidateReadingGrant(renewed.token,{...renewed,publicKey},Math.floor(observedNow()/1000));
     if(verified?.state!=="valid"||observedNow(verified.observedAt*1000)>=renewed.expiresAt*1000)throw new Error("تعذر التحقق من التصريح الجديد؛ المسودات محفوظة.");
     recoveryGrant=renewed;
     recoveryRoster=new Set(verified.grant.roster);
    }
    const uploadDeadline=(recoveryGrant?.expiresAt??prior.expiresAt)*1000;
    let confirmed=0;
    let interrupted="";
    for(const row of rows){
     if(!alive.current||!latestOnline.current||navigator.onLine!==true)break;
     if(observedNow()>=uploadDeadline){ interrupted=" انتهت صلاحية تصريح الإرسال. أعد التحقق لاسترداد المسودات المتبقية."; break; }
     // A subscriber may have left the branch since capture. Keep that
     // historical draft locally without blocking other eligible readings.
     if(recoveryRoster&&!recoveryRoster.has(row.subscriberId)){
      continue;
     }
     const draft={subscriberId:row.subscriberId,clientOperationId:row.clientOperationId,
      readingValue:row.readingValue,readingAt:row.readingAt};
     // Keep the verified local roster immutable; send a detached wire payload.
     const grant={...prior,roster:{...prior.roster,ids:[...prior.roster.ids]}};
     let response: Awaited<ReturnType<typeof reconnect.mutateAsync>>;
     try{
      response=await reconnect.mutateAsync({...draft,siteId:scope.siteId,grant,...(recoveryGrant?{recoveryGrant:{...recoveryGrant,roster:{...recoveryGrant.roster,ids:[...recoveryGrant.roster.ids]}}}:{})});
     }catch(error){
      const code=(error as {data?:{code?:unknown}}|null)?.data?.code;
      // Only explicit row errors allow continuing. A lease/device/account failure
      // or an uncertain transport result stops the batch with all unconfirmed drafts intact.
      if(code!=="CONFLICT"&&code!=="BAD_REQUEST"){
       interrupted=" توقف الإرسال قبل تأكيد بقية القراءات. أعد التحقق من الاتصال والجلسة.";
       break;
      }
      continue;
     }
     try{
      if(!await acknowledgePendingFieldReading(prior.binding,draft,response))
       throw new Error("Unconfirmed receipt");
     }catch{
      interrupted=" لم يتأكد إيصال الحفظ.";
      break;
     }
     confirmed++;
    }
    const retained=rows.length-confirmed;
    return "تم تأكيد استلام "+confirmed+" قراءة للمراجعة."+
     (retained?" احتُفظ بـ "+retained+" مسودة لم يُؤكّد استلامها.":"")+interrupted;
   });
   if(!result.acquired)throw new Error("تعمل نافذة أخرى على قراءات هذا الفرع.");
   if(alive.current)setMessage(result.value??"");
  }catch(error){if(alive.current)setMessage(error instanceof Error?error.message:"تعذر إكمال العملية؛ احتُفظ بالمسودات.");}
  finally{operationInFlight.current=false;if(alive.current){setBusy(false);void inspect();}}
 };
 return <section className="space-y-4 rounded-xl border border-white/10 p-5">
  <p className="text-sm text-slate-300">هذه المساحة للقراءات الميدانية فقط. لا تصدر فواتير ولا تعتمد أو ترحل أي عملية مالية.</p>
  {snapshot?<p role="status">{snapshot.valid?"التصريح صالح حتى "+new Date(snapshot.expiresAt*1000).toLocaleString("ar-PS"):"التصريح غير صالح؛ المسودات محفوظة"} — المسودات: {snapshot.pending}</p>:<p>لا يوجد تصريح محفوظ لهذا الفرع والجهاز.</p>}
  {snapshot&&historicalPending===null?<p role="status" className="text-amber-200">تعذر التحقق من المسودات التاريخية؛ لا يُعرف وضع استلامها.</p>:null}
  {typeof historicalPending==="number"&&historicalPending>0?<p role="status" className="text-amber-200">مسودات دورات سابقة محفوظة للمراجعة: {historicalPending} (لم يُؤكّد استلامها)</p>:null}
  {online&&snapshot?.expired&&snapshot.pending>0?<p role="status" className="text-amber-200">
   التصريح المنتهي لا يسمح بالإرسال. يمكن محاولة الاسترداد بتصريح جديد لنفس الدورة. لا تحذف بيانات المتصفح؛ تبقى المسودات على هذا الجهاز.
  </p>:null}
  {online?<div className="flex flex-wrap gap-3">
   <button type="button" disabled={busy||Boolean(snapshot?.pending)} onClick={()=>void perform("issue")} className="rounded border px-4 py-2">إصدار أو تجديد التصريح</button>
   <button type="button" disabled={busy||!snapshot?.valid||!snapshot.pending} onClick={()=>void perform("sync")} className="rounded border px-4 py-2">إرسال القراءات للمراجعة</button>
   {snapshot?.expired&&snapshot.pending>0?<button type="button" disabled={busy} onClick={()=>void perform("recover")} className="rounded border px-4 py-2">استرداد مسودات الدورة الحالية بتصريح جديد</button>:null}
   {snapshot?.expired&&snapshot.pending>0?<button type="button" disabled={busy} onClick={()=>void perform("rollover")} className="rounded border px-4 py-2">حفظ مسودات الدورة السابقة للمراجعة وإصدار تصريح جديد</button>:null}
  </div>:snapshot?.valid?<form className="space-y-3" onSubmit={event=>{event.preventDefault();void perform("capture");}}>
   <label className="block">المشترك<select aria-label="المشترك" required value={visibleInput?.subscriber??""} onChange={event=>changeInput("subscriber",event.target.value)} className="block w-full rounded border bg-[#111823] p-2"><option value="">اختر رقم المشترك</option>{snapshot.ids.map(id=><option key={id} value={id}>{id}</option>)}</select></label>
   <label className="block">قراءة العداد<input aria-label="قراءة العداد" required inputMode="decimal" value={visibleInput?.value??""} onChange={event=>changeInput("value",event.target.value)} className="block w-full rounded border bg-[#111823] p-2"/></label>
   <button type="submit" disabled={busy} className="rounded border px-4 py-2">حفظ للمراجعة</button>
  </form>:null}
  {message&&<p role="status" className="text-amber-200">{message}</p>}
 </section>;
}

/** Deliberately isolated local queue route. It never mounts DashboardLayout
 * or grants access to a protected page. Online actions use authenticated RPCs;
 * offline actions require both the local login lease and the signed grant. */
export default function OfflineFieldReadingsPage({siteId}:{siteId:number}){
 const {user,isAuthenticated,loading,isOnlineAuthenticated,error}=useAuth();
 const {isOnline,isChecking}=usePowerHubConnectivity();
 const allowed=offlineFieldReadingUiConfigured&&Number.isSafeInteger(siteId)&&siteId>0&&
   Boolean(user&&user.role==="user"&&user.accountStatus==="active"&&!user.mustChangePassword&&
    isAuthenticated&&!loading&&!isChecking&&(!isOnline||isOnlineAuthenticated)&&
    !(error&&["FORBIDDEN","UNAUTHORIZED"].includes((error as {data?:{code?:string}}).data?.code??"")));
 return <main dir="rtl" className="mx-auto max-w-xl space-y-5 p-6 text-white">
  <h1 className="text-xl font-bold">القراءات الميدانية دون اتصال</h1>
  {allowed&&user?<FieldQueue key={JSON.stringify([user.openId,user.id,siteId])}
    identity={{userId:user.openId,userPk:user.id,siteId}} online={isOnline}/>:<p role="status">القراءات المحلية غير متاحة لهذا الحساب أو الجهاز. تحقق من تسجيل الدخول والتهيئة.</p>}
  <a className="block underline" href="/readings">العودة إلى القراءات المتصلة</a>
 </main>;
}
