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

import { authenticateSupabaseRequest } from "./supabase-auth";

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
});
