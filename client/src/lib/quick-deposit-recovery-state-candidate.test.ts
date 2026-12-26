import { describe, expect, it } from "vitest";
import { canStartNewQuickDeposit, changeRecoveryScope, finishRecovery, recoveryState,
  requestAcknowledgement, requestPending } from "./quick-deposit-recovery-state-candidate";
const scope={tenantId:1,siteId:2,userId:3};
const posted={outcome:"posted",operationId:"48e09b83-161e-4520-aa06-ea66c23424c0",paymentId:12} as const;
const none={outcome:"none",operationId:null,paymentId:null} as const;
const enrolled={...posted,outcome:"enrolled",paymentId:null} as const;
describe("candidate quick-deposit recovery",()=>{
  it("keeps new receipts blocked on unrecognized or inconsistent recovery results",()=>{
    const [waiting,request]=requestPending(recoveryState(scope));
    for (const result of [{outcome:"clear"},{outcome:"none",operationId:posted.operationId},
      {outcome:"none",paymentId:1},{...enrolled,paymentId:1},{...posted,paymentId:"1"},
      {...posted,operationId:posted.operationId+"\n"},{...posted,paymentId:0},[],null]) {
      const next=finishRecovery(waiting,request,result);
      expect(next.view).toBe("blocked");
      expect(canStartNewQuickDeposit(next)).toBe(false);
    }
  });
  it("ignores prior actor and site responses even after returning to original scope",()=>{
    const [waiting,oldRequest]=requestPending(recoveryState(scope));
    const changed=changeRecoveryScope(waiting,{...scope,siteId:4,userId:6});
    const [waitingAgain,requestAgain]=requestPending(changeRecoveryScope(changed,scope));
    expect(finishRecovery(waitingAgain,oldRequest,none)).toBe(waitingAgain);
    expect(canStartNewQuickDeposit(finishRecovery(waitingAgain,requestAgain,none))).toBe(true);
  });
  it("requires a successful current scoped lookup and does not turn pending into a new receipt",()=>{
    const [waiting,request]=requestPending(recoveryState(scope));
    expect(canStartNewQuickDeposit(waiting)).toBe(false);
    expect(canStartNewQuickDeposit(finishRecovery(waiting,request,null))).toBe(false);
    const recovered=finishRecovery(waiting,request,enrolled);
    expect(requestAcknowledgement(recovered)).toBeNull();
    expect(canStartNewQuickDeposit(recovered)).toBe(false);
  });
  it("requires explicit acknowledgement of the exact receipt plus a fresh lookup",()=>{
    const [waiting,request]=requestPending(recoveryState(scope));
    const recovered=finishRecovery(waiting,request,posted);
    expect(canStartNewQuickDeposit(recovered)).toBe(false);
    const [acking,ack]=requestAcknowledgement(recovered)!;
    expect(ack.receipt).toEqual(posted);
    expect(finishRecovery(acking,ack,{...posted,paymentId:99}).entry).toEqual(posted);
    const uncertain=finishRecovery(acking,ack,null);
    expect(canStartNewQuickDeposit(uncertain)).toBe(false);
    const [recheck,recheckRequest]=requestPending(uncertain);
    expect(finishRecovery(recheck,recheckRequest,posted).view).toBe("posted");
    const finished=finishRecovery(acking,ack,posted);
    expect(finished.entry).toBeUndefined();
    expect(canStartNewQuickDeposit(finished)).toBe(false);
    const [fresh,freshRequest]=requestPending(finished);
    expect(canStartNewQuickDeposit(finishRecovery(fresh,freshRequest,none))).toBe(true);
  });
  it("discards an acknowledgement resolving after a different identity became active",()=>{
    const [waiting,request]=requestPending(recoveryState(scope));
    const [acking,ack]=requestAcknowledgement(finishRecovery(waiting,request,posted))!;
    const changed=changeRecoveryScope(acking,{...scope,userId:9});
    expect(finishRecovery(changed,ack,posted)).toBe(changed);
    expect(changed.entry).toBeUndefined();
  });
});
