import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const m = vi.hoisted(() => ({ clients: [] as any[], verify: vi.fn(), profile: vi.fn(), tables: new Map<string, any>() }));
vi.mock("@supabase/supabase-js", () => ({
  createClient: (url: string, key: string) => {
    const maybeSingle = vi.fn().mockResolvedValue({ data: { is_enabled: false, message: null }, error: null });
    const eq = vi.fn(() => ({ maybeSingle })), select = vi.fn(() => ({ eq }));
    const client = {
      auth: { getClaims: (token: string) => m.verify(url, key, token) },
      rpc: vi.fn().mockResolvedValue({ data: [{ allowed: true }], error: null }),
      from: vi.fn((table: string) => m.tables.get(table) ?? { select }), maybeSingle, eq, select,
    };
    m.clients.push(client);
    return client;
  },
}));
vi.mock("../supabase-profile", () => ({ syncSupabaseProfile: m.profile }));

import { authenticateSupabaseRequestForCandidate as verify, getVerifiedCandidateReadContext as lookup } from "./supabase-auth";
import { enforceSingleDeviceSession as claim, readMaintenanceSettingForRequest as maintenance, enforceTenantWritableForRequest as writable } from "./request-security-transport";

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
  m.tables.clear();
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

function query(data: unknown, error: unknown = null, onResolve?: () => void) {
  const result = async () => { onResolve?.(); return { data, error }; };
  const q: any = { maybeSingle: vi.fn(result), then: (resolve: any, reject: any) => result().then(resolve, reject) };
  for (const name of ["select", "eq", "order", "limit", "or"]) q[name] = vi.fn(() => q);
  return q;
}
function cancelled() { return { status: "cancelled", read_only_until: new Date(Date.now() + 60_000).toISOString() }; }

