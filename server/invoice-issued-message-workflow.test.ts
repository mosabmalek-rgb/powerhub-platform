import { describe, expect, it, vi } from "vitest";

// Normal local scheduler stages, with a synthetic committed queue and mocks
// at every external adapter. The invoice issuance SQL producer is covered
// separately by unified_invoice_issued_automation.sql; this is its handoff
// contract, not a real invoice issuance or provider delivery.
const mock = vi.hoisted(() => ({ rpc: vi.fn(), from: vi.fn(), audit: vi.fn(),
  balance: vi.fn(), send: vi.fn() }));
vi.mock("./supabase-admin", () => ({ supabaseAdmin: () => ({ rpc: mock.rpc, from: mock.from }) }));
vi.mock("./powerhub-supabase", () => ({ writeSupabaseAudit: mock.audit, requireSupabaseSiteRole: vi.fn() }));
vi.mock("./_core/trpc", async () => {
  const { initTRPC } = await import("@trpc/server");
  const t = initTRPC.create();
  return { protectedProcedure: t.procedure, router: t.router };
});
vi.mock("./tenant-crypto", () => ({
  decryptTenantCredential: () => JSON.stringify({ apiKey: "synthetic-not-a-provider-credential" }),
}));
vi.mock("./tweetsms-client", () => ({ sendTweetSms: mock.send, checkTweetSmsBalance: mock.balance }));

import { processAutomaticInvoiceNotifications, processAutomaticUnifiedNotifications } from "./notification-worker";
import { processUnifiedMessagingAutomations } from "./powerhub-unified-messaging";

type Row = Record<string, unknown>;

