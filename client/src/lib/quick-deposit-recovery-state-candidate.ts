// Candidate-only quick-deposit recovery UI reducer; no I/O and no live route registration.
type Scope = Readonly<{ tenantId: number; siteId: number; userId: number }>;
type Posted = Readonly<{ outcome: "posted"; operationId: string; paymentId: number }>;
type Pending = Readonly<{ outcome: "enrolled"; operationId: string; paymentId?: null }>;
export type PendingResult = Posted | Pending | Readonly<{ outcome: "none"; operationId?: null; paymentId?: null }>;
export type RecoveryRequest = Readonly<{ scope: Scope; generation: number; kind: "pending"|"ack"; receipt?: Posted }>;
type View = "blocked"|"loading"|"clear"|"enrolled"|"posted"|"acknowledging";
type State = Readonly<{ scope: Scope; generation: number; view: View; entry?: Pending|Posted }>;
export const recoveryState = (scope: Scope): State => ({scope:{...scope},generation:0,view:"blocked"});
export function changeRecoveryScope(state: State, scope: Scope): State {
  return {...recoveryState(scope),generation:state.generation+1};
}
export function requestPending(state: State): readonly [State, RecoveryRequest] {
  const generation=state.generation+1;
  return [{...state,generation,view:"loading"},{scope:{...state.scope},generation,kind:"pending"}];
}
export function requestAcknowledgement(state: State): readonly [State, RecoveryRequest] | null {
  if(state.view!=="posted" || state.entry?.outcome!=="posted") return null;
  const generation=state.generation+1;
  return [{...state,generation,view:"acknowledging"},{scope:{...state.scope},generation,kind:"ack",receipt:{...state.entry}}];
}
function isCurrent(state: State, request: RecoveryRequest) {
  return request.generation===state.generation &&
    request.scope.tenantId===state.scope.tenantId && request.scope.siteId===state.scope.siteId &&
    request.scope.userId===state.scope.userId &&
    (request.kind==="pending"?state.view==="loading":state.view==="acknowledging");
}
const recoveryUuid = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i;
function confirmRecoveryResult(raw: unknown): PendingResult | null {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  const {outcome,operationId,paymentId}=raw as Record<string, unknown>;
  if (outcome==="none") return operationId==null && paymentId==null ? {outcome} : null;
  if (typeof operationId!=="string" || operationId.length!==36 || !recoveryUuid.test(operationId)) return null;
  if (outcome==="enrolled") return paymentId==null ? {outcome,operationId} : null;
  if (outcome==="posted" && typeof paymentId==="number" && Number.isSafeInteger(paymentId) && paymentId>0)
    return {outcome,operationId,paymentId};
  return null;
}
export function finishRecovery(state: State, request: RecoveryRequest, raw: unknown): State {
  if(!isCurrent(state,request)) return state;
  const result=confirmRecoveryResult(raw);
  if(request.kind==="ack"){
    // A null, pending, or mismatched success isn't evidence of acknowledgement.
    return result?.outcome==="posted" && result.operationId===request.receipt?.operationId &&
      result.paymentId===request.receipt?.paymentId
      ? {...state,view:"blocked",entry:undefined} // fresh pending lookup before starting another operation
      : {...state,view:"blocked"}; // no new receipt after uncertain acknowledgement
  }
  if(!result) return {...state,view:"blocked"};
  if(result.outcome==="none") return {...state,view:"clear",entry:undefined};
  return {...state,view:result.outcome,entry:{...result}};
}
export const canStartNewQuickDeposit = (state: State) => state.view==="clear";

// One confirmed empty slot permits opening one form, not writing a receipt.
export function consumeNewQuickDeposit(state: State): State | null {
  if (!canStartNewQuickDeposit(state)) return null;
  return {scope:state.scope,generation:state.generation+1,view:"blocked"};
}
