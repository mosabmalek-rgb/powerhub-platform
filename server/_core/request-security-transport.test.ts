import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const m = vi.hoisted(() => ({ clients: [] as any[], verify: vi.fn(), profile: vi.fn() }));
vi.mock("@supabase/supabase-js", () => ({
  createClient: (url: string, key: string) => {
    const maybeSingle = vi.fn().mockResolvedValue({ data: { is_enabled: false, message: null }, error: null });
    const eq = vi.fn(() => ({ maybeSingle })), select = vi.fn(() => ({ eq }));
    const client = {
      auth: { getClaims: (token: string) => m.verify(url, key, token) },
      rpc: vi.fn().mockResolvedValue({ data: [{ allowed: true }], error: null }),
      from: vi.fn(() => ({ select })), maybeSingle, eq, select,
    };
    m.clients.push(client);
    return client;
  },
}));
vi.mock("../supabase-profile", () => ({ syncSupabaseProfile: m.profile }));

import { authenticateSupabaseRequestForCandidate as verify, getVerifiedCandidateReadContext as lookup } from "./supabase-auth";
import { enforceSingleDeviceSession as claim, readMaintenanceSettingForRequest as maintenance } from "./request-security-transport";

const origin = "https://transport-fixture.supabase.co";
const device = "11111111-1111-4111-8111-111111111111";
function fixture(subject: string) {
  const enc = (x: unknown) => Buffer.from(JSON.stringify(x)).toString("base64url");
  const claims = { sub: subject, role: "authenticated", email: "transport@example.test", exp: Math.floor(Date.now() / 1000) + 600 };
  return {
    req: { headers: {
      authorization: "Bearer " + enc({ alg: "HS256" }) + "." + enc(claims) + ".synthetic",
      "x-powerhub-device-id": device,
    } },
    claims,
  };
}
async function verified(subject: string) {
  const f = fixture(subject);
  m.verify.mockResolvedValueOnce({ data: { claims: f.claims }, error: null });
  m.profile.mockResolvedValueOnce({ id: 7, openId: subject, role: "user", accountStatus: "active", mustChangePassword: false });
  const pinned = await verify(f.req);
  return { req: f.req, pinned, ctx: { req: f.req, user: pinned.user } as unknown as Parameters<typeof claim>[0], admin: pinned.admin as any };
}
beforeEach(() => {
  m.clients.length = 0;
  m.verify.mockReset();
  m.profile.mockReset();
  vi.stubEnv("SUPABASE_URL", origin);
  vi.stubEnv("VITE_SUPABASE_URL", origin);
  vi.stubEnv("VITE_SUPABASE_PUBLISHABLE_KEY", "sb_publishable_fixture");
  vi.stubEnv("SUPABASE_SERVICE_ROLE_KEY", "sb_secret_fixture");
});
afterEach(() => vi.unstubAllEnvs());

