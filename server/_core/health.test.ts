import { afterEach, describe, expect, it, vi } from "vitest";
import { healthHandler, readinessHandler } from "./health";

type MockResponse = {
  statusCode?: number;
  headers: Record<string, string>;
  body?: unknown;
  setHeader: (name: string, value: string) => void;
  status: (code: number) => MockResponse;
  json: (value: unknown) => void;
};

function createResponse(): MockResponse {
  const response: MockResponse = {
    headers: {},
    setHeader(name, value) {
      this.headers[name] = value;
    },
    status(code) {
      this.statusCode = code;
      return this;
    },
    json(value) {
      this.body = value;
    },
  };
  return response;
}

afterEach(() => {
  vi.unstubAllEnvs();
  vi.unstubAllGlobals();
});

function selectFixtureOrigin() {
  vi.stubEnv("SUPABASE_URL","https://example.invalid");
  vi.stubEnv("VITE_SUPABASE_URL","https://example.invalid");
  vi.stubEnv("VERCEL_ENV",undefined);
  vi.stubEnv("VITE_SUPABASE_PUBLISHABLE_KEY","sb_publishable_fixture");
}

describe("PowerHub health endpoints", () => {
  it("returns a cache-disabled liveness response", () => {
    const response = createResponse();
    healthHandler({}, response as never);

    expect(response.statusCode).toBe(200);
    expect(response.headers["Cache-Control"]).toContain("no-store");
    expect(response.body).toMatchObject({ status: "ok", service: "powerhub-platform" });
  });

  it("reports not_ready when required Supabase runtime config is absent", async () => {
    vi.stubEnv("SUPABASE_URL",undefined);
    const previousUrl = process.env.VITE_SUPABASE_URL;
    const previousKey = process.env.VITE_SUPABASE_PUBLISHABLE_KEY;
    delete process.env.VITE_SUPABASE_URL;
    delete process.env.VITE_SUPABASE_PUBLISHABLE_KEY;

    try {
      const response = createResponse();
      await readinessHandler({}, response as never);
      expect(response.statusCode).toBe(503);
      expect(response.body).toMatchObject({ status: "not_ready", checks: { application: true, supabaseConfig: false } });
    } finally {
      if (previousUrl === undefined) delete process.env.VITE_SUPABASE_URL;
      else process.env.VITE_SUPABASE_URL = previousUrl;
      if (previousKey === undefined) delete process.env.VITE_SUPABASE_PUBLISHABLE_KEY;
      else process.env.VITE_SUPABASE_PUBLISHABLE_KEY = previousKey;
    }
  });
  it("reports Gemini configuration without exposing its secret", async () => {
    const previousGoogleGenerative = process.env.GOOGLE_GENERATIVE_AI_API_KEY;
    const previousGemini = process.env.GEMINI_API_KEY;
    const previousGoogle = process.env.GOOGLE_API_KEY;
    delete process.env.GEMINI_API_KEY;
    delete process.env.GOOGLE_API_KEY;
    process.env.GOOGLE_GENERATIVE_AI_API_KEY = "test-gemini-secret";
    try {
      const response = createResponse();
      await readinessHandler({}, response as never);
      expect(response.body).toMatchObject({ aiGatewayConfigured: true });
      expect(JSON.stringify(response.body)).not.toContain("test-gemini-secret");
    } finally {
      if (previousGoogleGenerative === undefined) delete process.env.GOOGLE_GENERATIVE_AI_API_KEY;
      else process.env.GOOGLE_GENERATIVE_AI_API_KEY = previousGoogleGenerative;
      if (previousGemini === undefined) delete process.env.GEMINI_API_KEY;
      else process.env.GEMINI_API_KEY = previousGemini;
      if (previousGoogle === undefined) delete process.env.GOOGLE_API_KEY;
      else process.env.GOOGLE_API_KEY = previousGoogle;
    }
  });
});

