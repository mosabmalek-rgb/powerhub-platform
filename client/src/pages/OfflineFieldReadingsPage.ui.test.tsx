// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, beforeEach, expect, it, vi } from "vitest";
import OfflineFieldReadingsPage from "./OfflineFieldReadingsPage";

vi.hoisted(()=>{vi.stubEnv("VITE_POWERHUB_CBA_OFFLINE_PUBLIC_JWK","test-pin");});
const mock=vi.hoisted(()=>({online:true,lease:vi.fn(),verify:vi.fn(),durableFloor:0,drafts:vi.fn(),grant:vi.fn(),reconnect:vi.fn(),issue:vi.fn(),ack:vi.fn(),enqueue:vi.fn(),save:vi.fn(),fence:vi.fn(),archiveSave:vi.fn(),archiveRead:vi.fn()}));
vi.mock("@/_core/hooks/useAuth",()=>({useAuth:()=>({
 user:{id:7,openId:"user",role:"user",accountStatus:"active"},
 isAuthenticated:true,isOnlineAuthenticated:true,
})}));
vi.mock("@/lib/offline-connectivity",()=>({usePowerHubConnectivity:()=>({isOnline:mock.online,isChecking:false})}));
vi.mock("@/lib/offline-auth",()=>({getPowerHubDeviceId:async()=>"device",getValidOfflineAuthLease:mock.lease,readOfflineAuthRevocationFence:()=>mock.fence()??null}));
vi.mock("@/lib/offline-reading-runtime-store",()=>({importFieldReadingPublicPin:async()=>({}),readStoredFieldGrant:mock.grant,saveStoredFieldGrant:mock.save,archiveExpiredFieldGrantAndSave:mock.archiveSave,readArchivedFieldGrants:mock.archiveRead,fieldGrantMatchesScope:(grant:any,scope:any)=>grant.binding.siteId===scope.siteId}));
vi.mock("@/lib/offline-reading-grant-candidate",()=>({
 authorizeCandidateReadingGrant:mock.verify,
 enqueueCandidateGrantReading:mock.enqueue,
 inspectCandidateReadingGrant:async(token:string,pins:{expiresAt:number},now:number)=>{
  const floor=Math.max(now,mock.durableFloor);
  const grant=await mock.verify(token,pins,floor);
  if(floor>=pins.expiresAt)return {state:"expired",observedAt:floor};
  return grant?{state:"valid",grant,observedAt:floor}:null;
 },
}));
vi.mock("@/lib/offline-field-review-store-candidate",()=>({readPendingFieldReadings:mock.drafts,acknowledgePendingFieldReading:mock.ack}));
vi.mock("@/lib/trpc",()=>({trpc:{powerhub:{offlineReadings:{
 issue:{useMutation:()=>({mutateAsync:mock.issue})},reconnectReview:{useMutation:()=>({mutateAsync:mock.reconnect})},
}}}}));
vi.mock("@/lib/offline-sync-lock",()=>({withOfflineSyncLock:async(_:unknown,work:()=>Promise<unknown>)=>({acquired:true,value:await work()})}));
beforeEach(()=>{mock.archiveRead.mockResolvedValue([]);});
afterEach(()=>{cleanup();mock.durableFloor=0;vi.unstubAllGlobals();vi.unstubAllEnvs();vi.useRealTimers();vi.resetAllMocks();});

it("does not read drafts for a grant that failed authentication",async()=>{
 vi.stubGlobal("navigator",{...navigator,locks:{},onLine:true});
 mock.online=true;
 mock.grant.mockResolvedValue({token:"invalid",expiresAt:Math.floor(Date.now()/1000)+100,binding:{siteId:11}});
 mock.verify.mockResolvedValue(null);
 mock.drafts.mockResolvedValue([{}]);
 render(<OfflineFieldReadingsPage siteId={11}/>);
 await act(async()=>{});
 expect(mock.verify).toHaveBeenCalledOnce();
 expect(mock.drafts).not.toHaveBeenCalled();
 expect(screen.queryByText(/المسودات: 1/)).toBeNull();
});

it("does not read drafts or replace an unauthenticated stored grant on renew",async()=>{
 vi.stubGlobal("navigator",{...navigator,locks:{},onLine:true});
 mock.online=true;
 mock.grant.mockResolvedValue({token:"invalid",expiresAt:Math.floor(Date.now()/1000)+100,binding:{siteId:11}});
 mock.verify.mockResolvedValue(null);
 render(<OfflineFieldReadingsPage siteId={11}/>);
 await act(async()=>{});
 await act(async()=>{fireEvent.click(screen.getByRole("button",{name:"إصدار أو تجديد التصريح"}));});
 expect(mock.verify.mock.calls.length).toBeGreaterThanOrEqual(2);
 expect(mock.drafts).not.toHaveBeenCalled();
 expect(mock.issue).not.toHaveBeenCalled();
 expect(screen.getByText(/تعذر التحقق من التصريح المحفوظ/)).toBeTruthy();
});

