import { createHmac } from "node:crypto";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { afterAll, afterEach, beforeAll, beforeEach, expect, it, vi } from "vitest";

const mock = vi.hoisted(() => ({ rpc: vi.fn(), from: vi.fn() }));
vi.mock("./supabase-admin", () => ({
  supabaseAdmin: () => ({ rpc: mock.rpc, from: mock.from }),
}));
vi.mock("./_core/runtime", async (importOriginal) => ({
  ...await importOriginal<typeof import("./_core/runtime")>(),
  isVercelRuntime: () => true, // suppress standalone start, not route registration
}));

import { createPowerHubApp } from "./_core/index";
import { encryptTenantCredential, hashWebhookVerifyToken } from "./tenant-crypto";

const app = createServer(createPowerHubApp());
let origin: URL;
const auth = "synthetic-route-test-only";
const verifyToken = "fixture-verify-token";
const providerId = "fixture-confirmed-message";
const tenantId = 20;
const senderId = "10001";
beforeAll(async () => {
  await new Promise<void>((resolve, reject) => {
    app.once("error", reject);
    app.listen(0, "127.0.0.1", resolve);
  });
  origin = new URL(`http://127.0.0.1:${(app.address() as AddressInfo).port}`);
});
afterAll(async () => {
  app.closeAllConnections();
  await new Promise<void>((resolve, reject) => app.close(error => error ? reject(error) : resolve()));
});
beforeEach(() => {
  vi.stubEnv("JWT_SECRET", "disposable-only-application-route-credential-000");
  mock.rpc.mockReset().mockResolvedValue({ data: true, error: null });
  mock.from.mockReset();
});
afterEach(() => {
  vi.unstubAllEnvs();
  vi.restoreAllMocks();
});
function webhook(method: "GET" | "POST", deliveryStatus = "delivered", sender: string | number | null = senderId, mixed = false) {
  const url = new URL(`/api/webhooks/whatsapp/${tenantId}`, origin);
  if (method === "GET") {
    url.search = new URLSearchParams({
      "hub.mode": "subscribe",
      "hub.verify_token": verifyToken,
      "hub.challenge": "fixture-challenge",
    }).toString();
    return fetch(url, { signal: AbortSignal.timeout(5000) });
  }
  const change = { value: {
    ...(sender === null ? {} : { metadata: { phone_number_id: sender } }),
    statuses: [{ id: providerId, status: deliveryStatus }],
  } };
  const changes = mixed
    ? [{ value: { metadata: { phone_number_id: senderId }, statuses: [{ id: providerId, status: deliveryStatus }] } }, change]
    : [change];
  const body = JSON.stringify({ entry: [{ changes }] });
  return fetch(url, {
    method, body, signal: AbortSignal.timeout(5000),
    headers: {
      "Content-Type": "application/json",
      "X-Hub-Signature-256": "sha256=" + createHmac("sha256", auth).update(body).digest("hex"),
    },
  });
}

it.each([["GET","verify",30],["POST","delivery",300]] as const)(
  "%s waits for its installed limiter contract before calling the callback handler",
  async (method, scope, limit) => {
    vi.spyOn(console, "error").mockImplementation(() => undefined);
    mock.rpc.mockResolvedValue({ data: false, error: null });
    const denied = await webhook(method);
    expect(denied.status).toBe(429);
    expect(await denied.json()).toEqual({ error: "rate_limit_exceeded" });
    mock.rpc.mockResolvedValue({ data: null, error: { message: "fixture-only outage" } });
    const unavailable = await webhook(method);
    expect(unavailable.status).toBe(503);
    expect(await unavailable.json()).toEqual({ error: "rate_limit_unavailable" });
    expect(mock.from).not.toHaveBeenCalled();
    expect(mock.rpc).toHaveBeenCalledTimes(2);
    expect(mock.rpc).toHaveBeenLastCalledWith("powerhub_http_rate_limit_consume", {
      p_scope: `whatsapp-webhook-${scope}-ip`, p_window_seconds: 300,
      p_max_attempts: limit, p_key_hash: expect.stringMatching(/^[0-9a-f]{64}$/),
    });
  },
);