describe("Supabase Auth readiness evidence", () => {
  it("uses only the configured GoTrue endpoint and hides its returned settings", async () => {
    selectFixtureOrigin();
    const fetchMock = vi.fn().mockResolvedValue(Response.json({
      disable_signup: true, external: { email: true }, unpublished_fixture_marker: "private-fixture",
    }));
    vi.stubGlobal("fetch",fetchMock);
    const response = createResponse();
    await readinessHandler({},response as never);
    expect(fetchMock).toHaveBeenCalledExactlyOnceWith("https://example.invalid/auth/v1/settings",expect.objectContaining({
      method:"GET", redirect:"error", headers:{apikey:"sb_publishable_fixture"},
    }));
    expect(response.statusCode).toBe(200);
    expect(response.body).toMatchObject({checks:{supabaseConfig:true,supabaseConnectivity:true}});
    expect(JSON.stringify(response.body)).not.toMatch(/private-fixture|sb_publishable_fixture|disable_signup/);
  });

  it.each([
    () => new Response("<html>Available</html>",{headers:{"Content-Type":"text/html"}}),
    () => Response.json({status:"ok"}),
    () => Response.json({disable_signup:false,external:[]}),
    () => Response.json({disable_signup:false,external:{email:"true"}}),
    () => new Response("{",{headers:{"Content-Type":"application/json"}}),
    () => new Response(null,{status:302,headers:{location:"https://other.invalid"}}),
    () => Response.json({disable_signup:false,external:{email:true}},{status:403}),
    () => { const r=Response.json({disable_signup:false,external:{email:true}}); Object.defineProperty(r,"redirected",{value:true}); return r; },
  ])("refuses to mark an unexpected upstream response ready",async (makeResponse) => {
    selectFixtureOrigin();
    vi.stubGlobal("fetch",vi.fn().mockResolvedValue(makeResponse()));
    const response = createResponse();
    await readinessHandler({},response as never);
    expect(response.statusCode).toBe(503);
    expect(response.body).toMatchObject({status:"not_ready",checks:{supabaseConnectivity:false}});
  });
});


describe("readiness uses the same Supabase project pairing as application Auth", () => {
  it.each([
    { SUPABASE_URL: "https://other.invalid" },
    { SUPABASE_URL: "https://example.invalid/database" },
    { VITE_SUPABASE_URL: "https://example.invalid/auth" },
    { VITE_SUPABASE_PUBLISHABLE_KEY: "   " },
    { VERCEL_ENV: "preview", SUPABASE_URL: undefined },
    { VERCEL_ENV: "preview", VITE_SUPABASE_URL: undefined },
  ])("rejects an unusable pairing before any network request (%j)", async (env) => {
    selectFixtureOrigin();
    for (const [name, value] of Object.entries(env)) vi.stubEnv(name, value);
    const fetchMock = vi.fn();
    vi.stubGlobal("fetch", fetchMock);
    const response = createResponse();
    await readinessHandler({}, response as never);
    expect(fetchMock).not.toHaveBeenCalled();
    expect(response.statusCode).toBe(503);
    expect(response.body).toMatchObject({status:"not_ready",checks:{supabaseConfig:false,supabaseConnectivity:false}});
    expect(JSON.stringify(response.body)).not.toMatch(/example\.invalid|other\.invalid|sb_publishable_fixture/);
  });

  it.each([
    { SUPABASE_URL: undefined, VITE_SUPABASE_URL: "https://example.invalid/" },
    { VERCEL_ENV: "preview", SUPABASE_URL: "https://example.invalid/", VITE_SUPABASE_URL: "https://example.invalid" },
  ])("checks a normalized valid origin (%j)", async (env) => {
    selectFixtureOrigin();
    for (const [name, value] of Object.entries(env)) vi.stubEnv(name, value);
    const fetchMock = vi.fn().mockResolvedValue(Response.json({disable_signup:true,external:{email:true}}));
    vi.stubGlobal("fetch", fetchMock);
    const response = createResponse();
    await readinessHandler({}, response as never);
    expect(fetchMock).toHaveBeenCalledExactlyOnceWith("https://example.invalid/auth/v1/settings",expect.objectContaining({redirect:"error"}));
    expect(response.statusCode).toBe(200);
  });
});
