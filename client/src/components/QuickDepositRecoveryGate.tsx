import { useLayoutEffect, useRef, useState } from "react";
import { canStartNewQuickDeposit, consumeNewQuickDeposit, finishRecovery, recoveryState, requestAcknowledgement, requestPending,
  type PendingResult, type RecoveryRequest } from "../lib/quick-deposit-recovery-state-candidate";

type Props = Readonly<{
  active: RecoveryRequest["scope"];
  transport: (request: RecoveryRequest)=>Promise<PendingResult>;
  openNew: ()=>void;
}>;

// Candidate only. The eventual caller supplies a current authenticated scope
// and an already authorized transport. This component never submits a receipt.
export function QuickDepositRecoveryGate(props: Props){
  const {tenantId,siteId,userId}=props.active;
  return <ScopedRecoveryGate key={JSON.stringify([tenantId,siteId,userId])} {...props}/>;
}
function ScopedRecoveryGate({active,transport,openNew}:Props){
  const [state,setState]=useState(()=>recoveryState(active));
  const current=useRef(state);
  const activeMount=useRef(true);
  useLayoutEffect(()=>{
    activeMount.current=true;
    return ()=>{activeMount.current=false;};
  },[]);
  const set=(value:typeof state)=>{current.current=value;setState(value);};
  async function send(kind:"pending"|"ack"){
    if(!activeMount.current || current.current.view==="loading" || current.current.view==="acknowledging")return;
    const transition=kind==="ack"?requestAcknowledgement(current.current):requestPending(current.current);
    if(!transition)return;
    const [next,request]=transition;
    set(next);
    let result:PendingResult|null=null;
    try{result=await transport(request);}catch{/* Unconfirmed requests keep new receipt blocked. */}
    if(activeMount.current)set(finishRecovery(current.current,request,result));
  }
  const busy=state.view==="loading"||state.view==="acknowledging";
  return <section dir="rtl" aria-label="التحقق من إيصال التأمين السابق">
    <button type="button" disabled={busy} onClick={()=>void send("pending")}>تحقّق من العملية السابقة</button>
    {state.view==="posted"&&state.entry?.outcome==="posted"&&
      <button type="button" onClick={()=>void send("ack")}>تأكيد الاطلاع على الإيصال</button>}
    <button type="button" disabled={!canStartNewQuickDeposit(state)} onClick={()=>{
      if(!activeMount.current)return;
      const next=consumeNewQuickDeposit(current.current);
      if(!next)return;
      set(next);
      openNew();
    }}>إيصال تأمين جديد</button>
    <p role="status">
      {state.view==="posted"&&state.entry?.outcome==="posted"? "عُثر على إيصال مسجّل: "+state.entry.paymentId:
       state.view==="enrolled"?"هناك عملية سابقة لم تُحسم. لم يُرسل إيصال جديد.":
       state.view==="clear"?"لا توجد عملية سابقة بانتظار التحقق.":
       busy?"جارٍ التحقق…":"تحقّق من نتيجة العملية السابقة قبل تسجيل إيصال جديد."}
    </p>
  </section>;
}
