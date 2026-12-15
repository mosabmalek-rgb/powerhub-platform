import {describe,it,expect} from "vitest";
import {validDepositCorrectionEvidence as valid} from "./financial-deposit-correction-evidence";
const row={sourceType:"payment",sourceId:"21",canReverseGLDirectly:false,accountingCertification:"NOT_CERTIFIED"};
const base={requiresOperationalCorrection:true,executionAuthorized:false,sourceAmount:50};
const receipt={...base,kind:"RECEIPT",dependentAllocationCount:1,dependentAllocationAmount:"50.00"};
const refund={...base,kind:"REFUND",allocationCount:1};
const application={...base,kind:"APPLICATION",invoiceId:42};
describe("candidate deposit correction evidence",()=>{
 it("accepts the three scoped read-only source contracts",()=>{
  expect(valid({...row,depositCorrection:receipt})).toBe(true);
  expect(valid({...row,depositCorrection:refund})).toBe(true);
  expect(valid({...row,sourceType:"deposit_application",depositCorrection:application})).toBe(true);
 });
 it("supports older reports and blocked missing-source evidence",()=>{
  expect(valid(row)).toBe(true);
  expect(valid({...row,depositCorrection:null})).toBe(true);
  expect(valid({...row,depositCorrection:{...receipt,sourceAmount:null,dependentAllocationCount:0,dependentAllocationAmount:0}})).toBe(true);
  expect(valid({...row,sourceType:"deposit_application",depositCorrection:{...application,sourceAmount:null,invoiceId:null}})).toBe(true);
 });
 it("rejects cross-source, malformed amounts, false certification and execution claims",()=>{
  for(const depositCorrection of [
   {...receipt,executionAuthorized:true},{...receipt,requiresOperationalCorrection:false},
   {...receipt,sourceAmount:0},{...receipt,sourceAmount:-1},{...receipt,sourceAmount:"1.001"},
   {...receipt,sourceAmount:"1e3"},{...receipt,sourceAmount:true},
   {...receipt,dependentAllocationCount:0},{...receipt,dependentAllocationCount:-1},
   {...receipt,dependentAllocationAmount:-50},{...receipt,dependentAllocationAmount:null},
   {...receipt,kind:"UNKNOWN"},{...receipt,extraAuthorization:true},application
  ])expect(valid({...row,depositCorrection})).toBe(false);
  expect(valid({...row,sourceId:"01",depositCorrection:receipt})).toBe(false);
  expect(valid({...row,sourceId:"9007199254740993",depositCorrection:receipt})).toBe(false);
  expect(valid({...row,canReverseGLDirectly:true,depositCorrection:receipt})).toBe(false);
  expect(valid({...row,accountingCertification:"CERTIFIED",depositCorrection:receipt})).toBe(false);
  expect(valid({...row,sourceType:"deposit_application",depositCorrection:{...application,invoiceId:0}})).toBe(false);
 });
});