it("accepts fixture status only for the matching tenant, provider reference and WhatsApp channel", async () => {
  const enc = encryptTenantCredential(JSON.stringify({ accessToken: "not-a-real-token", appSecret: auth }));
  const configuration = {
    credential_ciphertext: enc.ciphertext,
    credential_iv: enc.iv,
    phone_number_id: senderId,
    webhook_verify_token_hash: hashWebhookVerifyToken(verifyToken),
  };
  const q = {
    select: vi.fn().mockReturnThis(),
    eq: vi.fn().mockReturnThis(),
    maybeSingle: vi.fn().mockResolvedValue({ data: configuration, error: null }),
  };
  const status = vi.fn();
  const rows = [
    { tenant_id: tenantId, channel: "whatsapp", provider_message_id: providerId, status: "submitted" },
    { tenant_id: tenantId, channel: "sms", provider_message_id: providerId, status: "submitted" },
    { tenant_id: 21, channel: "whatsapp", provider_message_id: providerId, status: "submitted" },
    { tenant_id: tenantId, channel: "whatsapp", provider_message_id: "unrelated", status: "submitted" },
  ];
  mock.from.mockImplementation(table => {
    if (table === "tenant_messaging_configurations") return q;
    expect(table).toBe("notification_messages");
    return { update: ({ status: next }: { status: string }) => {
      status(next);
      const filters = new Map<string, unknown>();
      const allowed = new Map<string, readonly unknown[]>();
      const apply = {
        eq: (column: string, value: unknown) => { filters.set(column, value); return apply; },
        in: (column: string, values: readonly unknown[]) => { allowed.set(column, values); return apply; },
        then: (resolve: (result: { error: null }) => void) => {
          for (const row of rows) {
            if ([...filters].every(([column, value]) => row[column as keyof typeof row] === value) &&
                [...allowed].every(([column, values]) => values.includes(row[column as keyof typeof row]))) {
              row.status = next;
            }
          }
          resolve({ error: null });
        },
      };
      return apply;
    } };
  });
  const get = await webhook("GET");
  expect(get.status).toBe(200);
  expect(get.headers.get("content-type")).toBe("text/plain; charset=utf-8");
  expect(await get.text()).toBe("fixture-challenge");
  expect(status).not.toHaveBeenCalled();
  const post = await webhook("POST");
  expect(post.status).toBe(200);
  expect(await post.json()).toEqual({ received: true });
  expect(status).toHaveBeenCalledOnce();
  expect(rows.map(row => row.status)).toEqual(["delivered","submitted","submitted","submitted"]);
  expect(q.eq.mock.calls).toEqual([
    ["tenant_id", tenantId], ["channel", "whatsapp"], ["is_active", true],
    ["tenant_id", tenantId], ["channel", "whatsapp"], ["is_active", true],
  ]);
  const retry = await webhook("POST");
  expect(retry.status).toBe(200);
  expect(await retry.json()).toEqual({ received: true });
  expect(rows.map(row => row.status)).toEqual(["delivered","submitted","submitted","submitted"]);
  for (const state of ["read", "sent", "failed", "unknown"]) {
    const callback=await webhook("POST",state);
    expect(callback.status).toBe(200);
    expect(await callback.json()).toEqual({ received: true });
    expect(rows.map(row => row.status)).toEqual(["read","submitted","submitted","submitted"]);
  }
});

