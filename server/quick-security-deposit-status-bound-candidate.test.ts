import { describe, expect, it, vi } from "vitest";
import { readBoundQuickDepositReceiptStatus as read } from "./quick-security-deposit-status-bound-candidate";

const auth = "abcdef12-3456-7890-abcd-ef1234567890";
const op = "abcdef12-3456-7890-abcd-ef1234567891";
const binding = { projectRef: "abcdefghijklmnopqrst", tenantId: 1, siteId: 2, actorId: 3, expectedAuthUserId: auth };
const url = "https://abcdefghijklmnopqrst.supabase.co";
const otherUrl = "https://zyxwvutsrqponmlkjihg.supabase.co";
const unresolved = { state: "unresolved" };

function fixture() {
  let project = url;
  const ctx = { authProjectUrl: url as string | undefined, user: { id: 3, openId: auth } };
  const projectOf = () => project;
  const swap = () => { project = otherUrl; };
  const access = vi.fn(async (_actor: number, _site: number) => ({ tenantId: 1 }));
  const rpc = vi.fn(async (_name: unknown, _args: unknown): Promise<{ data: unknown; error: unknown }> => ({ data: true, error: null }));
  return { ctx, projectOf, swap, access, rpc, run: (b = binding, id = op) => read(b,id,ctx,projectOf,access,rpc) };
}

describe("unmounted bound quick receipt status", () => {
  it("derives exact tenant and actor before the positive-only RPC", async () => {
    const f = fixture();
    expect(await f.run()).toEqual({ state: "confirmed" });
    expect(f.access).toHaveBeenCalledExactlyOnceWith(3,2);
    expect(f.rpc).toHaveBeenCalledExactlyOnceWith("powerhub_cba_quick_deposit_receipt_confirmed",
      { p_tenant_id: 1, p_site_id: 2, p_actor_id: 3, p_operation_id: op });
  });
  it("blocks malformed IDs, project, UUID, or mismatched Auth context before access", async () => {
    const cases = [{ siteId: 0 }, { tenantId: Number.MAX_SAFE_INTEGER+1 }, { actorId: 4 },
      { projectRef: "zyxwvutsrqponmlkjihg" }, { projectRef: "ABCDEFGHIJKLMNOPQRST" },
      { expectedAuthUserId: auth.toUpperCase() }, { expectedAuthUserId: op }];
    const f = fixture();
    for (const patch of cases) expect(await f.run({ ...binding, ...patch })).toEqual(unresolved);
    expect(await f.run(binding,op.toUpperCase())).toEqual(unresolved);
    f.ctx.authProjectUrl = undefined;
    expect(await f.run()).toEqual(unresolved);
    expect(f.access).not.toHaveBeenCalled();
    expect(f.rpc).not.toHaveBeenCalled();
  });
  it("denies a tenant mismatch, access failure, or project swap before RPC", async () => {
    const f = fixture();
    f.access.mockResolvedValueOnce({ tenantId: 7 }).mockRejectedValueOnce(new Error("denied"));
    expect(await f.run()).toEqual(unresolved);
    expect(await f.run()).toEqual(unresolved);
    f.access.mockImplementationOnce(async () => { f.swap(); return { tenantId: 1 }; });
    expect(await f.run()).toEqual(unresolved);
    expect(f.rpc).not.toHaveBeenCalled();
  });
  it("holds after project or Auth drift during RPC and on ambiguous responses", async () => {
    for (const response of [{ data: false,error:null }, { data: "true",error:null }, { data: true,error:{} }]) {
      const f = fixture(); f.rpc.mockResolvedValueOnce(response);
      expect(await f.run()).toEqual(unresolved);
    }
    const f = fixture();
    f.rpc.mockImplementationOnce(async () => { f.ctx.user.openId = op; return {data:true,error:null}; });
    expect(await f.run()).toEqual(unresolved);
    const g = fixture();
    g.rpc.mockImplementationOnce(async () => { g.swap(); return {data:true,error:null}; });
    expect(await g.run()).toEqual(unresolved);
  });
});