it("does not publish a stale online roster after going offline without a local lease",async()=>{
 vi.stubGlobal("navigator",{...navigator,locks:{}});
 mock.online=true;
 mock.grant.mockResolvedValue({token:"test",expiresAt:Math.floor(Date.now()/1000)+100});
 let finish!:(value:{roster:number[]})=>void;
 mock.verify.mockReturnValue(new Promise(resolve=>{finish=resolve;}));
 mock.drafts.mockResolvedValue([]);
 mock.lease.mockResolvedValue(null);
 const {rerender}=render(<OfflineFieldReadingsPage siteId={11}/>);
 await act(async()=>{});
 expect(mock.verify).toHaveBeenCalledOnce();
 mock.online=false;
 rerender(<OfflineFieldReadingsPage siteId={11}/>);
 await act(async()=>{finish({roster:[23]});});
 expect(screen.queryByRole("combobox")).toBeNull();
 expect(screen.queryByRole("option",{name:"23"})).toBeNull();
});

it("hides the roster at the deadline without deleting the pending draft count",async()=>{
 vi.stubGlobal("navigator",{...navigator,locks:{}});
 vi.useFakeTimers();
 vi.setSystemTime(new Date("2026-12-19T05:00:00.000Z"));
 mock.online=false;
 mock.lease.mockResolvedValue({});
 mock.grant.mockResolvedValue({token:"test",expiresAt:Math.floor(Date.now()/1000)+1});
 mock.verify.mockResolvedValue({roster:[23]});
 mock.drafts.mockResolvedValue([{}]);
 render(<OfflineFieldReadingsPage siteId={11}/>);
 await act(async()=>{});
 expect(screen.getByRole("option",{name:"23"})).toBeTruthy();
 await act(async()=>{await vi.advanceTimersByTimeAsync(1000);});
 expect(screen.queryByRole("combobox")).toBeNull();
 expect(screen.getByText(/المسودات: 1/)).toBeTruthy();
 expect(mock.verify).toHaveBeenLastCalledWith("test",expect.anything(),Math.floor(Date.now()/1000));
 // An inspection remains expired even if the browser time moves back.
 vi.setSystemTime(new Date("2026-12-19T05:00:00.000Z"));
 await act(async()=>{fireEvent.focus(window);});
 expect(mock.verify).toHaveBeenLastCalledWith("test",expect.anything(),Math.floor(Date.now()/1000)+1);
 expect(screen.queryByRole("combobox")).toBeNull();
});

const first={subscriberId:23,clientOperationId:"first",readingAt:"2026-12-19T05:00:00.000Z",readingValue:"15"};
const next={...first,subscriberId:24,clientOperationId:"next"};

async function renderSyncButton(clickCount=1){
 vi.stubGlobal("navigator",{...navigator,locks:{},onLine:true});
 mock.online=true;
 mock.grant.mockResolvedValue({token:"test",expiresAt:Math.floor(Date.now()/1000)+100,
  roster:{ids:[23,24]},binding:{siteId:11}});
 mock.verify.mockResolvedValue({roster:[23,24]});
 mock.drafts.mockResolvedValue([first,next]);
 mock.ack.mockResolvedValue(true);
 render(<OfflineFieldReadingsPage siteId={11}/>);
 await act(async()=>{});
 const button=screen.getByRole("button",{name:"إرسال القراءات للمراجعة"});
 await act(async()=>{for(let i=0;i<clickCount;i++)fireEvent.click(button);});
}

it.each(["CONFLICT","BAD_REQUEST"])("keeps a %s draft without preventing the next review",async(code)=>{
 const receipt={readingId:17};
 mock.reconnect.mockRejectedValueOnce({data:{code}}).mockResolvedValueOnce(receipt);
 await renderSyncButton();
 expect(mock.reconnect).toHaveBeenCalledTimes(2);
 expect(mock.ack).toHaveBeenCalledExactlyOnceWith({siteId:11},next,receipt);
 expect(screen.getByText(/استلام 1 .*احتُفظ بـ 1 مسودة/)).toBeTruthy();
});

it.each(["FORBIDDEN","UNAUTHORIZED","PRECONDITION_FAILED","SERVICE_UNAVAILABLE",undefined])(
 "stops on %s without acknowledging any draft",async(code)=>{
  mock.reconnect.mockRejectedValueOnce({data:{code}});
  await renderSyncButton();
  expect(mock.reconnect).toHaveBeenCalledTimes(1);
  expect(mock.ack).not.toHaveBeenCalled();
 });