describe("tenant retention transport (candidate remains unmounted)", () => {
  it("uses the exact verified site and subscription identity, never a supplied tenant or fallback membership", async () => {
    const f = await verified("retention-verified-site"), n = m.clients.length;
    const site = query({ id: 5, tenant_id: 42 });
    const sub = query({ tenant_id: 42, status: "active", read_only_until: null });
    m.tables.set("sites", site);
    m.tables.set("tenant_subscriptions", sub);
    await writable(f.ctx, { siteId: 5 }, "verified-candidate");
    expect(f.admin.from.mock.calls).toEqual([["sites"], ["tenant_subscriptions"]]);
    expect(site.select).toHaveBeenCalledWith("id,tenant_id");
    expect(site.eq).toHaveBeenCalledWith("id", 5);
    expect(sub.select).toHaveBeenCalledWith("tenant_id,status,read_only_until");
    expect(sub.eq).toHaveBeenCalledWith("tenant_id", 42);
    expect(sub.order).toHaveBeenCalledWith("created_at", { ascending: false });
    expect(sub.limit).toHaveBeenCalledWith(1);
    expect(m.clients).toHaveLength(n);

    f.admin.from.mockClear();
    await expect(writable(f.ctx, { siteId: 5, tenantId: 99 }, "verified-candidate")).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(f.admin.from.mock.calls).toEqual([["sites"]]);
    f.admin.from.mockClear();
    for (const input of [{ tenantId: 42 }, { siteId: 0 }, { siteId: 5, tenantId: null },
      { siteId: 5, tenantId: "42" }, { draft: { siteId: 5 } }]) {
      await expect(writable(f.ctx, input, "verified-candidate")).rejects.toMatchObject({ code: "FORBIDDEN" });
    }
    expect(f.admin.from).not.toHaveBeenCalled();
    expect(m.clients).toHaveLength(n);
    const copied = { ...f.ctx, req: { ...f.req } } as unknown as typeof f.ctx;
    await expect(writable(copied, { siteId: 5 }, "verified-candidate")).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(m.clients).toHaveLength(n);
  });

  it("denies cancelled retention and unresolved site without membership fallback", async () => {
    const f = await verified("retention-readonly"), n = m.clients.length;
    m.tables.set("sites", query({ id: 5, tenant_id: 42 }));
    m.tables.set("tenant_subscriptions", query({ tenant_id: 42, ...cancelled() }));
    await expect(writable(f.ctx, { siteId: 5 }, "verified-candidate")).rejects.toMatchObject({
      code: "FORBIDDEN", message: expect.stringContaining("للقراءة فقط"),
    });
    f.admin.from.mockClear();
    m.tables.set("sites", query(null));
    m.tables.set("tenant_members", query([{ tenant_id: 42, expires_at: null }]));
    await expect(writable(f.ctx, { siteId: 5 }, "verified-candidate")).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(f.admin.from.mock.calls).toEqual([["sites"]]);
    expect(m.clients).toHaveLength(n);
  });

  it("rejects stale exact request after either query without using the global client", async () => {
    const f = await verified("retention-site-drift"), n = m.clients.length;
    m.tables.set("sites", query({ id: 5, tenant_id: 42 }, null, () => {
      f.req.headers.authorization = fixture("changed-retention-site").req.headers.authorization;
    }));
    await expect(writable(f.ctx, { siteId: 5 }, "verified-candidate")).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(f.admin.from.mock.calls).toEqual([["sites"]]);
    expect(m.clients).toHaveLength(n);
    const g = await verified("retention-sub-drift"), before = m.clients.length;
    m.tables.set("sites", query({ id: 5, tenant_id: 42 }));
    m.tables.set("tenant_subscriptions", query({ tenant_id: 42, status: "active", read_only_until: null }, null, () => {
      g.req.headers.authorization = fixture("changed-retention-sub").req.headers.authorization;
    }));
    await expect(writable(g.ctx, { siteId: 5 }, "verified-candidate")).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(g.admin.from.mock.calls).toEqual([["sites"], ["tenant_subscriptions"]]);
    expect(m.clients).toHaveLength(before);
  });

  it("rejects malformed site or missing/malformed subscription without replacing lifecycle policy", async () => {
    const f = await verified("retention-strict-rows"), n = m.clients.length;
    for (const site of [null, [], { tenant_id: 42 }, { id: 6, tenant_id: 42 }, { id: 5, tenant_id: true },
      { id: 5, tenant_id: "042" }, { id: 5, tenant_id: " 42 " }, { id: 5, tenant_id: "4e1" },
      { id: 5, tenant_id: 9007199254740992 }]) {
      f.admin.from.mockClear();
      m.tables.set("sites", query(site));
      await expect(writable(f.ctx, { siteId: 5 }, "verified-candidate")).rejects.toMatchObject({ code: "FORBIDDEN" });
      expect(f.admin.from.mock.calls).toEqual([["sites"]]);
    }
    m.tables.set("sites", query({ id: "5", tenant_id: "42" }));
    for (const sub of [null, [], { status: "active", read_only_until: null },
      { tenant_id: 43, status: "active", read_only_until: null },
      { tenant_id: true, status: "active", read_only_until: null },
      { tenant_id: "042", status: "active", read_only_until: null },
      { tenant_id: 42, status: "invalid", read_only_until: null },
      { tenant_id: 42, status: null, read_only_until: null },
      { tenant_id: 42, status: "active" },
      { tenant_id: 42, status: "active", read_only_until: false },
      { tenant_id: 42, status: "active", read_only_until: 0 },
      { tenant_id: 42, status: "active", read_only_until: "2026-02-30T00:00:00Z" },
      { tenant_id: 42, status: "active", read_only_until: "2026-12-31T23:00:00" }]) {
      f.admin.from.mockClear();
      m.tables.set("tenant_subscriptions", query(sub));
      await expect(writable(f.ctx, { siteId: 5 }, "verified-candidate")).rejects.toMatchObject({ code: "INTERNAL_SERVER_ERROR" });
      expect(f.admin.from.mock.calls).toEqual([["sites"], ["tenant_subscriptions"]]);
    }
    for (const status of ["trial", "active", "overdue", "suspended", "cancelled"]) {
      m.tables.set("tenant_subscriptions", query({ tenant_id: "42", status, read_only_until: null }));
      await expect(writable(f.ctx, { siteId: 5 }, "verified-candidate")).resolves.toBeUndefined();
    }
    m.tables.set("tenant_subscriptions", query({ tenant_id: 42, status: "cancelled", read_only_until: "2000-02-29T00:00:00.123456+00:00" }));
    await expect(writable(f.ctx, { siteId: 5 }, "verified-candidate")).resolves.toBeUndefined();
    expect(m.clients).toHaveLength(n);
  });

  it("preserves legacy explicit tenant, one active membership fallback, expiry and read-only behavior", async () => {
    const f = await verified("retention-legacy"), n = m.clients.length;
    const active = query({ status: "active", read_only_until: null });
    m.tables.set("tenant_subscriptions", active);
    await writable(f.ctx, { tenantId: 21 });
    expect(m.clients).toHaveLength(n + 1);
    expect(active.eq).toHaveBeenCalledWith("tenant_id", 21);
    expect(active.select).toHaveBeenCalledWith("status,read_only_until");
    expect(f.admin.from).not.toHaveBeenCalled();
    const members = query([{ tenant_id: 31, expires_at: new Date(Date.now() - 60_000).toISOString() }, { tenant_id: 32, expires_at: null }]);
    m.tables.set("tenant_members", members);
    m.tables.set("tenant_subscriptions", query(cancelled()));
    await expect(writable(f.ctx, {})).rejects.toMatchObject({ code: "FORBIDDEN", message: expect.stringContaining("للقراءة فقط") });
    expect(m.clients).toHaveLength(n + 3);
    expect(members.eq.mock.calls).toEqual([["user_id", 7], ["is_active", true], ["membership_status", "active"]]);
    expect(members.or).toHaveBeenCalledWith(expect.stringContaining("expires_at.is.null,expires_at.gt."));
    expect(members.limit).toHaveBeenCalledWith(10);
    expect(m.tables.get("tenant_subscriptions").eq).toHaveBeenCalledWith("tenant_id", 32);
    m.tables.set("tenant_members", query([{ tenant_id: 31, expires_at: null }, { tenant_id: 32, expires_at: null }]));
    await expect(writable(f.ctx, {})).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(m.clients).toHaveLength(n + 4);
    expect(f.admin.from).not.toHaveBeenCalled();
  });
});
