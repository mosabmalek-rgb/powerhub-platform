import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { stripTypeScriptTypes } from "node:module";
import { test } from "node:test";
import { runInNewContext } from "node:vm";
import { resolveSupabaseAuthProjectConfig } from "../server/supabase-project-config.ts";

const source = readFileSync(new URL("../server/mobile-api.ts", import.meta.url), "utf8");
const start = source.indexOf('  app.post("/api/mobile/v1/auth/login",');
const end = source.indexOf('  app.post("/api/mobile/v1/auth/change-password",', start);
assert.ok(start >= 0 && end > start, "production login registration must be present");
const registration = stripTypeScriptTypes(source.slice(start, end));

const project = "https://fixture.example.invalid";
async function attempt(gates, env = {}) {
  const calls = [];
  const headers = {};
  let handler;
  let authCalls = 0;
  runInNewContext(registration, {
    app: { post(path, fn) { assert.equal(path, "/api/mobile/v1/auth/login"); handler = fn; } },
    mobileLoginSchema: { safeParse: () => ({ success: true, data: { email: "test@example.invalid", password: "fixture-not-a-real-password" } }) },
    getClientIp: () => "203.0.113.10",
    consumeHttpRateLimit: async ({ scope }) => {
      const next = gates[calls.length];
      calls.push(scope);
      if (next === "unavailable") throw new Error("internal-db-diagnostic");
      return next;
    },
    process: { env: {
      VITE_SUPABASE_URL: project, SUPABASE_URL: project, VITE_SUPABASE_PUBLISHABLE_KEY: "synthetic", ...env,
    } },
    resolveSupabaseAuthProjectConfig,
    createClient: () => { authCalls++; return { auth: { signInWithPassword: async () => ({ data: {}, error: true }) } }; },
    sendError: (_res, status, code, message, retryable) => ({ status, code, message, retryable }),
  });
  const response = await handler({}, { setHeader(name, value) { headers[name] = value; } });
  return { calls, authCalls, response, headers };
}

for (const [name, gates, count] of [["IP", ["unavailable"], 1], ["email/IP", [true, "unavailable"], 2]]) {
  test(name + " limiter failure returns retryable 503 before Auth", async () => {
    const result = await attempt(gates);
    assert.deepEqual(result.calls, ["mobile-login-ip", "mobile-login-email-ip"].slice(0, count));
    assert.equal(result.authCalls, 0);
    assert.equal(result.response.status, 503);
    assert.equal(result.response.code, "RATE_LIMIT_UNAVAILABLE");
    assert.equal(result.response.retryable, true);
    assert.equal(result.headers["Retry-After"], "30");
    assert.doesNotMatch(JSON.stringify(result.response), /internal-db-diagnostic/);
  });
}

test("true rate limit remains 429, and accepted limits still reach Auth", async () => {
  for (const gates of [[false], [true, false]]) {
    const result = await attempt(gates);
    assert.equal(result.response.status, 429);
    assert.equal(result.headers["Retry-After"], gates.length === 1 ? "600" : "900");
    assert.equal(result.authCalls, 0);
  }
  const accepted = await attempt([true, true]);
  assert.equal(accepted.authCalls, 1);
  assert.equal(accepted.response.code, "INVALID_CREDENTIALS");
});

test("accepted rate limits never send credentials across mismatched Auth and database projects", async () => {
  const result = await attempt([true, true], { SUPABASE_URL: "https://different.example.invalid" });
  assert.deepEqual(result.calls, ["mobile-login-ip", "mobile-login-email-ip"]);
  assert.equal(result.authCalls, 0);
  assert.equal(result.response.status, 503);
  assert.equal(result.response.code, "AUTH_NOT_CONFIGURED");
});

test("same-host non-root Supabase settings stop mobile login before creating the Auth client", async () => {
  for (const field of ["SUPABASE_URL", "VITE_SUPABASE_URL"]) {
    for (const url of [project + "/legacy", project + "?", project + "#", project + "/temporary/..",
      "https://placeholder:fixture@" + new URL(project).host, project + "\\legacy"]) {
      const result = await attempt([true, true], { [field]: url });
      assert.equal(result.authCalls, 0, field + " must never reach Auth");
      assert.equal(result.response.status, 503);
      assert.equal(result.response.code, "AUTH_NOT_CONFIGURED");
    }
  }
  const valid = await attempt([true, true], { SUPABASE_URL: project + "/" });
  assert.equal(valid.authCalls, 1);
});

test("the shared resolver preserves an explicit local root and strips one optional trailing slash", () => {
  const url = "http://127.0.0.1:54321";
  assert.equal(resolveSupabaseAuthProjectConfig({
    VITE_SUPABASE_URL: url + "/", VITE_SUPABASE_PUBLISHABLE_KEY: "synthetic",
  }).url, url);
});