it("stops at an unconfirmed receipt and does not attempt the next draft",async()=>{
 mock.reconnect.mockResolvedValueOnce({readingId:17});
 mock.ack.mockResolvedValueOnce(false);
 await renderSyncButton();
 expect(mock.reconnect).toHaveBeenCalledTimes(1);
 expect(mock.ack).toHaveBeenCalledTimes(1);
 expect(screen.getByText(/لم يتأكد إيصال الحفظ/)).toBeTruthy();
});

it("reports all unattempted drafts retained when connection drops between replies",async()=>{
 mock.reconnect.mockResolvedValueOnce({readingId:17});
 mock.ack.mockImplementationOnce(async()=>{
  vi.stubGlobal("navigator",{...navigator,locks:{},onLine:false});
  return true;
 });
 await renderSyncButton();
 expect(mock.reconnect).toHaveBeenCalledTimes(1);
 expect(mock.ack).toHaveBeenCalledTimes(1);
 expect(screen.getByText(/استلام 1 .*احتُفظ بـ 1 مسودة/)).toBeTruthy();
});

it("does not upload another draft when its grant expires between replies",async()=>{
 vi.useFakeTimers();
 vi.setSystemTime(new Date("2026-12-19T05:00:00.000Z"));
 const receipt={readingId:17};
 mock.reconnect.mockResolvedValueOnce(receipt);
 mock.ack.mockImplementationOnce(async()=>{vi.setSystemTime(new Date("2026-12-19T05:01:40.000Z"));return true;});
 await renderSyncButton();
 expect(mock.reconnect).toHaveBeenCalledTimes(1);
 expect(mock.ack).toHaveBeenCalledExactlyOnceWith({siteId:11},first,receipt);
 expect(screen.getByText(/استلام 1 .*احتُفظ بـ 1 مسودة .*انتهت صلاحية/)).toBeTruthy();
});
it("preserves unsent drafts when elapsed time reaches expiry despite a wall-clock rewind",async()=>{
 vi.useFakeTimers();
 vi.setSystemTime(new Date("2026-12-19T05:00:00.000Z"));
 const receipt={readingId:17};
 const monotonic=vi.spyOn(performance,"now").mockReturnValue(0);
 try{
  mock.reconnect.mockResolvedValueOnce(receipt);
  mock.ack.mockImplementationOnce(async()=>{
   vi.setSystemTime(new Date("2026-12-19T04:55:00.000Z"));
   monotonic.mockReturnValue(100_000);
   return true;
  });
  await renderSyncButton();
  expect(mock.reconnect).toHaveBeenCalledTimes(1);
  expect(mock.ack).toHaveBeenCalledExactlyOnceWith({siteId:11},first,receipt);
  expect(screen.getByText(/استلام 1 .*احتُفظ بـ 1 مسودة .*انتهت صلاحية/)).toBeTruthy();
 }finally{
  monotonic.mockRestore();
 }
});
it("reports exact partial progress after a request loses its reply",async()=>{
 const receipt={readingId:17};
 mock.reconnect.mockResolvedValueOnce(receipt).mockRejectedValueOnce(new Error("transport lost"));
 await renderSyncButton();
 expect(mock.reconnect).toHaveBeenCalledTimes(2);
 expect(mock.ack).toHaveBeenCalledExactlyOnceWith({siteId:11},first,receipt);
 expect(screen.getByText(/استلام 1 .*احتُفظ بـ 1 مسودة .*توقف الإرسال/)).toBeTruthy();
});

it("confines an in-flight receipt to the original branch after switching branches",async()=>{
 vi.stubGlobal("navigator",{...navigator,locks:{},onLine:true});
 mock.online=true;
 const branchDraft={...next,clientOperationId:"branch-12"};
 const receipt={readingId:17};
 mock.grant.mockImplementation(async(scope)=>({token:"site-"+scope.siteId,expiresAt:Math.floor(Date.now()/1000)+100,
  roster:{ids:[23,24]},binding:{siteId:scope.siteId}}));
 mock.verify.mockResolvedValue({roster:[23,24]});
 mock.drafts.mockImplementation(async(binding)=>binding.siteId===11?[first,next]:[branchDraft]);
 mock.ack.mockResolvedValue(true);
 let finish!:(value:typeof receipt)=>void;
 mock.reconnect.mockImplementationOnce(()=>new Promise<typeof receipt>(resolve=>{finish=resolve;}));
 const {rerender}=render(<OfflineFieldReadingsPage siteId={11}/>);
 await act(async()=>{});
 const send=()=>screen.getByRole("button",{name:"إرسال القراءات للمراجعة"});
 await act(async()=>{fireEvent.click(send());});
 expect(mock.reconnect).toHaveBeenCalledExactlyOnceWith(expect.objectContaining({siteId:11,clientOperationId:first.clientOperationId}));
 rerender(<OfflineFieldReadingsPage siteId={12}/>);
 await act(async()=>{finish(receipt);});
 expect(mock.reconnect).toHaveBeenCalledTimes(1);
 expect(mock.ack).toHaveBeenCalledExactlyOnceWith({siteId:11},first,receipt);
 expect(screen.queryByText(/تم تأكيد استلام/)).toBeNull();
 mock.reconnect.mockResolvedValueOnce({readingId:18});
 await act(async()=>{fireEvent.click(send());});
 expect(mock.reconnect).toHaveBeenCalledTimes(2);
 expect(mock.reconnect).toHaveBeenLastCalledWith(expect.objectContaining({siteId:12,clientOperationId:branchDraft.clientOperationId}));
 expect(mock.ack).toHaveBeenLastCalledWith({siteId:12},branchDraft,{readingId:18});
 expect(screen.getByText(/تم تأكيد استلام 1/)).toBeTruthy();
});