it.each([
  [senderId, "10002", false],
  [senderId, " 10001", false],
  [senderId, 10001, false],
  [senderId, null, false],
  [senderId, "10002", true],
  [null, senderId, false],
] as const)("rejects signed callbacks before UPDATE unless configured and signed senders match (%s, %s, mixed=%s)", async (configured, signed, mixed) => {
  const enc = encryptTenantCredential(JSON.stringify({ accessToken: "not-a-real-token", appSecret: auth }));
  const q = {
    select: vi.fn().mockReturnThis(),
    eq: vi.fn().mockReturnThis(),
    maybeSingle: vi.fn().mockResolvedValue({
      data: { credential_ciphertext: enc.ciphertext, credential_iv: enc.iv, phone_number_id: configured }, error: null,
    }),
  };
  mock.from.mockImplementation(table => {
    expect(table).toBe("tenant_messaging_configurations");
    return q;
  });
  const response = await webhook("POST", "delivered", signed, mixed);
  expect(response.status).toBe(403);
  expect(mock.from).toHaveBeenCalledExactlyOnceWith("tenant_messaging_configurations");
  expect(q.select).toHaveBeenCalledWith("credential_ciphertext, credential_iv, phone_number_id");
});

it("reports a temporary failure when the callback status update cannot be saved", async () => {
  const enc = encryptTenantCredential(JSON.stringify({ accessToken: "not-a-real-token", appSecret: auth }));
  const q = {
    select: vi.fn().mockReturnThis(),
    eq: vi.fn().mockReturnThis(),
    maybeSingle: vi.fn().mockResolvedValue({
      data: { credential_ciphertext: enc.ciphertext, credential_iv: enc.iv, phone_number_id: senderId }, error: null,
    }),
  };
  const write = {
    eq: vi.fn().mockReturnThis(),
    in: vi.fn().mockReturnThis(),
    then: (resolve: (value: { error: { message: string } }) => void) =>
      resolve({ error: { message: "fixture-only status write outage" } }),
  };
  const update = vi.fn().mockReturnValue(write);
  mock.from.mockImplementation(table => table === "tenant_messaging_configurations" ? q : { update });
  const response = await webhook("POST");
  expect(response.status).toBe(503);
  expect(await response.json()).toEqual({ error: "database_unavailable" });
  expect(update).toHaveBeenCalledOnce();
  expect(write.in).toHaveBeenCalledExactlyOnceWith("status", ["pending", "processing", "submitted", "failed"]);
  expect(write.eq.mock.calls).toEqual([
    ["tenant_id", tenantId], ["channel", "whatsapp"], ["provider_message_id", providerId],
  ]);
});

it.each([
  ["SUPABASE_URL", "https://wfsaitbkrxjufhihjyim.supabase.co"],
  ["VITE_SUPABASE_URL", "https://wfsaitbkrxjufhihjyim.supabase.co"],
  ["POWERHUB_APPROVED_SUPABASE_ORIGIN", "https://wfsaitbkrxjufhihjyim.supabase.co"],
  ["POWERHUB_CLEAN_LAUNCH_PHASE", ""],
])("keeps prepared launch callback ingress inert even with a legacy enable flag (%s)", async (field, value) => {
  vi.stubEnv(field, value);
  vi.stubEnv("POWERHUB_PAGES_WHATSAPP_INGRESS", "enabled");
  for (const pages of ["1", "0"]) {
    vi.stubEnv("POWERHUB_CLOUDFLARE_PAGES", pages);
    for (const method of ["GET", "POST"] as const) {
      const response = await webhook(method);
      expect(response.status).toBe(410);
      await expect(response.json()).resolves.toEqual({ error: "whatsapp_ingress_disabled" });
    }
    // Verify the admission uses the mounted, case-insensitive path and
    // runs before JSON parsing, completely independently of the DB limiter.
    const invalid = await fetch(new URL("/API/WEBHOOKS/WHATSAPP/20/", origin), {
      method: "POST", headers: { "Content-Type": "application/json" }, body: "{",
      signal: AbortSignal.timeout(5000),
    });
    expect(invalid.status).toBe(410);
    await expect(invalid.json()).resolves.toEqual({ error: "whatsapp_ingress_disabled" });
  }
  expect(mock.rpc).not.toHaveBeenCalled();
  expect(mock.from).not.toHaveBeenCalled();
});
