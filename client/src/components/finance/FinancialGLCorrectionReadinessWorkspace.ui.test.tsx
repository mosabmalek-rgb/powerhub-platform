// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import React from "react";
import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import Workspace from "./FinancialGLCorrectionReadinessWorkspace";

const state=vi.hoisted(()=>({error:false,fetching:false,placeholder:false,siteId:1,period:"2026-12",refetch:vi.fn()}));
vi.mock("@/lib/trpc",()=>({trpc:{powerhub:{reports:{financialGLCorrectionReadiness:{useQuery:()=>{
 const base={requiresOperationalCorrection:true,executionAuthorized:false,sourceAmount:50};
 const row={sourceType:"payment",sourceId:"5",status:"REQUIRES_SOURCE_SPECIFIC_CORRECTION",canPrepareAccrualSourceReversal:false};
 return {isSuccess:!state.error,isError:state.error,isLoading:false,isFetching:state.fetching,
  isFetchedAfterMount:true,isPlaceholderData:state.placeholder,refetch:state.refetch,
  data:{siteId:state.siteId,period:state.period,glOnlyReversalAllowed:false,accountingCertification:"NOT_CERTIFIED",
   isFinalFinancialAcceptance:false,hasMore:false,items:[
    {...row,entryId:1,depositCorrection:{...base,kind:"RECEIPT",dependentAllocationCount:1,dependentAllocationAmount:50}},
    {...row,entryId:2,depositCorrection:{...base,kind:"REFUND",allocationCount:0}},
    {...row,entryId:3,sourceType:"deposit_application",depositCorrection:{...base,kind:"APPLICATION",invoiceId:42}},
    {...row,entryId:4,depositCorrection:{...base,kind:"REFUND",sourceAmount:null,allocationCount:0}},
   ]}};
}}}}}}));
const mount=()=>{render(<Workspace siteId={1} period="2026-12" active/>);fireEvent.click(screen.getByRole("button",{name:"عرض فحص التصحيحات"}));};
beforeEach(()=>{Object.assign(state,{error:false,fetching:false,placeholder:false,siteId:1,period:"2026-12"});});
afterEach(cleanup);
describe("CB-A deposit correction report evidence",()=>{
 it("distinguishes all three paths and does not offer execution",()=>{
  mount();
  expect(screen.getByText("رد تعويضي لإيصال تأمين")).toBeInTheDocument();
  expect(screen.getAllByText("استعادة مبلغ رد التأمين")).toHaveLength(2);
  expect(screen.getByText("عكس تطبيق التأمين غير النقدي")).toBeInTheDocument();
  expect(screen.getByText(/الفاتورة المرتبطة: #42/)).toBeInTheDocument();
  expect(screen.getByText(/لم يُثبت مبلغ المصدر/)).toBeInTheDocument();
  expect(screen.getAllByText(/التنفيذ غير مصرح به/)).toHaveLength(4);
  expect(screen.queryByRole("button",{name:/تنفيذ|اعتماد|ترحيل/})).not.toBeInTheDocument();
 });
 it.each(["error","fetching","placeholder","site","period"])("hides retained or mismatched data: %s",fault=>{
  if(fault==="site")state.siteId=2;
  else if(fault==="period")state.period="2026-11";
  else if(fault==="error")state.error=true;
  else if(fault==="fetching")state.fetching=true;
  else state.placeholder=true;
  mount();
  expect(screen.queryByLabelText("أدلة تصحيح التأمين")).not.toBeInTheDocument();
  expect(screen.queryByText(/GL #1/)).not.toBeInTheDocument();
 });
});