it("does not submit a second batch on rapid same-turn clicks",async()=>{
 const receipt={readingId:17};
 mock.reconnect.mockResolvedValue(receipt);
 await renderSyncButton(2);
 expect(mock.reconnect).toHaveBeenCalledTimes(2);
 expect(mock.ack).toHaveBeenCalledTimes(2);
});

it("retains expired drafts across online reconnect without issuing or writing",async()=>{
 vi.stubGlobal("navigator",{...navigator,locks:{},onLine:false});
 vi.useFakeTimers();
 vi.setSystemTime(new Date("2026-12-19T05:00:00.000Z"));
 mock.online=false;
 mock.lease.mockResolvedValue({});
 const expiresAt=Math.floor(Date.now()/1000)+1;
 mock.grant.mockResolvedValue({token:"test",expiresAt,binding:{siteId:11}});
 mock.verify.mockImplementation(async(_token,_pins,now)=>now<expiresAt?{roster:[23]}:null);
 mock.drafts.mockResolvedValue([first]);
 const {rerender}=render(<OfflineFieldReadingsPage siteId={11}/>);
 await act(async()=>{});
 expect(screen.getByRole("option",{name:"23"})).toBeTruthy();
 await act(async()=>{await vi.advanceTimersByTimeAsync(1000);});
 vi.stubGlobal("navigator",{...navigator,locks:{},onLine:true});
 mock.online=true;
 rerender(<OfflineFieldReadingsPage siteId={11}/>);
 await act(async()=>{});
 const issue=screen.getByRole("button",{name:"إصدار أو تجديد التصريح"}) as HTMLButtonElement;
 const submit=screen.getByRole("button",{name:"إرسال القراءات للمراجعة"}) as HTMLButtonElement;
 expect(issue.disabled).toBe(true);
 expect(submit.disabled).toBe(true);
 expect(screen.queryByRole("combobox")).toBeNull();
 expect(screen.getByText(/المسودات: 1/)).toBeTruthy();
 expect(screen.getByText(/لا تحذف بيانات المتصفح/)).toBeTruthy();
 fireEvent.click(issue);
 fireEvent.click(submit);
 expect(mock.issue).not.toHaveBeenCalled();
 expect(mock.reconnect).not.toHaveBeenCalled();
 expect(mock.ack).not.toHaveBeenCalled();
});

it.each([false,true])("keeps same-cycle recovery after a clock rewind (remount: %s)",async(remount)=>{
 vi.stubGlobal("navigator",{...navigator,locks:{},onLine:false});
 vi.useFakeTimers();
 const before=new Date("2026-12-19T05:00:00.000Z");
 vi.setSystemTime(before);
 mock.online=false;
 mock.lease.mockResolvedValue({});
 const expiresAt=Math.floor(Date.now()/1000)+1;
 const binding={siteId:11,cycleKey:"same-cycle"};
 const prior={token:"old",expiresAt,binding,roster:{ids:[23]}};
 const renewed={token:"new",expiresAt:expiresAt+100,binding,roster:{ids:[23]}};
 mock.grant.mockResolvedValue(prior);
 mock.verify.mockImplementation(async(token,_pins,now)=>token==="new"||now<expiresAt?{roster:[23]}:null);
 mock.drafts.mockResolvedValue([first]);
 mock.issue.mockResolvedValue(renewed);
 mock.reconnect.mockResolvedValue({readingId:17});
 mock.ack.mockResolvedValue(true);
 const {rerender,unmount}=render(<OfflineFieldReadingsPage siteId={11}/>);
 await act(async()=>{});
 expect(screen.getByRole("option",{name:"23"})).toBeTruthy();
 await act(async()=>{await vi.advanceTimersByTimeAsync(1000);});
 vi.setSystemTime(before);
 vi.stubGlobal("navigator",{...navigator,locks:{},onLine:true});
 mock.online=true;
 if(remount){
  unmount();
  mock.durableFloor=expiresAt; // Simulate the earlier authenticated IDB observation.
  render(<OfflineFieldReadingsPage siteId={11}/>);
 }else rerender(<OfflineFieldReadingsPage siteId={11}/>);
 await act(async()=>{});
 expect(screen.queryByRole("combobox")).toBeNull();
 expect((screen.getByRole("button",{name:"إرسال القراءات للمراجعة"}) as HTMLButtonElement).disabled).toBe(true);
 expect(mock.issue).not.toHaveBeenCalled();
 const button=screen.getByRole("button",{name:"استرداد مسودات الدورة الحالية بتصريح جديد"});
 await act(async()=>{fireEvent.click(button);});
 expect(mock.issue).toHaveBeenCalledExactlyOnceWith({siteId:11});
 expect(mock.verify).toHaveBeenCalledWith("new",expect.anything(),expiresAt);
 expect(mock.reconnect).toHaveBeenCalledExactlyOnceWith({...first,siteId:11,grant:prior,recoveryGrant:renewed});
 expect(mock.ack).toHaveBeenCalledExactlyOnceWith(prior.binding,first,{readingId:17});
});