describe("request security transport (candidate remains unmounted)", () => {
  it("uses exact verified admin and does not share a cache with legacy or a different request/profile", async () => {
    const f = await verified("transport-exact-one"), n = m.clients.length;
    expect(lookup(f.req)).toBe(f.pinned);
    await Promise.all([claim(f.ctx, "verified-candidate"), claim(f.ctx, "verified-candidate")]);
    await maintenance(f.ctx, "verified-candidate");
    await maintenance(f.ctx, "verified-candidate");
    expect(f.admin.rpc).toHaveBeenCalledOnce();
    expect(f.admin.rpc).toHaveBeenCalledWith("powerhub_claim_user_device", {
      p_user_id: f.pinned.user.openId, p_device_id: device, p_lease_until: expect.any(String),
    });
    expect(f.admin.from).toHaveBeenCalledOnce();
    expect(f.admin.from).toHaveBeenCalledWith("platform_settings");
    expect(m.clients).toHaveLength(n);
    const other = { ...f.ctx, req: { ...f.req } } as unknown as typeof f.ctx;
    await expect(claim(other, "verified-candidate")).rejects.toMatchObject({ code: "FORBIDDEN" });
    await expect(maintenance(other, "verified-candidate")).rejects.toMatchObject({ code: "FORBIDDEN" });
    const copiedProfile = { ...f.ctx, user: { ...f.pinned.user } } as typeof f.ctx;
    await expect(claim(copiedProfile, "verified-candidate")).rejects.toMatchObject({ code: "FORBIDDEN" });
    await expect(maintenance(copiedProfile, "verified-candidate")).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(m.clients).toHaveLength(n);
    await claim(f.ctx);
    await claim(f.ctx);
    await maintenance(f.ctx);
    await maintenance(f.ctx);
    expect(m.clients).toHaveLength(n + 2);
    expect(f.admin.rpc).toHaveBeenCalledTimes(1);
    expect(f.admin.from).toHaveBeenCalledTimes(1);
  });

  it("denies drift during dependency calls and never falls back to the global client", async () => {
    const f = await verified("transport-device-drift"), n = m.clients.length;
    f.admin.rpc.mockImplementationOnce(async () => {
      f.req.headers.authorization = fixture("other-transport-dev").req.headers.authorization;
      return { data: [{ allowed: true }], error: null };
    });
    await expect(claim(f.ctx, "verified-candidate")).rejects.toMatchObject({ code: "FORBIDDEN" });
    await expect(claim(f.ctx, "verified-candidate")).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(f.admin.rpc).toHaveBeenCalledTimes(1);
    expect(m.clients).toHaveLength(n);

    const a = await verified("transport-maint-drift"), before = m.clients.length;
    a.admin.maybeSingle.mockImplementationOnce(async () => {
      a.req.headers.authorization = fixture("other-maint-dev").req.headers.authorization;
      return { data: { is_enabled: false, message: null }, error: null };
    });
    await expect(maintenance(a.ctx, "verified-candidate")).rejects.toMatchObject({ code: "FORBIDDEN" });
    await expect(maintenance(a.ctx, "verified-candidate")).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(a.admin.from).toHaveBeenCalledTimes(1);
    expect(m.clients).toHaveLength(before);
  });

  it("does not reuse a cached result after a newer verification of the same request", async () => {
    const f = await verified("transport-new-verification");
    await claim(f.ctx, "verified-candidate");
    await maintenance(f.ctx, "verified-candidate");
    m.profile.mockResolvedValueOnce({ ...f.pinned.user });
    const latest = await verify(f.req);
    expect(latest).not.toBe(f.pinned);
    const n = m.clients.length;
    await expect(claim(f.ctx, "verified-candidate")).rejects.toMatchObject({ code: "FORBIDDEN" });
    await expect(maintenance(f.ctx, "verified-candidate")).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(m.clients).toHaveLength(n);
    expect(f.admin.rpc).toHaveBeenCalledOnce();
    expect(f.admin.from).toHaveBeenCalledOnce();
    const ctx = { ...f.ctx, user: latest.user };
    await claim(ctx, "verified-candidate");
    await maintenance(ctx, "verified-candidate");
    expect((latest.admin as any).rpc).toHaveBeenCalledOnce();
    expect((latest.admin as any).from).toHaveBeenCalledOnce();
  });

  it("denies a device header change during a candidate claim", async () => {
    const f = await verified("transport-device-header"), n = m.clients.length;
    f.admin.rpc.mockImplementationOnce(async () => {
      f.req.headers["x-powerhub-device-id"] = "22222222-2222-4222-8222-222222222222";
      return { data: [{ allowed: true }], error: null };
    });
    await expect(claim(f.ctx, "verified-candidate")).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(f.admin.rpc).toHaveBeenCalledOnce();
    expect(m.clients).toHaveLength(n);
  });

  it("keeps the legacy minimal context behavior without a new candidate path", async () => {
    const ctx = { user: null } as unknown as Parameters<typeof claim>[0], n = m.clients.length;
    await expect(claim(ctx)).resolves.toBeUndefined();
    expect(m.clients).toHaveLength(n);
    await maintenance(ctx);
    await maintenance(ctx);
    expect(m.clients).toHaveLength(n + 2);
    await expect(claim(ctx, "verified-candidate")).rejects.toMatchObject({ code: "FORBIDDEN" });
    await expect(maintenance(ctx, "verified-candidate")).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(m.clients).toHaveLength(n + 2);
  });
});
