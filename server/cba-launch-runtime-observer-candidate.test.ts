import {describe,expect,it,vi} from "vitest";
const m=vi.hoisted(()=>({finance:vi.fn(),offline:vi.fn(),auth:vi.fn()}));
vi.mock("./financial-deposit-correction-candidate-router",()=>({requireCandidateDepositCorrectionAccess:m.finance}));
vi.mock("./powerhub-supabase",()=>({resolveSupabaseOfflineReadingEntitlement:m.offline}));
vi.mock("./_core/supabase-auth",()=>({authenticateSupabaseRequestForCandidate:m.auth}));
import {observePinnedLaunchLane as run} from "./cba-launch-runtime-observer-candidate";
const origin="https://wfsaitbkrxjufhihjyim.supabase.co",actor={id:3,openId:"abcdef12-3456-7890-abcd-ef1234567890"};
const tuple={origin,projectRef:"wfsaitbkrxjufhihjyim",epoch:2 as const,revision:"a".repeat(40),repairedSha:"b".repeat(64),catalogSha:"c".repeat(64),sourceInventorySha:"d".repeat(64),preparedInventorySha:"e".repeat(64)} as Parameters<typeof run>[4];
function fixture(){
 m.finance.mockReset();m.offline.mockReset();let current=true;
 const admin={rpc:vi.fn<() => Promise<{data:unknown,error:unknown}>>(async()=>({data:false,error:null}))};
 const p={user:{...actor,accountStatus:"active",mustChangePassword:false},authProjectUrl:origin,admin,isCurrent:()=>current};
 return {p:p as unknown as Parameters<typeof run>[0],admin,stop:()=>{current=false;}};
}
describe("unmounted launch lane observation",()=>{
 it("uses exact authorized finance/admin tuple and remains non-authorizing",async()=>{
  const f=fixture();expect(await run(f.p,actor,4,"finance",tuple)).toEqual({decision:"denied",databaseDecisionObserved:true,executionAuthorized:false,releaseAuthorized:false});
  expect(m.finance).toHaveBeenCalledExactlyOnceWith(3,4,f.admin);expect(m.offline).not.toHaveBeenCalled();
  expect(f.admin.rpc).toHaveBeenCalledExactlyOnceWith("powerhub_cba_launch_lane_status_candidate",{p_lane:"finance",p_origin:origin,p_project_ref:tuple.projectRef,p_epoch:2,p_revision:tuple.revision,p_repaired_sha:tuple.repairedSha,p_catalog_sha:tuple.catalogSha,p_source_inventory_sha:tuple.sourceInventorySha,p_prepared_inventory_sha:tuple.preparedInventorySha});
  f.admin.rpc.mockResolvedValueOnce({data:true,error:null});expect(await run(f.p,actor,4,"offline",tuple)).toEqual({decision:"admitted-diagnostic",databaseDecisionObserved:true,executionAuthorized:false,releaseAuthorized:false});
  expect(m.offline).toHaveBeenCalledExactlyOnceWith(3,4,f.admin);
 });
 it("rejects foreign and malformed scope before any DB call",async()=>{
  const f=fixture();
  for(const [a,l,t] of [[{...actor,id:9},"finance",tuple],[actor,"queue",tuple],[actor,"finance",{...tuple,origin:"https://trial.supabase.co"}],[actor,"offline",{...tuple,repairedSha:"invalid"}],[actor,"finance",{...tuple,revision:"0".repeat(40)}]] as const)
   expect((await run(f.p,a,4,l as "finance",t as typeof tuple)).decision).toBe("unverified");
  expect(f.admin.rpc).not.toHaveBeenCalled();expect(m.finance).not.toHaveBeenCalled();expect(m.offline).not.toHaveBeenCalled();
 });
 it("rejects coercion, response errors, Auth drift and denied permission",async()=>{
  const f=fixture();m.finance.mockImplementationOnce(async()=>f.stop());expect((await run(f.p,actor,4,"finance",tuple)).decision).toBe("unverified");expect(f.admin.rpc).not.toHaveBeenCalled();
  const g=fixture();g.admin.rpc.mockImplementationOnce(async()=>{g.stop();return {data:true,error:null};});expect((await run(g.p,actor,4,"finance",tuple)).decision).toBe("unverified");
  const h=fixture();for(const response of [{data:"true",error:null},{data:[true],error:null},{data:true,error:{code:"P0001"}},{data:null,error:null}]){h.admin.rpc.mockResolvedValueOnce(response);expect((await run(h.p,actor,4,"finance",tuple)).decision).toBe("unverified");}
  const denied=fixture();m.finance.mockRejectedValueOnce(new Error("scope denied"));await expect(run(denied.p,actor,4,"finance",tuple)).rejects.toThrow("scope denied");expect(denied.admin.rpc).not.toHaveBeenCalled();
 });
});
