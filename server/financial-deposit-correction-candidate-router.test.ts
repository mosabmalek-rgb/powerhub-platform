import {describe,expect,it} from "vitest";
import {candidateDepositRuntimeAllowed,confirmCandidateRequest,confirmCandidateApproval,confirmCandidatePreview,confirmCandidateReview,rejectCandidateApprovalError} from "./financial-deposit-correction-candidate-router";
const op="aabbccdd-1111-4111-8111-aabbccddeeff";
const local={NODE_ENV:"test",POWERHUB_CBA_LOCAL_DEPOSIT_CORRECTIONS:"1",SUPABASE_URL:"http://127.0.0.1:54321"};
describe("deposit correction candidate application boundary",()=>{
 it("allows only explicit unhosted loopback configuration",()=>{
  expect(candidateDepositRuntimeAllowed(local)).toBe(true);
  for(const patch of [{NODE_ENV:"production"},{POWERHUB_CLOUDFLARE_PAGES:"1"},{CF_PAGES:"1"},{POWERHUB_CLEAN_LAUNCH_PHASE:""},{VERCEL:"1"},{VERCEL_ENV:"preview"},{POWERHUB_CBA_LOCAL_DEPOSIT_CORRECTIONS:"0"},{SUPABASE_URL:"https://example.supabase.co"},{SUPABASE_URL:"http://127.0.0.1.example.com"},{VITE_SUPABASE_URL:"https://example.supabase.co"}])
   expect(candidateDepositRuntimeAllowed({...local,...patch})).toBe(false);
 });
 it("binds requests and approvals to exact operation and family, never certifies",()=>{
  expect(confirmCandidateRequest({operationId:op,status:"pending_review",replayed:false},"receipt",op).executionAuthorized).toBe(false);
  expect(()=>confirmCandidateRequest({operationId:op,status:"recovered",replayed:true},"receipt",op)).toThrow();
  expect(()=>confirmCandidateRequest({operationId:op,status:"corrected",replayed:false,executionAuthorized:false},"application",op)).toThrow();
  const approved={operationId:op,status:"compensated",refundPaymentId:21,refundGLEntryId:22,replayed:false,accountingCertification:"NOT_CERTIFIED"};
  expect(confirmCandidateApproval(approved,"receipt",op).candidateOnly).toBe(true);
  expect(()=>confirmCandidateApproval(approved,"refund",op)).toThrow();
  expect(()=>confirmCandidateApproval({...approved,refundGLEntryId:0},"receipt",op)).toThrow();
  expect(()=>confirmCandidateApproval({...approved,accountingCertification:"CERTIFIED"},"receipt",op)).toThrow();
 });
 it("maps only the exact cash-approval retry signal, and never an uncertain result",()=>{
  const busy={code:"40001",message:"CBA_DEPOSIT_APPROVAL_ACCOUNT_BUSY"};
  for(const kind of ["receipt","refund"] as const)
   expect(()=>rejectCandidateApprovalError(busy,kind)).toThrow(expect.objectContaining({code:"CONFLICT",message:expect.stringContaining("بنفس المعرّف")}));
  for(const [error,kind] of [[busy,"application"],[{...busy,message:"CBA_CORRECTION_PERIOD_SCOPE_CHANGED"},"receipt"],[{...busy,code:"55P03"},"refund"]] as const)
   expect(()=>rejectCandidateApprovalError(error,kind)).toThrow(expect.objectContaining({code:"INTERNAL_SERVER_ERROR"}));
 });
 it("requires exact scoped persisted evidence and a different reviewer",()=>{
  const row={operation_id:op,tenant_id:4,site_id:5,original_gl_id:6,requested_by:7,original_payment_id:8,reason:"documented source correction",refund_document_reference:"refund-ref-123",amount:50};
  expect(confirmCandidateReview(row,"receipt",4,5,op,7,null).canApprove).toBe(false);
  expect(confirmCandidateReview(row,"receipt",4,5,op,9,null).canApprove).toBe(true);
  expect(confirmCandidateReview(row,"receipt",4,5,op,9,9).canApprove).toBe(false);
  expect(()=>confirmCandidateReview(row,"receipt",4,3,op,9,null)).toThrow();
  expect(()=>confirmCandidateReview(row,"receipt",4,5,op,9,7)).toThrow();
  expect(()=>confirmCandidateReview(row,"refund",4,5,op,9,null)).toThrow();
  expect(()=>confirmCandidateReview(row,"receipt",4,5,op,9,undefined)).toThrow();
 });
 it("rejects incomplete or cash-moving noncash previews",()=>{
  const preview={operationId:op,status:"preview_only",executionAuthorized:false,accountingCertification:"NOT_CERTIFIED",amount:50,period:"2026-12",invoiceId:1,subscriberId:2,originalGLId:3,invoiceCreditBefore:50,invoiceCreditAfter:0,receivableBefore:0,receivableAfter:50,depositBefore:0,depositAfter:50,cashDelta:0,paymentDelta:0,paymentCompletionEventDelta:0,lotRestorations:[{allocationId:1,receiptId:2,amount:50}],proposedLines:[{code:"1200",side:"debit",amount:50},{code:"2260",side:"credit",amount:50}]};
  expect(confirmCandidatePreview(preview,op).candidateOnly).toBe(true);
  expect(()=>confirmCandidatePreview({...preview,cashDelta:1},op)).toThrow();
  for(const patch of [
   {invoiceCreditAfter:1},{receivableAfter:49},{depositAfter:51},
   {lotRestorations:[{allocationId:1,receiptId:2,amount:49}]},
   {lotRestorations:[{allocationId:1,receiptId:2,amount:25},{allocationId:1,receiptId:2,amount:25}]},
   {invoiceCreditBefore:50.001},
   {depositBefore:-1,depositAfter:49},{depositBefore:-100,depositAfter:-50},
  ])expect(()=>confirmCandidatePreview({...preview,...patch},op)).toThrow();
  const decimal={...preview,amount:0.29,invoiceCreditBefore:0.3,invoiceCreditAfter:0.01,
   receivableBefore:0.02,receivableAfter:0.31,depositBefore:0.01,depositAfter:0.3,
   lotRestorations:[{allocationId:1,receiptId:2,amount:0.1},{allocationId:2,receiptId:2,amount:0.19}],
   proposedLines:preview.proposedLines.map(l=>({...l,amount:0.29}))};
  expect(confirmCandidatePreview(decimal,op).amount).toBe(0.29);
  expect(()=>confirmCandidatePreview({...preview,proposedLines:[...preview.proposedLines].reverse()},op)).toThrow();
 });
});
