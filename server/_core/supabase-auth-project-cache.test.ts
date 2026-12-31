import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const mocks = vi.hoisted(() => ({
  verify: vi.fn(),
  profile: vi.fn().mockResolvedValue({ id: 41, role: "user", platformRole: null }),
}));
vi.mock("@supabase/supabase-js", () => ({
  createClient: (url: string, key: string) => ({
    auth: { getClaims: (token: string) => mocks.verify(url, key, token) },
  }),
}));
vi.mock("../supabase-profile", () => ({ syncSupabaseProfile: mocks.profile }));

import { authenticateSupabaseRequest, authenticateSupabaseRequestForCandidate, getVerifiedCandidateReadContext } from "./supabase-auth";

const first = "https://first-fixture.supabase.co";
const second = "https://second-fixture.supabase.co";
function useTarget(url: string, key = "sb_publishable_synthetic") {
  vi.stubEnv("SUPABASE_URL", url);
  vi.stubEnv("VITE_SUPABASE_URL", url);
  vi.stubEnv("VITE_SUPABASE_PUBLISHABLE_KEY", key);
}
function req(subject: string) {
  const encode = (v: unknown) => Buffer.from(JSON.stringify(v)).toString("base64url");
  const claims = { sub: subject, role: "authenticated", email: "test@example.test", exp: Math.floor(Date.now() / 1000) + 600 };
  const authorization = `Bearer ${encode({ alg: "HS256" })}.${encode(claims)}.synthetic`;
  return { request: { headers: { authorization } }, result: { data: { claims }, error: null } };
}
const rejected = { data: null, error: { status: 401, code: "bad_jwt" } };

