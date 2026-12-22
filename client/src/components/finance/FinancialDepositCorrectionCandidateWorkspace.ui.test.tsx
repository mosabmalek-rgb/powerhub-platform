// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import React from "react";
import {cleanup,fireEvent,render,screen,waitFor} from "@testing-library/react";
import {afterEach,beforeEach,describe,expect,it,vi} from "vitest";
import Workspace from "./FinancialDepositCorrectionCandidateWorkspace";
const op="aabbccdd-1111-4111-8111-aabbccddeeff";
const state=vi.hoisted(()=>({online:true,available:true,actor:9,reviewSite:1,sourceId:5,reviewFetching:false,previewCash:0,
 request:vi.fn(),approve:vi.fn(),refetch:vi.fn().mockResolvedValue({})}));
const query=(data:unknown,fetching=false)=>({data,isSuccess:true,isError:false,isFetchedAfterMount:true,isPlaceholderData:false,isFetching:fetching,refetch:state.refetch});
vi.mock("@/_core/hooks/useAuth",()=>({useAuth:()=>({user:{id:state.actor}})}));
vi.mock("@/lib/offline-connectivity",()=>({usePowerHubConnectivity:()=>({isOnline:state.online,isChecking:false}),getPowerHubConnectivitySnapshot:()=>state.online}));
vi.mock("@/lib/trpc",()=>({trpc:{powerhub:{depositCorrectionsCandidate:{
 availability:{useQuery:()=>query({siteId:1,available:state.available})},
 review:{useQuery:(args:{kind:string;operationId:string})=>query({siteId:state.reviewSite,kind:args.kind,operationId:args.operationId,
  sourceId:state.sourceId,originalGLId:20,amount:50,requestedBy:7,canApprove:state.actor!==7,
  reason:"وثيقة تصحيح محلية",reference:"document-123",status:"pending_review",candidateOnly:true,accountingCertification:"NOT_CERTIFIED"},state.reviewFetching)},
 previewApplication:{useQuery:(args:{operationId:string})=>query({operationId:args.operationId,originalGLId:20,amount:50,cashDelta:state.previewCash,
  paymentDelta:0,paymentCompletionEventDelta:0,receivableBefore:0,receivableAfter:50,depositBefore:0,depositAfter:50})},
 request:{useMutation:()=>({mutateAsync:state.request,isPending:false})},
 approve:{useMutation:()=>({mutateAsync:state.approve,isPending:false})},
}}}}));
const mount=(kind:"receipt"|"refund"|"application"="receipt")=>render(<Workspace siteId={1} sourceId={5} glEntryId={20} kind={kind}/>);
const enter=()=>fireEvent.change(screen.getByRole("textbox",{name:"معرّف العملية"}),{target:{value:op}});
const review=()=>{enter();fireEvent.click(screen.getByRole("button",{name:"جلب طلب قائم"}));};
beforeEach(()=>{
 Object.assign(state,{online:true,available:true,actor:9,reviewSite:1,sourceId:5,reviewFetching:false,previewCash:0});
 state.request.mockReset();state.approve.mockReset();state.refetch.mockClear();
});
afterEach(cleanup);
describe("local deposit correction workspace",()=>{
 it("hides financial controls when local availability or online state is false",()=>{
  state.available=false;mount();expect(screen.queryByRole("button",{name:"حفظ طلب محلي"})).not.toBeInTheDocument();
  cleanup();state.available=true;state.online=false;mount();
  expect(screen.queryByRole("textbox",{name:"معرّف العملية"})).not.toBeInTheDocument();
 });
 it("submits a source-scoped request and preserves the exact UUID after an ambiguous failure",async()=>{
  state.request.mockRejectedValueOnce(Error("unknown")).mockResolvedValueOnce({status:"pending_review"});
  mount();enter();
  fireEvent.change(screen.getByRole("textbox",{name:"سبب التصحيح"}),{target:{value:"تصحيح إيصال تأمين اختباري"}});
  fireEvent.change(screen.getByRole("textbox",{name:"مرجع المستند الفعلي"}),{target:{value:"document-123"}});
  const button=screen.getByRole("button",{name:"حفظ طلب محلي"});
  expect(button).toBeDisabled();
  fireEvent.click(screen.getByRole("checkbox",{name:/أؤكد مطابقة/}));fireEvent.click(button);
  await screen.findByText(/لم يتأكد حفظ الطلب/);
  expect(screen.getByRole("textbox",{name:"معرّف العملية"})).toBeDisabled();
  fireEvent.click(button);
  await waitFor(()=>expect(state.request).toHaveBeenCalledTimes(2));
  expect(state.request.mock.calls[0][0]).toEqual({siteId:1,kind:"receipt",sourceId:5,operationId:op,reason:"تصحيح إيصال تأمين اختباري",reference:"document-123"});
  expect(state.request.mock.calls[1][0]).toEqual(state.request.mock.calls[0][0]);
 });
 it("blocks self-approval, mismatched source and retained review data",()=>{
  state.actor=7;mount();review();
  expect(screen.getByRole("button",{name:"اعتماد محلي مستقل"})).toBeDisabled();
  cleanup();state.actor=9;state.sourceId=6;mount();review();
  expect(screen.queryByRole("button",{name:"اعتماد محلي مستقل"})).not.toBeInTheDocument();
  cleanup();state.sourceId=5;state.reviewFetching=true;mount();review();
  expect(screen.queryByRole("button",{name:"اعتماد محلي مستقل"})).not.toBeInTheDocument();
 });
 it("leaves a busy cash approval unposted and retries only after explicit review with the same identifier",async()=>{
  state.approve.mockRejectedValueOnce({data:{code:"CONFLICT"}}).mockResolvedValueOnce({replayed:false});
  mount("refund");review();
  const button=screen.getByRole("button",{name:"اعتماد محلي مستقل"});
  const ack=screen.getByRole("checkbox",{name:/راجعت المستند/});
  fireEvent.click(ack);fireEvent.click(button);
  await screen.findByText(/الحساب المالي مشغول.*لم يُرحّل التصحيح/);
  expect(state.approve).toHaveBeenCalledOnce();
  expect(state.request).not.toHaveBeenCalled();
  expect(screen.getByRole("textbox",{name:"معرّف العملية"})).toHaveValue(op);
  expect(button).toBeDisabled();expect(ack).not.toBeChecked();
  fireEvent.click(ack);fireEvent.click(button);
  await waitFor(()=>expect(state.approve).toHaveBeenCalledTimes(2));
  expect(state.approve.mock.calls[1]).toEqual(state.approve.mock.calls[0]);
 });
 it("requires an independent acknowledgement and zero-cash application preview",async()=>{
  state.previewCash=1;mount("application");review();
  expect(screen.getByRole("checkbox",{name:/راجعت المستند/})).toBeDisabled();
  expect(screen.getByRole("button",{name:"اعتماد محلي مستقل"})).toBeDisabled();
  cleanup();state.previewCash=0;state.approve.mockResolvedValue({replayed:false});mount("application");review();
  const button=screen.getByRole("button",{name:"اعتماد محلي مستقل"});
  expect(button).toBeDisabled();
  fireEvent.click(screen.getByRole("checkbox",{name:/راجعت المستند/}));fireEvent.click(button);
  await waitFor(()=>expect(state.approve).toHaveBeenCalledWith({siteId:1,kind:"application",operationId:op,confirmIndependentReview:true}));
 });
});
