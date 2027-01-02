// Detached rehearsal. No fetch, credentials, database service keys, or runtime wiring.
import {previewWhatsAppInvoice,classifyWhatsAppTemplateResponse} from "./pr359-cba-whatsapp-template-preview.mjs";

const result=state=>({state,executionAuthorized:false,delivered:false,autoRetry:false});
const exact=(value,re)=>typeof value==="string" && re.exec(value)?.[0]===value;

export async function rehearseWhatsAppInvoice(input,fixture) {
 const preview=previewWhatsAppInvoice(input);
 const {job,route}=input;
 if(!preview||!exact(job.operationId,/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/))
  return result("invalid_invoice");
 const scope=Object.freeze({scope:job.scope,operationId:job.operationId,senderId:route.phoneNumberId,invoiceId:job.invoiceId,purpose:job.purpose});
 let claim;
 try {
  // A claim result is usable only after the adapter commits it. A thrown or
  // ambiguous return may hide a committed claim: never call the transport.
  claim=await fixture.commitAttempt(scope);
 } catch {
  return result("claim_unverified");
 }
 if(claim?.state==="already_exists")return result("already_claimed");
 if(claim?.state!=="committed" || claim.scope!==scope.scope ||
    claim.operationId!==scope.operationId || claim.senderId!==scope.senderId ||
    claim.invoiceId!==scope.invoiceId || claim.purpose!==scope.purpose)
  return result("claim_unverified");

 let observed;
 try {
  // The adapter here stands in for transport. Only the detached test uses it.
  const reply=await fixture.simulateSubmission(preview);
  observed=classifyWhatsAppTemplateResponse(reply?.status,reply?.body);
 } catch {
  observed=result("needs_reconciliation");
 }
 try {
  if(await fixture.recordObservation(scope,observed)!==true)
   return result("needs_reconciliation");
 } catch {
  return result("needs_reconciliation");
 }
 return result(observed.state);
}