describe("Supabase Auth configuration-scoped verification", () => {
  beforeEach(() => {
    mocks.verify.mockReset();
    mocks.profile.mockClear();
  });
  afterEach(() => vi.unstubAllEnvs());

  it("shares fresh claims on the same client, but verifies anew on another project", async () => {
    const { request, result } = req("fresh-in-first");
    useTarget(first);
    mocks.verify.mockResolvedValueOnce(result).mockResolvedValueOnce(rejected);
    await authenticateSupabaseRequest(request);
    await authenticateSupabaseRequest(request);
    expect(mocks.verify).toHaveBeenCalledTimes(1);
    useTarget(second);
    await expect(authenticateSupabaseRequest(request)).rejects.toMatchObject({ statusCode: 403 });
    expect(mocks.verify.mock.calls.map(call => call[0])).toEqual([first, second]);
    expect(mocks.profile).toHaveBeenCalledTimes(2);
  });

  it("does not reuse a pending check across targets or sync the old subject after a target change", async () => {
    const { request, result } = req("in-flight-old-target");
    useTarget(first);
    let finish!: (value: typeof result) => void;
    mocks.verify.mockImplementationOnce(() => new Promise<typeof result>(resolve => { finish = resolve; }))
      .mockResolvedValueOnce(rejected);
    const old = authenticateSupabaseRequest(request);
    const oldReport = expect(old).rejects.toThrow("configuration changed during authentication");
    useTarget(second);
    const current = authenticateSupabaseRequest(request);
    const currentReport = expect(current).rejects.toMatchObject({ statusCode: 403 });
    finish(result);
    await Promise.all([oldReport, currentReport]);
    expect(mocks.verify.mock.calls.map(call => call[0])).toEqual([first, second]);
    expect(mocks.profile).not.toHaveBeenCalled();
  });

  it("does not carry verification over a key reconfiguration", async () => {
    const { request, result } = req("same-project-key-change");
    useTarget(first, "sb_publishable_fixture_old");
    mocks.verify.mockResolvedValueOnce(result).mockResolvedValueOnce(rejected);
    await authenticateSupabaseRequest(request);
    useTarget(first, "sb_publishable_fixture_new");
    await expect(authenticateSupabaseRequest(request)).rejects.toMatchObject({ statusCode: 403 });
    expect(mocks.verify.mock.calls.map(call => call[1])).toEqual(["sb_publishable_fixture_old", "sb_publishable_fixture_new"]);
    expect(mocks.profile).toHaveBeenCalledTimes(1);
  });

  it("keeps a verified candidate bound to its exact request and invalidates drift", async () => {
    useTarget(first);
    vi.stubEnv("SUPABASE_SERVICE_ROLE_KEY", "sb_secret_fixture_only");
    const a = req("candidate-exact-one");
    mocks.verify.mockResolvedValueOnce(a.result);
    mocks.profile.mockResolvedValueOnce({ id: 41, role: "user", platformRole: null, openId: a.result.data.claims.sub });
    const pinned = await authenticateSupabaseRequestForCandidate(a.request);
    expect(getVerifiedCandidateReadContext(a.request)).toBe(pinned);
    expect(getVerifiedCandidateReadContext({ headers: a.request.headers })).toBeUndefined();
    const original = a.request.headers.authorization;
    a.request.headers.authorization = req("candidate-header-replaced").request.headers.authorization;
    expect(getVerifiedCandidateReadContext(a.request)).toBeUndefined();
    a.request.headers.authorization = original;
    expect(getVerifiedCandidateReadContext(a.request)).toBeUndefined();

    const b = req("candidate-expiry");
    mocks.verify.mockResolvedValueOnce(b.result);
    mocks.profile.mockResolvedValueOnce({ id: 41, role: "user", platformRole: null, openId: b.result.data.claims.sub });
    await authenticateSupabaseRequestForCandidate(b.request);
    const now = vi.spyOn(Date, "now").mockReturnValue(b.result.data.claims.exp * 1000);
    try { expect(getVerifiedCandidateReadContext(b.request)).toBeUndefined(); }
    finally { now.mockRestore(); }

    const c = req("candidate-config-drift");
    mocks.verify.mockResolvedValueOnce(c.result);
    mocks.profile.mockResolvedValueOnce({ id: 41, role: "user", platformRole: null, openId: c.result.data.claims.sub });
    await authenticateSupabaseRequestForCandidate(c.request);
    useTarget(second);
    expect(getVerifiedCandidateReadContext(c.request)).toBeUndefined();
    useTarget(first);
    expect(getVerifiedCandidateReadContext(c.request)).toBeUndefined();
  });

  it("rejects a superseded candidate before profile read and clears a failed latest attempt", async () => {
    useTarget(first);
    vi.stubEnv("SUPABASE_SERVICE_ROLE_KEY", "sb_secret_fixture_only");
    const a = req("candidate-old-inflight"), b = req("candidate-new-inflight");
    let finish!: (value: typeof a.result) => void;
    mocks.verify.mockImplementationOnce(() => new Promise<typeof a.result>(resolve => { finish = resolve; }))
      .mockResolvedValueOnce(b.result);
    const old = authenticateSupabaseRequestForCandidate(a.request);
    const oldReport = expect(old).rejects.toMatchObject({ statusCode: 403 });
    await vi.waitFor(() => expect(finish).toBeTypeOf("function"));
    expect(getVerifiedCandidateReadContext(a.request)).toBeUndefined();
    a.request.headers.authorization = b.request.headers.authorization;
    mocks.profile.mockResolvedValueOnce({ id: 41, role: "user", platformRole: null, openId: b.result.data.claims.sub });
    const latest = await authenticateSupabaseRequestForCandidate(a.request);
    expect(getVerifiedCandidateReadContext(a.request)).toBe(latest);
    finish(a.result);
    await oldReport;
    expect(mocks.profile).toHaveBeenCalledTimes(1);
    expect(getVerifiedCandidateReadContext(a.request)).toBe(latest);
    const good = a.request.headers.authorization;
    a.request.headers.authorization = "Bearer invalid";
    await expect(authenticateSupabaseRequestForCandidate(a.request)).rejects.toMatchObject({ statusCode: 403 });
    a.request.headers.authorization = good;
    expect(getVerifiedCandidateReadContext(a.request)).toBeUndefined();
  });

  it("rejects a candidate when the request changes during profile read", async () => {
    useTarget(first);
    vi.stubEnv("SUPABASE_SERVICE_ROLE_KEY", "sb_secret_fixture_only");
    const a = req("candidate-profile-drift");
    mocks.verify.mockResolvedValueOnce(a.result);
    let finish!: (value: unknown) => void;
    mocks.profile.mockImplementationOnce(() => new Promise(resolve => { finish = resolve; }));
    const original = a.request.headers.authorization;
    const pending = authenticateSupabaseRequestForCandidate(a.request);
    const report = expect(pending).rejects.toMatchObject({ statusCode: 403 });
    await vi.waitFor(() => expect(finish).toBeTypeOf("function"));
    a.request.headers.authorization = req("different-profile-header").request.headers.authorization;
    finish({ id: 41, role: "user", platformRole: null, openId: a.result.data.claims.sub });
    await report;
    a.request.headers.authorization = original;
    expect(getVerifiedCandidateReadContext(a.request)).toBeUndefined();
  });

  it.each(["expiry", "config"] as const)("rejects %s drift during candidate profile read", async mode => {
    useTarget(first);
    vi.stubEnv("SUPABASE_SERVICE_ROLE_KEY", "sb_secret_fixture_only");
    const a = req("candidate-profile-" + mode);
    mocks.verify.mockResolvedValueOnce(a.result);
    let finish!: (value: unknown) => void;
    mocks.profile.mockImplementationOnce(() => new Promise(resolve => { finish = resolve; }));
    const pending = authenticateSupabaseRequestForCandidate(a.request);
    const report = expect(pending).rejects.toMatchObject({ statusCode: 403 });
    await vi.waitFor(() => expect(finish).toBeTypeOf("function"));
    const now = mode === "expiry" ? vi.spyOn(Date, "now").mockReturnValue(a.result.data.claims.exp * 1000) : undefined;
    if (mode === "config") useTarget(second);
    try {
      finish({ id: 41, role: "user", platformRole: null, openId: a.result.data.claims.sub });
      await report;
      expect(getVerifiedCandidateReadContext(a.request)).toBeUndefined();
    } finally { now?.mockRestore(); }
    useTarget(first);
    expect(getVerifiedCandidateReadContext(a.request)).toBeUndefined();
  });
});
