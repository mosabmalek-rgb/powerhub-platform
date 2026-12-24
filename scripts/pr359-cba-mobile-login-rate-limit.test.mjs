import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { stripTypeScriptTypes } from "node:module";
import { test } from "node:test";
import { runInNewContext } from "node:vm";

const source = readFileSync(new URL("../server/mobile-api.ts", import.meta.url), "utf8");
const start = source.indexOf('  app.post("/api/mobile/v1/auth/login",');
const end = source.indexOf('  app.post("/api/mobile/v1/auth/change-password",', start);
assert.ok(start >= 0 && end > start, "production login registration must be present");
const registration = stripTypeScriptTypes(source.slice(start, end));

async function attempt(gates) {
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
    process: { env: { VITE_SUPABASE_URL: "https://fixture.example.invalid", VITE_SUPABASE_PUBLISHABLE_KEY: "synthetic" } },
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