describe("normal invoice-issued and reminder scheduler handoff (SMS adapter mocked)", () => {
  it("dispatches event-queued invoice and reminder only through their respective stages", async () => {
    vi.resetAllMocks();
    const now = new Date("2026-12-31T18:00:00.000Z");
    const due = "2026-12-31T17:59:00.000Z";
    const base = { tenant_id: 20, subscriber_id: 301, status: "pending",
      scheduled_at: due, created_at: due, send_type: "automatic", channel: "sms",
      recipient: "+970599000000" };
    const queue = [
      { ...base, id: 101, event_type: "invoice_issued", rendered_text: "Synthetic newly issued invoice", invoice_id: 501 },
      { ...base, id: 102, event_type: "invoice_overdue", rendered_text: "Synthetic outstanding balance reminder", invoice_id: 502, send_type: "scheduled" },
      { ...base, id: 103, event_type: "manual", rendered_text: "Synthetic manual message", invoice_id: null, send_type: "manual" },
      { ...base, id: 104, event_type: "invoice_issued", rendered_text: "Synthetic WhatsApp message", invoice_id: 503, channel: "whatsapp" },
    ];
    const tables: Record<string, Row[]> = {
      notification_messages: queue,
      users: [{ id: 7, account_status: "active", platform_role: "platform_admin" }],
      tenant_messaging_configurations: [],
      subscribers: [{ id: 301, tenant_id: 20, site_id: 30 }],
      powerhub_message_automations: [{ id: 9, tenant_id: 20, site_id: 30, template_id: 3,
        name: "Synthetic invoice-issued automation", event_type: "invoice_issued", send_type: "automatic",
        schedule_type: "none", schedule_anchor_at: null, timezone: "Asia/Gaza", created_at: due,
        enabled: true, archived_at: null }],
      powerhub_message_templates: [{ id: 3, tenant_id: 20, body: "Invoice {{invoice_no}}", channel: "sms", is_active: true }],
    };
    // Honor the actual selector predicates and projection; do not preselect
    // the expected IDs or hard-code different results for the two workers.
    mock.from.mockImplementation((table: string) => {
      if (!Object.prototype.hasOwnProperty.call(tables, table)) throw new Error("Unexpected mock relation: " + table);
      const filters: Array<(row: Row) => boolean> = [];
      const ordering: Array<{ field: string; ascending: boolean }> = [];
      let columns: string[] = [], cap = Number.MAX_SAFE_INTEGER;
      const query: any = {
        select(value: string) { columns = value.split(",").map(x => x.trim()); return query; },
        eq(field: string, value: unknown) { filters.push(row => row[field] === value); return query; },
        neq(field: string, value: unknown) { filters.push(row => row[field] !== value); return query; },
        in(field: string, values: unknown[]) { filters.push(row => values.includes(row[field])); return query; },
        is(field: string, value: unknown) { filters.push(row => row[field] === value); return query; },
        gt(field: string, value: number) { filters.push(row => Number(row[field]) > value); return query; },
        not(field: string, operator: string, value: unknown) {
          expect(operator).toBe("is");
          expect(value).toBeNull();
          filters.push(row => row[field] !== null && row[field] !== undefined);
          return query;
        },
        lte(field: string, value: string) {
          filters.push(row => typeof row[field] === "string" && Date.parse(String(row[field])) <= Date.parse(value));
          return query;
        },
        or(value: string) {
          const prefix = "scheduled_at.is.null,scheduled_at.lte.";
          expect(value.startsWith(prefix)).toBe(true);
          const cutoff = value.slice(prefix.length);
          expect(cutoff).toBe(now.toISOString());
          filters.push(row => row.scheduled_at === null || Date.parse(String(row.scheduled_at)) <= Date.parse(cutoff));
          return query;
        },
        order(field: string, options: { ascending: boolean }) { ordering.push({ field, ascending: options.ascending }); return query; },
        limit(value: number) { cap = value; return query; },
        maybeSingle: async () => ({ data: rows()[0] ?? null, error: null }),
        then(resolve: (value: unknown) => unknown, reject: (reason: unknown) => unknown) {
          return Promise.resolve({ data: rows(), error: null }).then(resolve, reject);
        },
      };
      function rows() {
        return tables[table].filter(row => filters.every(predicate => predicate(row)))
          .sort((a, b) => {
            for (const { field, ascending } of ordering) {
              const av = a[field], bv = b[field];
              const c = typeof av === "number" && typeof bv === "number" ? av - bv : String(av).localeCompare(String(bv));
              if (c) return ascending ? c : -c;
            }
            return 0;
          }).slice(0, cap).map(row => Object.fromEntries(columns.map(field => [field, row[field]])));
      }
      return query;
    });

    const claimed: number[] = [], finished: number[] = [];
    mock.rpc.mockImplementation(async (name: string, args: Record<string, unknown>) => {
      if (name === "powerhub_reclaim_stale_sms_notifications") return { data: 0, error: null };
      if (!["powerhub_claim_sms_notification", "powerhub_mark_sms_provider_request_started", "powerhub_finish_sms_notification"].includes(name)) {
        throw new Error("Unexpected mock RPC: " + name);
      }
      const row = queue.find(item => item.id === args.p_notification_id);
      if (!row) throw new Error("Unknown mock notification");
      if (name === "powerhub_claim_sms_notification") {
        claimed.push(row.id);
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
      finished.push(row.id);
      return { data: [{ notification_id: row.id, status: row.status }], error: null };
    });
    mock.balance.mockResolvedValueOnce({ ok: true, balance: 10 })
      .mockResolvedValueOnce({ ok: true, balance: 9 })
      .mockResolvedValueOnce({ ok: true, balance: 9 })
      .mockResolvedValueOnce({ ok: true, balance: 8 });
    mock.send.mockResolvedValueOnce({ ok: true, providerMessageId: "synthetic-invoice" })
      .mockResolvedValueOnce({ ok: true, providerMessageId: "synthetic-reminder" });
    mock.audit.mockResolvedValue(undefined);

    // Same three message stages, same order as the ordinary receiver.
    await expect(processAutomaticInvoiceNotifications(now)).resolves.toMatchObject({
      scanned: 1, deferred: 0, submitted: 1, failed: 0, needsReview: 0,
    });
    expect(claimed).toEqual([101]);
    await expect(processUnifiedMessagingAutomations(now)).resolves.toMatchObject({
      automations: 1, results: [{ automationId: 9, status: "skipped", requested: 0, queued: 0 }],
    });
    expect(claimed).toEqual([101]);
    expect(mock.rpc.mock.calls.some(([name]) => ["powerhub_claim_unified_automation_run_v2",
      "powerhub_queue_automation_page_v2", "powerhub_enqueue_invoice_sms"].includes(name))).toBe(false);
    await expect(processAutomaticUnifiedNotifications(now)).resolves.toMatchObject({
      scanned: 1, submitted: 1, failed: 0, needsReview: 0, blockedScopes: 0,
    });
    expect(claimed).toEqual([101, 102]);
    expect(finished).toEqual([101, 102]);
    expect(queue.map(row => row.status)).toEqual(["submitted", "submitted", "pending", "pending"]);
    // Two simulated SMS submissions only. Manual and WhatsApp queued rows
    // remain pending; no outbound WhatsApp capability or live delivery claimed.
    expect(mock.send.mock.calls.map(([args]) => args.message)).toEqual([
      "Synthetic newly issued invoice", "Synthetic outstanding balance reminder",
    ]);
    expect(mock.balance).toHaveBeenCalledTimes(4);
    expect(mock.audit).toHaveBeenCalledTimes(1);
    expect(mock.rpc.mock.calls.filter(([name]) => name === "powerhub_reclaim_stale_sms_notifications")).toHaveLength(3);
  });
});
