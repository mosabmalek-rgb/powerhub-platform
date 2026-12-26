import { describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  rpc: vi.fn(),
  getDb: vi.fn(async () => { throw new Error("MySQL must not be called"); }),
}));

vi.mock("./supabase-admin", () => ({ supabaseAdmin: () => ({ rpc: state.rpc }) }));
vi.mock("./db", () => ({ getDb: state.getDb, syncSupabaseUser: vi.fn() }));

import { appRouter } from "./routers";

describe("saveRolePolicy — Supabase runtime", () => {
  it("uses the Supabase RPC and never opens MySQL", async () => {
    state.rpc.mockResolvedValueOnce({
      data: [{ success: true, policy_id: 17, role: "manager", capability: "manageTeam", is_allowed: false }],
      error: null,
    });

    const caller = appRouter.createCaller({
      user: { id: 11, role: "admin", platformRole: "platform_admin", accountStatus: "active" } as never,
      req: {} as never,
      res: {} as never,
    });

    await expect(caller.admin.saveRolePolicy({ role: "manager", capability: "manageTeam", isAllowed: false }))
      .resolves.toEqual({ success: true, policyId: 17, role: "manager", capability: "manageTeam", isAllowed: false });

    expect(state.rpc).toHaveBeenCalledWith("powerhub_admin_save_role_policy", {
      p_actor_user_id: 11,
      p_role: "manager",
      p_capability: "manageTeam",
      p_is_allowed: false,
    });
    expect(state.getDb).not.toHaveBeenCalled();
  });

  it("maps Supabase authorization failures to FORBIDDEN", async () => {
    state.rpc.mockResolvedValueOnce({ data: null, error: { message: "PLATFORM_ADMIN_REQUIRED" } });

    const caller = appRouter.createCaller({
      user: { id: 11, role: "admin", platformRole: "platform_admin", accountStatus: "active" } as never,
      req: {} as never,
      res: {} as never,
    });

    await expect(caller.admin.saveRolePolicy({ role: "manager", capability: "manageTeam", isAllowed: true }))
      .rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.getDb).not.toHaveBeenCalled();
  });
});


describe("setOwnerCapabilityOverride — Supabase runtime", () => {
  const input = {
    tenantId: 44,
    userId: 22,
    capability: "viewInventory" as const,
    isAllowed: false,
  };

  it("uses the server-only Supabase RPC for an active platform admin", async () => {
    state.rpc.mockResolvedValueOnce({
      data: [{
        success: true,
        tenant_id: 44,
        user_id: 22,
        capability: "viewInventory",
        is_allowed: false,
        replayed: false,
      }],
      error: null,
    });

    const caller = appRouter.createCaller({
      user: { id: 11, role: "admin", platformRole: "platform_admin", accountStatus: "active" } as never,
      req: {} as never,
      res: {} as never,
    });

    await expect(caller.admin.setOwnerCapabilityOverride(input)).resolves.toEqual({
      success: true,
      targetType: "owner",
      tenantId: 44,
      userId: 22,
      capability: "viewInventory",
      isAllowed: false,
      replayed: false,
    });

    expect(state.rpc).toHaveBeenCalledWith("powerhub_admin_set_owner_capability_override", {
      p_actor_user_id: 11,
      p_tenant_id: 44,
      p_user_id: 22,
      p_capability: "viewInventory",
      p_is_allowed: false,
    });
    expect(state.getDb).not.toHaveBeenCalled();
  });

  it.each([
    ["tenant admin without a platform role", { id: 12, role: "admin", platformRole: "tenant_manager", accountStatus: "active" }],
    ["platform support without platform-admin authority", { id: 13, role: "admin", platformRole: "platform_support", accountStatus: "active" }],
    ["inactive platform admin", { id: 14, role: "admin", platformRole: "platform_admin", accountStatus: "inactive" }],
    ["non-admin platform identity", { id: 15, role: "member", platformRole: "platform_admin", accountStatus: "active" }],
  ])("rejects %s before reaching Supabase", async (_case, user) => {
    state.rpc.mockClear();

    const caller = appRouter.createCaller({
      user: user as never,
      req: {} as never,
      res: {} as never,
    });

    await expect(caller.admin.setOwnerCapabilityOverride(input))
      .rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.rpc).not.toHaveBeenCalled();
    expect(state.getDb).not.toHaveBeenCalled();
  });

  it("maps a database-side platform authorization failure to FORBIDDEN", async () => {
    state.rpc.mockResolvedValueOnce({ data: null, error: { message: "PLATFORM_ADMIN_REQUIRED" } });

    const caller = appRouter.createCaller({
      user: { id: 11, role: "admin", platformRole: "platform_admin", accountStatus: "active" } as never,
      req: {} as never,
      res: {} as never,
    });

    await expect(caller.admin.setOwnerCapabilityOverride(input))
      .rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.rpc).toHaveBeenCalledWith("powerhub_admin_set_owner_capability_override", expect.any(Object));
    expect(state.getDb).not.toHaveBeenCalled();
  });
});

describe("clean-start owner access check", () => {
  const deviceId = "10000000-0000-4000-8000-000000000001";
  const owner = { id: 11, openId: "fixture-owner", role: "admin", platformRole: "platform_owner", accountStatus: "active" };
  const caller = (user: unknown, headers = { "x-powerhub-device-id": deviceId }) =>
    appRouter.createCaller({ user: user as never, req: { headers } as never, res: {} as never });

  it("returns only the caller's owner check and uses the existing device-session claim", async () => {
    state.rpc.mockClear();
    state.rpc.mockResolvedValueOnce({ data: [{ allowed: true }], error: null });
    await expect(caller(owner).admin.ownerAccessCheck()).resolves.toEqual({ ownerAccess: true });
    expect(state.rpc).toHaveBeenCalledExactlyOnceWith("powerhub_claim_user_device", {
      p_user_id: owner.openId, p_device_id: deviceId, p_lease_until: expect.any(String),
    });
  });

  it.each([
    { ...owner, platformRole: "platform_admin" },
    { ...owner, platformRole: "finance_admin" },
    { ...owner, accountStatus: "locked" },
    { ...owner, role: "user", platformRole: null },
  ])("denies roles and statuses outside active platform owner", async user => {
    state.rpc.mockResolvedValueOnce({ data: [{ allowed: true }], error: null });
    await expect(caller(user).admin.ownerAccessCheck()).rejects.toMatchObject({ code: "FORBIDDEN" });
  });

  it("does not bypass authentication or a conflicting device lease", async () => {
    await expect(caller(null).admin.ownerAccessCheck()).rejects.toMatchObject({ code: "UNAUTHORIZED" });
    state.rpc.mockResolvedValueOnce({ data: [{ allowed: false }], error: null });
    await expect(caller(owner).admin.ownerAccessCheck()).rejects.toMatchObject({ code: "FORBIDDEN" });
  });
});