it("advances recovered upload time from the previously authenticated durable clock",async()=>{
 vi.stubGlobal("navigator",{...navigator,locks:{},onLine:true});
 vi.useFakeTimers();
 vi.setSystemTime(new Date("2026-12-19T05:00:00.000Z"));
 mock.online=true;
 const now=Math.floor(Date.now()/1000);
 const binding={siteId:11,cycleKey:"same-cycle"};
 const prior={token:"old",expiresAt:now+20,binding,roster:{ids:[23]}};
 const renewed={token:"new",expiresAt:now+100,binding,roster:{ids:[23]}};
 mock.durableFloor=now+90;
 mock.grant.mockResolvedValue(prior);
 mock.verify.mockResolvedValue({roster:[23]});
 mock.drafts.mockResolvedValue([first,{...next,subscriberId:23}]);
 mock.issue.mockResolvedValue(renewed);
 const receipt={readingId:17};
 mock.reconnect.mockResolvedValue(receipt);
 const monotonic=vi.spyOn(performance,"now").mockReturnValue(0);
 try{
  mock.ack.mockImplementationOnce(async()=>{monotonic.mockReturnValue(10_000);return true;});
  render(<OfflineFieldReadingsPage siteId={11}/>);
  await act(async()=>{});
  const button=screen.getByRole("button",{name:"استرداد مسودات الدورة الحالية بتصريح جديد"});
  await act(async()=>{fireEvent.click(button);});
  expect(mock.verify).toHaveBeenCalledWith("new",expect.anything(),now+90);
  expect(mock.reconnect).toHaveBeenCalledExactlyOnceWith({...first,siteId:11,grant:prior,recoveryGrant:renewed});
  expect(mock.ack).toHaveBeenCalledExactlyOnceWith(binding,first,receipt);
  expect(screen.getByText(/استلام 1 .*احتُفظ بـ 1 مسودة .*انتهت صلاحية/)).toBeTruthy();
 }finally{
  monotonic.mockRestore();
 }
});

it.each([true,false])("explicit recovery submits only a fresh grant in the same cycle (%s)",async(sameCycle)=>{
 vi.stubGlobal("navigator",{...navigator,locks:{},onLine:true});
 vi.useFakeTimers();
 vi.setSystemTime(new Date("2026-12-19T05:00:00.000Z"));
 mock.online=true;
 const now=Math.floor(Date.now()/1000);
 const prior={token:"old",expiresAt:now-1,binding:{siteId:11,cycleKey:"old-cycle"},roster:{ids:[23]}};
 const renewed={token:"new",expiresAt:now+100,binding:{siteId:11,cycleKey:sameCycle?"old-cycle":"new-cycle"},roster:{ids:[23]}};
 mock.grant.mockResolvedValue(prior);
 mock.verify.mockImplementation(async(token)=>token==="new"?{roster:[23]}:null);
 mock.drafts.mockResolvedValue([first]);
 mock.issue.mockResolvedValue(renewed);
 mock.reconnect.mockResolvedValue({readingId:17});
 mock.ack.mockResolvedValue(true);
 render(<OfflineFieldReadingsPage siteId={11}/>);
 await act(async()=>{});
 expect(mock.issue).not.toHaveBeenCalled();
 const button=screen.getByRole("button",{name:"استرداد مسودات الدورة الحالية بتصريح جديد"});
 await act(async()=>{fireEvent.click(button);});
 expect(mock.issue).toHaveBeenCalledExactlyOnceWith({siteId:11});
 if(sameCycle){
  expect(mock.reconnect).toHaveBeenCalledExactlyOnceWith({...first,siteId:11,grant:prior,recoveryGrant:renewed});
  expect(mock.ack).toHaveBeenCalledExactlyOnceWith(prior.binding,first,{readingId:17});
 }else{
  expect(mock.reconnect).not.toHaveBeenCalled();
  expect(mock.ack).not.toHaveBeenCalled();
 }
});

