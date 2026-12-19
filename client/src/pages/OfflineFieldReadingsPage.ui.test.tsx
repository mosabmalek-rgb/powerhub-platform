// @vitest-environment jsdom
import { act, cleanup, render, screen } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import OfflineFieldReadingsPage from "./OfflineFieldReadingsPage";

vi.hoisted(()=>{vi.stubEnv("VITE_POWERHUB_CBA_OFFLINE_PUBLIC_JWK","test-pin");});
const mock=vi.hoisted(()=>({online:true,lease:vi.fn(),verify:vi.fn(),drafts:vi.fn(),grant:vi.fn()}));
vi.mock("@/_core/hooks/useAuth",()=>({useAuth:()=>({
 user:{id:7,openId:"user",role:"user",accountStatus:"active"},
 isAuthenticated:true,isOnlineAuthenticated:true,
})}));
vi.mock("@/lib/offline-connectivity",()=>({usePowerHubConnectivity:()=>({isOnline:mock.online,isChecking:false})}));
vi.mock("@/lib/offline-auth",()=>({getPowerHubDeviceId:async()=>"device",getValidOfflineAuthLease:mock.lease}));
vi.mock("@/lib/offline-reading-runtime-store",()=>({importFieldReadingPublicPin:async()=>({}),readStoredFieldGrant:mock.grant}));
vi.mock("@/lib/offline-reading-grant-candidate",()=>({authorizeCandidateReadingGrant:mock.verify}));
vi.mock("@/lib/offline-field-review-store-candidate",()=>({readPendingFieldReadings:mock.drafts}));
vi.mock("@/lib/trpc",()=>({trpc:{powerhub:{offlineReadings:{
 issue:{useMutation:()=>({})},reconnectReview:{useMutation:()=>({})},
}}}}));
afterEach(()=>{cleanup();vi.unstubAllGlobals();vi.unstubAllEnvs();vi.useRealTimers();vi.resetAllMocks();});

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
});
