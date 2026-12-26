// @vitest-environment jsdom
import { act } from "react";
import { QuickDepositRecoveryGate } from "../components/QuickDepositRecoveryGate";
import { createRoot } from "react-dom/client";
import { expect, it, vi } from "vitest";
import type { PendingResult, RecoveryRequest } from "./quick-deposit-recovery-state-candidate";

const scope={tenantId:1,siteId:2,userId:3};
const receipt={outcome:"posted",operationId:"48e09b83-161e-4520-aa06-ea66c23424c0",paymentId:12} as const;
const none={outcome:"none"} as const;
function deferred<T>(){
  let resolve!: (result:T)=>void;
  const promise=new Promise<T>(done=>{resolve=done;});
  return {resolve,promise};
}
it("starts blocked after mount, waits for deliberate ack, and ignores an old scope reply after remount",async()=>{
  const container=document.createElement("div");
  document.body.appendChild(container);
  const root=createRoot(container);
  const prior=deferred<PendingResult>();
  const openNew=vi.fn();
  const transport=vi.fn<(request:RecoveryRequest)=>Promise<PendingResult>>()
    .mockResolvedValueOnce(receipt)
    .mockRejectedValueOnce(new Error("lost acknowledgement"))
    .mockReturnValueOnce(prior.promise)
    .mockResolvedValue(none);
  const mounted=async(active:typeof scope)=>act(async()=>{
    root.render(<QuickDepositRecoveryGate active={active} transport={transport} openNew={openNew}/>);
  });
  const button=(name:string)=>Array.from(container.querySelectorAll("button")).find(b=>b.textContent===name)!;
  const click=async(name:string)=>act(async()=>{button(name).click();});
  try{
    await mounted(scope);
    expect(transport).not.toHaveBeenCalled();
    expect(button("إيصال تأمين جديد").disabled).toBe(true);
    await click("تحقّق من العملية السابقة");
    expect(container.querySelector('[role="status"]')?.textContent).toContain("12");
    expect(transport).toHaveBeenCalledTimes(1);
    await click("تأكيد الاطلاع على الإيصال");
    expect(transport.mock.calls[1]?.[0].receipt).toEqual(receipt);
    expect(button("إيصال تأمين جديد").disabled).toBe(true);
    await click("تحقّق من العملية السابقة"); // Promise remains pending as the scope changes.
    await mounted({...scope,userId:4,siteId:5});
    await act(async()=>{prior.resolve(none);});
    expect(button("إيصال تأمين جديد").disabled).toBe(true);
    await click("تحقّق من العملية السابقة");
    expect(transport.mock.calls[3]?.[0].scope).toEqual({...scope,userId:4,siteId:5});
    expect(button("إيصال تأمين جديد").disabled).toBe(false);
    await act(async()=>{
      button("إيصال تأمين جديد").click();
      button("إيصال تأمين جديد").click();
    });
    expect(openNew).toHaveBeenCalledTimes(1);
    expect(button("إيصال تأمين جديد").disabled).toBe(true);
    await click("تحقّق من العملية السابقة");
    await click("إيصال تأمين جديد");
    expect(openNew).toHaveBeenCalledTimes(2);
  }finally{
    await act(async()=>root.unmount());
    container.remove();
  }
});