it.each([true,false])("preserves excluded and unconfirmed drafts during recovery (receipt: %s)",async(confirmed)=>{
 vi.stubGlobal("navigator",{...navigator,locks:{},onLine:true});
 vi.useFakeTimers();
 vi.setSystemTime(new Date("2026-12-19T05:00:00.000Z"));
 mock.online=true;
 const now=Math.floor(Date.now()/1000);
 const binding={siteId:11,cycleKey:"current-cycle"};
 const prior={token:"old",expiresAt:now-1,binding,roster:{ids:[23,24]}};
 const renewed={token:"new",expiresAt:now+100,binding,roster:{ids:[24]}};
 mock.grant.mockResolvedValue(prior);
 mock.verify.mockImplementation(async(token)=>token==="new"?{roster:[24]}:null);
 mock.drafts.mockResolvedValue([first,next]);
 mock.issue.mockResolvedValue(renewed);
 const receipt={readingId:17};
 if(confirmed)mock.reconnect.mockResolvedValue(receipt);
 else mock.reconnect.mockRejectedValue(new Error("Connection lost"));
 mock.ack.mockResolvedValue(true);
 render(<OfflineFieldReadingsPage siteId={11}/>);
 await act(async()=>{});
 await act(async()=>{fireEvent.click(screen.getByRole("button",{name:"استرداد مسودات الدورة الحالية بتصريح جديد"}));});
 expect(mock.reconnect).toHaveBeenCalledExactlyOnceWith({...next,siteId:11,grant:prior,recoveryGrant:renewed});
 if(confirmed){
  expect(mock.ack).toHaveBeenCalledExactlyOnceWith(binding,next,receipt);
  expect(screen.getByText(/استلام 1 .*احتُفظ بـ 1 مسودة/)).toBeTruthy();
 }else{
  expect(mock.ack).not.toHaveBeenCalled();
 }
});

it("does not save an unsaved reading to a cycle another tab just installed",async()=>{
 vi.stubGlobal("navigator",{...navigator,locks:{},onLine:false});
 mock.online=false;
 mock.lease.mockResolvedValue({});
 mock.verify.mockResolvedValue({roster:[23]});
 mock.drafts.mockResolvedValue([]);
 const grant={token:"cycle-a",expiresAt:Math.floor(Date.now()/1000)+100,binding:{
  userId:"user",userPk:7,tenantId:4,siteId:11,deviceId:"device",cycleKey:"MONTHLY:2026-12-01",
  cycleStartAt:"2026-12-01T00:00:00Z",cycleEndAt:"2027-01-01T00:00:00Z",
 }};
 mock.grant.mockResolvedValue(grant);
 render(<OfflineFieldReadingsPage siteId={11}/>);
 await act(async()=>{});
 fireEvent.change(screen.getByRole("combobox"),{target:{value:"23"}});
 fireEvent.change(screen.getByRole("textbox"),{target:{value:"112.5"}});
 expect((screen.getByRole("textbox") as HTMLInputElement).value).toBe("112.5");
 mock.grant.mockResolvedValue({...grant,token:"cycle-b",binding:{...grant.binding,
  cycleKey:"MONTHLY:2027-01-01",cycleStartAt:"2027-01-01T00:00:00Z",cycleEndAt:"2027-02-01T00:00:00Z",
 }});
 // Submit before periodic or focus refresh, when the old input is still visible.
 await act(async()=>{fireEvent.submit(screen.getByRole("textbox").closest("form")!);});
 expect(mock.enqueue).not.toHaveBeenCalled();
 expect(screen.getByText(/تغيرت دورة القراءة/)).toBeTruthy();
 expect((screen.getByRole("textbox") as HTMLInputElement).value).toBe("");
 expect((screen.getByRole("combobox") as HTMLSelectElement).value).toBe("");
 expect(mock.ack).not.toHaveBeenCalled();
});

