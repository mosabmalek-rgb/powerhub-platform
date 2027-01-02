import { describe, expect, it, vi } from "vitest";

// Ordinary protected tenant caller with an in-memory DB adapter and a mock
// provider. No hosted authentication, persistent campaign, or live delivery.
const mock = vi.hoisted(() => ({ rpc: vi.fn(), from: vi.fn(), balance: vi.fn(), send: vi.fn() }));
vi.mock("./supabase-admin", () => ({ supabaseAdmin: () => ({ rpc: mock.rpc, from: mock.from }) }));
vi.mock("./tenant-crypto", () => ({
  decryptTenantCredential: () => JSON.stringify({ apiKey: "synthetic-not-a-provider-credential" }),
}));
vi.mock("./tweetsms-client", () => ({ sendTweetSms: mock.send, checkTweetSmsBalance: mock.balance }));

import { powerhubUnifiedMessagingRouter } from "./powerhub-unified-messaging";

type Row = Record<string, unknown>;

describe("ordinary manual templated SMS campaign (local synthetic adapters)", () => {
  it("submits a selected campaign once and preserves the result on exact operation replay", async () => {
    vi.resetAllMocks();
    const actor = { id: 7, openId: "11111111-1111-4111-8111-111111111101",
      role: "user", platformRole: null, accountStatus: "active", mustChangePassword: false };
    const device = "11111111-1111-4111-8111-111111111102";
    const operationId = "11111111-1111-4111-8111-111111111103";
    const expires = new Date(Date.now() + 86_400_000).toISOString();
    const membership = { tenant_id: 20, user_id: actor.id, role: "owner",
      is_active: true, membership_status: "active", expires_at: null };
    const subscription = { tenant_id: 20, status: "active", ends_at: expires,
      read_only_until: null, created_at: "2026-12-01T00:00:00.000Z" };
    const queue: Row[] = [], recipients: Row[] = [], campaigns: Row[] = [], audits: Row[] = [];
    const tables: Record<string, Row[]> = {
      platform_settings: [{ setting_key: "maintenance_mode", is_enabled: false, message: null }],
      sites: [{ id: 10, tenant_id: 20 }], tenant_members: [membership], tenant_subscriptions: [subscription],
      users: [{ id: actor.id, platform_role: null }], powerhub_message_campaigns: campaigns,
      powerhub_message_campaign_recipients: recipients, notification_messages: queue, audit_logs: audits,
    };
    mock.from.mockImplementation((table: string) => {
      if (!Object.prototype.hasOwnProperty.call(tables, table)) throw new Error("Unexpected mock relation: " + table);
      const filters: Array<(row: Row) => boolean> = [];
      let columns: string[] = [], cap = Number.MAX_SAFE_INTEGER;
      const query: any = {
        select(value: string) { columns = value.split(",").map(x => x.trim()); return query; },
        eq(field: string, value: unknown) { filters.push(row => row[field] === value); return query; },
        in(field: string, values: unknown[]) { filters.push(row => values.includes(row[field])); return query; },
        or(value: string) {
          const prefix = "expires_at.is.null,expires_at.gt.";
          expect(value.startsWith(prefix)).toBe(true);
          filters.push(row => row.expires_at === null || Date.parse(String(row.expires_at)) > Date.parse(value.slice(prefix.length)));
          return query;
        },
        order() { return query; },
        limit(value: number) { cap = value; return query; },
        maybeSingle: async () => ({ data: rows()[0] ?? null, error: null }),
        then(resolve: (value: unknown) => unknown, reject: (reason: unknown) => unknown) {
          return Promise.resolve({ data: rows(), error: null }).then(resolve, reject);
        },
        insert: async (value: Row) => {
          if (table !== "audit_logs") throw new Error("Unexpected mock insert");
          audits.push({ ...value, created_at: "2026-12-31T18:00:00.000Z" });
          return { data: null, error: null };
        },
      };
      function rows() {
        return tables[table].filter(row => filters.every(predicate => predicate(row))).slice(0, cap)
          .map(row => Object.fromEntries(columns.map(field => [field, row[field]])));
      }
      return query;
    });

    const claims: number[] = [], finishes: number[] = [];
    mock.rpc.mockImplementation(async (name: string, args: Record<string, unknown>) => {
      if (name === "powerhub_claim_user_device") {
        expect(args).toMatchObject({ p_user_id: actor.openId, p_device_id: device });
        return { data: [{ allowed: true }], error: null };
      }
      if (name === "powerhub_site_access_snapshot") {
        expect(args).toEqual({ p_user_id: actor.id, p_site_id: 10 });
        return { data: {
          user: { role: "user", platform_role: null, account_status: "active" },
          site: { tenant_id: 20, status: "active", invoice_due_days: 14, invoice_due_hours: 336 },
          membership, subscription, member_overrides: [], role_policies: [],
        }, error: null };
      }
      if (name === "powerhub_prepare_manual_message_campaign") {
        expect(args).toEqual({ p_tenant_id: 20, p_site_id: 10, p_template_id: 3,
          p_operation_id: operationId, p_subscriber_ids: [301, 302], p_actor_user_id: actor.id });
        const replayed = campaigns.length > 0;
        if (!replayed) {
          campaigns.push({ id: 90, tenant_id: 20, site_id: 10, requested: 2, queued: 2, status: "processing" });
          for (const [i, subscriberId] of [301, 302].entries()) {
            const id = 101 + i;
            recipients.push({ campaign_id: 90, notification_id: id });
            queue.push({ id, tenant_id: 20, subscriber_id: subscriberId, channel: "sms", status: "pending",
              rendered_text: i === 0 ? "Synthetic selected subscriber A" : "Synthetic selected subscriber B",
              recipient: i === 0 ? "+970599000001" : "+970599000002" });
          }
        }
        return { data: [{ campaign_id: 90, requested: 2, queued: 2, replayed }], error: null };
      }
      if (name === "powerhub_refresh_message_campaign") {
        expect(args).toEqual({ p_tenant_id: 20, p_site_id: 10, p_campaign_id: 90 });
        campaigns[0].status = queue.every(row => row.status === "submitted") ? "completed" : "processing";
        return { data: [{ status: campaigns[0].status }], error: null };
      }
      if (!["powerhub_claim_sms_notification", "powerhub_mark_sms_provider_request_started", "powerhub_finish_sms_notification"].includes(name)) {
        throw new Error("Unexpected mock RPC: " + name);
      }
      const row = queue.find(item => item.id === args.p_notification_id);
      if (!row) throw new Error("Unknown synthetic notification");
      expect(args.p_user_id).toBe(actor.id);
      if (name === "powerhub_claim_sms_notification") {
        claims.push(Number(row.id));
        if (row.status !== "pending") return { data: [], error: null };
        row.status = "processing";
        return { data: [{
          notification_id: row.id, tenant_id: row.tenant_id, recipient: row.recipient,
          rendered_text: row.rendered_text, api_endpoint: "https://example.invalid",
          credential_ciphertext: "mock-ciphertext", credential_iv: "mock-iv", sender_name: "Synthetic",
          attempt_number: 1, character_count: 30, segment_count: 1,
        }], error: null };
      }
      expect(row.status).toBe("processing");
      if (name === "powerhub_mark_sms_provider_request_started") return { data: true, error: null };
      expect(args.p_success).toBe(true);
      row.status = "submitted";
      finishes.push(Number(row.id));
      return { data: [{ notification_id: row.id, status: row.status }], error: null };
    });
    mock.balance.mockResolvedValueOnce({ ok: true, balance: 10 })
      .mockResolvedValueOnce({ ok: true, balance: 9 })
      .mockResolvedValueOnce({ ok: true, balance: 9 })
      .mockResolvedValueOnce({ ok: true, balance: 8 });
    mock.send.mockResolvedValueOnce({ ok: true, providerMessageId: "synthetic-manual-A" })
      .mockResolvedValueOnce({ ok: true, providerMessageId: "synthetic-manual-B" });

    // Each invocation is an independent synthetic authenticated request with
    // normal tenant/device and subscription checks, not an admin shortcut.
    const caller = () => powerhubUnifiedMessagingRouter.createCaller({
      user: actor as never, req: { headers: { "x-powerhub-device-id": device } } as never, res: {} as never,
    });
    const input = { siteId: 10, templateId: 3, subscriberIds: [301, 302], operationId };
    await expect(caller().sendManual(input)).resolves.toMatchObject({
      campaignId: 90, operationId, status: "completed", requested: 2, submitted: 2,
      failed: 0, skipped: 0, pending: 0, processing: 0, needsReview: 0, replayed: false,
    });
    await expect(caller().sendManual(input)).resolves.toMatchObject({
      campaignId: 90, operationId, status: "completed", requested: 2, submitted: 2,
      failed: 0, pending: 0, processing: 0, needsReview: 0, results: [], replayed: true,
    });
    expect(campaigns).toHaveLength(1);
    expect(recipients).toHaveLength(2);
    expect(queue.map(row => row.status)).toEqual(["submitted", "submitted"]);
    expect(claims).toEqual([101, 102]);
    expect(finishes).toEqual([101, 102]);
    expect(mock.send.mock.calls.map(([args]) => args.message)).toEqual([
      "Synthetic selected subscriber A", "Synthetic selected subscriber B",
    ]);
    expect(mock.balance).toHaveBeenCalledTimes(4);
    expect(mock.rpc.mock.calls.filter(([name]) => name === "powerhub_claim_user_device")).toHaveLength(2);
    expect(mock.rpc.mock.calls.filter(([name]) => name === "powerhub_site_access_snapshot")).toHaveLength(2);
    expect(mock.rpc.mock.calls.filter(([name]) => name === "powerhub_prepare_manual_message_campaign")).toHaveLength(2);
    expect(audits.map(row => [row.action, row.actor_platform_role])).toEqual([
      ["send_manual", null], ["send_manual_replay", null],
    ]);
  });
});
