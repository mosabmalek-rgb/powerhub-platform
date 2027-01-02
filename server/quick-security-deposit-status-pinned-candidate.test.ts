import { describe, expect, it, vi } from "vitest";
const mock = vi.hoisted(() => ({ guard: vi.fn() }));
vi.mock("./powerhub-supabase", () => ({ requireSupabaseSiteRole: mock.guard }));
import { readCandidatePinnedReceiptStatus as read } from "./quick-security-deposit-status-pinned-candidate";
const auth = "abcdef12-3456-7890-abcd-ef1234567890", op = "abcdef12-3456-7890-abcd-ef1234567891";
const binding = { projectRef:"abcdefghijklmnopqrst",tenantId:1,siteId:2,actorId:3,expectedAuthUserId:auth };
function fixture() {
  mock.guard.mockReset().mockResolvedValue({tenantId:1});
  let current=true;
  const admin={rpc:vi.fn(async()=>({data:true,error:null}))};
  const ctx={user:{id:3,openId:auth},authProjectUrl:"https://abcdefghijklmnopqrst.supabase.co",
    admin,isCurrent:()=>current};
  return {ctx:ctx as unknown as Parameters<typeof read>[0],admin,stop:()=>{current=false;}};
}
describe("unmounted pinned receipt status transport",()=>{
  it("passes the same exact client to collectPayments and the read-only RPC",async()=>{
    const f=fixture();expect(await read(f.ctx,binding,op)).toEqual({state:"confirmed"});
    expect(mock.guard).toHaveBeenCalledExactlyOnceWith(3,2,["owner","manager","accountant"],"collectPayments",f.admin);
    expect(f.admin.rpc).toHaveBeenCalledExactlyOnceWith("powerhub_cba_quick_deposit_receipt_confirmed",
      {p_tenant_id:1,p_site_id:2,p_actor_id:3,p_operation_id:op});
  });
  it("holds on config drift during guard or after RPC",async()=>{
    const f=fixture();mock.guard.mockImplementationOnce(async()=>{f.stop();return {tenantId:1};});
    expect(await read(f.ctx,binding,op)).toEqual({state:"unresolved"});expect(f.admin.rpc).not.toHaveBeenCalled();
    const g=fixture();g.admin.rpc.mockImplementationOnce(async()=>{g.stop();return {data:true,error:null};});
    expect(await read(g.ctx,binding,op)).toEqual({state:"unresolved"});
  });
});