it("clears an unsaved reading when the technician switches subscribers",async()=>{
 vi.stubGlobal("navigator",{...navigator,locks:{},onLine:false});
 mock.online=false;
 mock.lease.mockResolvedValue({});
 mock.verify.mockResolvedValue({roster:[23,24]});
 mock.drafts.mockResolvedValue([]);
 mock.grant.mockResolvedValue({token:"same-cycle",expiresAt:Math.floor(Date.now()/1000)+100,
  binding:{siteId:11,cycleKey:"MONTHLY:2026-12-01"}});
 render(<OfflineFieldReadingsPage siteId={11}/>);
 await act(async()=>{});
 fireEvent.change(screen.getByRole("combobox"),{target:{value:"23"}});
 const reading=screen.getByRole("textbox") as HTMLInputElement;
 fireEvent.change(reading,{target:{value:"112.5"}});
 expect(reading.value).toBe("112.5");
 fireEvent.change(screen.getByRole("combobox"),{target:{value:"24"}});
 expect(reading.value).toBe("");
 expect(mock.enqueue).not.toHaveBeenCalled();
 expect(mock.ack).not.toHaveBeenCalled();
});

it.each(["١٢٫٣٤","۱۲٫۳۴"])("captures Arabic keyboard reading %s as an exact decimal",async(value)=>{
 vi.stubGlobal("navigator",{...navigator,locks:{},onLine:false});
 vi.stubGlobal("crypto",{randomUUID:()=>"6632d4ca-6b7a-4e8a-bbcf-36ff4f41db47"});
 mock.online=false;
 mock.lease.mockResolvedValue({});
 mock.verify.mockResolvedValue({roster:[23]});
 mock.drafts.mockResolvedValue([]);
 mock.enqueue.mockResolvedValue(true);
 mock.grant.mockResolvedValue({token:"same-cycle",expiresAt:Math.floor(Date.now()/1000)+100,
  binding:{siteId:11,cycleKey:"MONTHLY:2026-12-01"}});
 render(<OfflineFieldReadingsPage siteId={11}/>);
 await act(async()=>{});
 fireEvent.change(screen.getByRole("combobox"),{target:{value:"23"}});
 const reading=screen.getByRole("textbox");
 fireEvent.change(reading,{target:{value}});
 await act(async()=>{fireEvent.submit(reading.closest("form")!);});
 expect(mock.enqueue).toHaveBeenCalledExactlyOnceWith("same-cycle",expect.anything(),{
  subscriberId:23,readingValue:"12.34",clientOperationId:"6632d4ca-6b7a-4e8a-bbcf-36ff4f41db47",
  readingAt:expect.any(String)},{stillCurrent:expect.any(Function),leaseExpiresAt:expect.any(Function)});
 expect(mock.reconnect).not.toHaveBeenCalled();
});

it("invalidates a pending offline capture when the branch changes",async()=>{
 vi.stubGlobal("navigator",{...navigator,locks:{},onLine:false});
 vi.stubGlobal("crypto",{randomUUID:()=>"6632d4ca-6b7a-4e8a-bbcf-36ff4f41db47"});
 mock.online=false;
 const expiresAt=Date.now()+100_000;
 mock.lease.mockResolvedValue({expiresAt});
 mock.verify.mockResolvedValue({roster:[23]});
 mock.drafts.mockResolvedValue([]);
 let admission:{stillCurrent:()=>boolean;leaseExpiresAt:()=>Promise<number|undefined>}|undefined;
 let release!:()=>void;
 const held=new Promise<void>(resolve=>{release=resolve;});
 mock.enqueue.mockImplementation(async(_token,_pins,_draft,guard)=>{
  admission=guard;
  await held;
  return guard.stillCurrent();
 });
 mock.grant.mockResolvedValue({token:"same-cycle",expiresAt:Math.floor(expiresAt/1000),
  binding:{siteId:11,cycleKey:"MONTHLY:2026-12-01"}});
 const {rerender}=render(<OfflineFieldReadingsPage siteId={11}/>);
 await act(async()=>{});
 fireEvent.change(screen.getByRole("combobox"),{target:{value:"23"}});
 const reading=screen.getByRole("textbox");
 fireEvent.change(reading,{target:{value:"12.34"}});
 await act(async()=>{fireEvent.submit(reading.closest("form")!);});
 expect(admission?.stillCurrent()).toBe(true);
 expect(await admission?.leaseExpiresAt()).toBe(expiresAt);
 rerender(<OfflineFieldReadingsPage siteId={12}/>);
 expect(admission?.stillCurrent()).toBe(false);
 await act(async()=>{release();});
 expect(screen.queryByText(/تم حفظ القراءة محليًا/)).toBeNull();
 expect(mock.reconnect).not.toHaveBeenCalled();
});


it("refuses a grant returned after a peer-tab logout",async()=>{
 vi.stubGlobal("navigator",{...navigator,locks:{},onLine:true});
 mock.online=true;
 mock.grant.mockResolvedValue(null);
 let finish!:(grant:unknown)=>void;
 mock.issue.mockReturnValue(new Promise(resolve=>{finish=resolve;}));
 render(<OfflineFieldReadingsPage siteId={11}/>);
 await act(async()=>{fireEvent.click(screen.getByRole("button",{name:"إصدار أو تجديد التصريح"}));});
 expect(mock.issue).toHaveBeenCalledExactlyOnceWith({siteId:11});
 mock.fence.mockReturnValue("6632d4ca-6b7a-4e8a-bbcf-36ff4f41db47");
 await act(async()=>{finish({token:"new",binding:{siteId:11}});});
 expect(mock.save).not.toHaveBeenCalled();
 expect(screen.queryByText(/تم حفظ تصريح القراءات/)).toBeNull();
});

it("retains old-cycle drafts and exposes a separate new cycle without sending them",async()=>{
 vi.stubGlobal("navigator",{...navigator,locks:{},onLine:true});mock.online=true;
 const old={token:"old",expiresAt:Math.floor(Date.now()/1000)-10,binding:{siteId:11,tenantId:2,cycleKey:"old"},roster:{ids:[23]}};
 const fresh={...old,token:"fresh",expiresAt:Math.floor(Date.now()/1000)+100,binding:{...old.binding,cycleKey:"fresh"}};
 mock.grant.mockResolvedValue(old);mock.verify.mockResolvedValue({roster:[23]});
 mock.drafts.mockImplementation(async(binding)=>binding.cycleKey==="old"?[first]:[]);
 mock.issue.mockResolvedValue(fresh);
 mock.archiveSave.mockImplementation(async()=>{mock.grant.mockResolvedValue(fresh);mock.archiveRead.mockResolvedValue([old]);return true;});
 render(<OfflineFieldReadingsPage siteId={11}/>);await act(async()=>{});
 expect((screen.getByRole("button",{name:"إصدار أو تجديد التصريح"}) as HTMLButtonElement).disabled).toBe(true);
 await act(async()=>{fireEvent.click(screen.getByRole("button",{name:"حفظ مسودات الدورة السابقة للمراجعة وإصدار تصريح جديد"}));});
 expect(mock.archiveSave).toHaveBeenCalledExactlyOnceWith({userId:"user",userPk:7,siteId:11,deviceId:"device"},old,fresh,expect.anything(),expect.any(Function));
 expect(screen.getByText(/مسودات دورات سابقة محفوظة للمراجعة: 1/)).toBeTruthy();
 expect(screen.getByText(/المسودات: 0/)).toBeTruthy();
 expect(mock.reconnect).not.toHaveBeenCalled();expect(mock.ack).not.toHaveBeenCalled();expect(mock.save).not.toHaveBeenCalled();
});
it.each(["cas-denied","peer-logout"])("retains the active historical grant on %s",async(mode)=>{
 vi.stubGlobal("navigator",{...navigator,locks:{},onLine:true});mock.online=true;
 const old={token:"old",expiresAt:Math.floor(Date.now()/1000)-10,binding:{siteId:11,tenantId:2,cycleKey:"old"},roster:{ids:[23]}};
 const fresh={...old,token:"fresh",expiresAt:Math.floor(Date.now()/1000)+100,binding:{...old.binding,cycleKey:"fresh"}};
 mock.grant.mockResolvedValue(old);mock.verify.mockResolvedValue({roster:[23]});mock.drafts.mockResolvedValue([first]);
 mock.issue.mockImplementation(async()=>{if(mode==="peer-logout")mock.fence.mockReturnValue("rotated");return fresh;});
 mock.archiveSave.mockResolvedValue(false);
 render(<OfflineFieldReadingsPage siteId={11}/>);await act(async()=>{});
 await act(async()=>{fireEvent.click(screen.getByRole("button",{name:"حفظ مسودات الدورة السابقة للمراجعة وإصدار تصريح جديد"}));});
 expect(mock.archiveSave).toHaveBeenCalledTimes(mode==="cas-denied"?1:0);
 expect(mock.reconnect).not.toHaveBeenCalled();expect(mock.ack).not.toHaveBeenCalled();expect(mock.save).not.toHaveBeenCalled();
 expect(screen.queryByText(/حُفظت المسودات التاريخية دون إرسال/)).toBeNull();
});
it("does not claim an empty history when custody cannot be verified",async()=>{
 vi.stubGlobal("navigator",{...navigator,locks:{},onLine:true});mock.online=true;
 mock.grant.mockResolvedValue({token:"test",expiresAt:Math.floor(Date.now()/1000)+100,binding:{siteId:11,tenantId:2},roster:{ids:[23]}});
 mock.verify.mockResolvedValue({roster:[23]});mock.drafts.mockResolvedValue([]);
 mock.archiveRead.mockRejectedValue(new Error("unavailable"));
 render(<OfflineFieldReadingsPage siteId={11}/>);await act(async()=>{});
 expect(screen.getByText(/تعذر التحقق من المسودات التاريخية/)).toBeTruthy();
 expect(screen.queryByText(/مسودات دورات سابقة محفوظة للمراجعة: 0/)).toBeNull();
});
