import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({ rpc: vi.fn(), from: vi.fn(), audit: vi.fn() }));
vi.mock("./supabase-admin", () => ({ supabaseAdmin: () => ({ rpc: state.rpc, from: state.from }) }));
vi.mock("./powerhub-supabase", () => ({ writeSupabaseAudit: state.audit, requireSupabaseSiteRole: vi.fn() }));
vi.mock("./_core/trpc", async () => {
  const { initTRPC } = await import("@trpc/server");
  const t = initTRPC.create();
  return { protectedProcedure: t.procedure, router: t.router };
});
vi.mock("./notification-worker", () => ({
  countUnconfirmedNeedsReviewPersistence: vi.fn(), countUnpersistedNeedsReview: vi.fn(),
  effectiveNeedsReviewCount: vi.fn(), processNotificationById: vi.fn(), processNotificationQueueForTenant: vi.fn(),
}));

import { processUnifiedMessagingAutomations } from "./powerhub-unified-messaging";
import { validateAutomationIdPage } from "./unified-messaging-automation-policy";

const now = new Date("2026-12-07T08:00:00.000Z");
const previousAttemptId = "00000000-0000-4000-8000-000000000079";

function setup(partialReadback = false, finalization: "ok" | "committed-error" | "committed-rejection" | "processing" | "mismatch" | "read-error" | "missing-row" | "future-lease" | "missing-lease" | "invalid-lease" | "invalid-finished" = "ok", templateActive = true, queueWrite: "ok" | "committed-error" | "committed-rejection" | "not-committed" = "ok", replay: "none" | "valid" | "wrong-subscriber" | "duplicate" | "missing-occurrence" | "unfenced" | "wrong-post-write" | "unfenced-post-write" = "none", linkMode: "none" | "fresh" | "historical" | "portal-error" = "none", linkWrite: "ok" | "committed-error" | "committed-rejection" | "missing" | "revoked" | "wrong-invoice" | "read-error" = "ok", templateScope: "valid" | "missing" | "wrong-tenant" | "wrong-id" = "valid", paymentScope: "valid" | "missing-subscriber" | "missing-invoice" | "wrong-owner" | "second-missing-invoice" | "unallocated" | "two-valid" | "short-pages" | "same-invoice" | "malformed-subscriber" | "malformed-invoice" | "missing-invoice-identity" = "valid", pageFault: "none" | "payment" | "subscriber" | "payment-null" | "payment-object" | "payment-empty" | "subscriber-null" | "subscriber-object" | "subscriber-empty" | "invoice-null" | "invoice-object" | "automation-null" | "automation-object" | "persisted-null" | "persisted-object" | "invoice-duplicate" | "balance-wrong-subscriber" | "balance-negative" | "balance-zero" = "none", overdueReplay: "none" | "valid" | "wrong-subscriber" | "wrong-invoice" = "none", claimMode: "ok" | "false" | "array-false" | "array-true" | "error" | "rejected" | "null" | "malformed-array" = "ok", schedule: { data: unknown } | null = null, subscriberCreation = false) {
  const stored: Array<Record<string, unknown>> = [];
  if (replay !== "none" && replay !== "wrong-post-write" && replay !== "unfenced-post-write") {
    const occurrence = "event:service_alert:2026-12-07";
    const key = "automation:9:subscriber:1:occurrence:" + occurrence;
    stored.push({ id: 100, tenant_id: 20, automation_id: 9, subscriber_id: replay === "wrong-subscriber" ? 999 : 1,
      invoice_id: null, payment_id: null, channel: "sms", event_type: "service_alert", operation_key: key,
      payload: replay === "missing-occurrence" ? {} : { occurrenceKey: occurrence } });
    if (replay === "duplicate") stored.push({ ...stored[0], id: 200 });
  }
  if (linkMode === "historical") {
    stored.push({ id: 100, tenant_id: 20, automation_id: 9, subscriber_id: 1,
      invoice_id: 41, payment_id: 51, channel: "sms", event_type: "payment_received", operation_key: "automation:9:payment:51",
      payload: { occurrenceKey: "event:payment_received:1", renderedText: "Original durable message" } });
  }
  if (overdueReplay !== "none") {
    stored.push({ id: 100, tenant_id: 20, automation_id: 9,
      subscriber_id: overdueReplay === "wrong-subscriber" ? 999 : 2,
      invoice_id: overdueReplay === "wrong-invoice" ? 999 : 42, payment_id: null,
      channel: "sms", event_type: "invoice_overdue",
      operation_key: "automation:9:invoice:42:eligible",
      payload: { occurrenceKey: "event:invoice_overdue:1", renderedText: "Original overdue message" } });
  }
  const finish = vi.fn();
  const upserts = vi.fn();
  const readFilters: Array<[string, unknown]> = [];
  let terminalRow: Record<string, unknown> | null = null;
  let claimedAttempt: unknown;
  const committedLinks: Array<{ invoiceId: unknown; hash: unknown; preview: unknown }> = [];
  for (const row of stored) {
    const payload = row.payload as Record<string, unknown>;
    row.producer_attempt_id = replay === "unfenced" ? null : previousAttemptId;
    row.payload = { ...payload, operationKey: row.operation_key, automationId: row.automation_id };
  }
  let linkRow: Record<string, unknown> | null = null;
  const linkReadFilters: Array<[string, unknown]> = [];
  const templateReadFilters: Array<[string, unknown]> = [];
  const invoiceReadIds: unknown[][] = [];
  // Count terminal mock reads, not PostgREST query builder construction.
  const terminalReads: string[] = [];
  state.rpc.mockImplementation(async (name: string, args: unknown) => {
    if (name === "powerhub_reclaim_stale_sms_notifications") return { data: 0, error: null };
    if (name === "powerhub_unified_messaging_next_occurrence" && schedule !== null) {
      return { data: schedule.data, error: null };
    }
    if (name === "powerhub_public_base_url") return { data: "https://example.invalid", error: null };
    if (name === "powerhub_subscriber_creation_page_v2" && subscriberCreation) {
      const a = args as Record<string, unknown>;
      expect(a).toMatchObject({ p_tenant_id: 20, p_site_id: 30, p_automation_id: 9,
        p_activation_floor: "2026-12-01T00:00:00Z", p_after_subscriber_id: 0 });
      if (pageFault === "subscriber-null") return { data: null, error: null };
      if (pageFault === "subscriber-object") return { data: {}, error: null };
      const rows = [{ id: 1, full_name: "One", subscriber_no: "SUB-1", phone: "+970599000001" }];
      if (pageFault === "subscriber") rows.push(rows[0]);
      return { data: rows, error: null };
    }
    if (name === "powerhub_payment_completion_page_v2") {
      const a = args as Record<string, unknown>;
      expect(a).toMatchObject({ p_tenant_id: 20, p_site_id: 30, p_automation_id: 9 });
      const data = [{ id: 51, subscriber_id: paymentScope === "missing-subscriber" ? 999 : paymentScope === "malformed-subscriber" ? true : 1,
        invoice_id: paymentScope === "unallocated" ? null : paymentScope === "malformed-invoice" ? "041" : paymentScope === "missing-invoice-identity" ? undefined : 41, amount: 10, paid_at: now.toISOString() }];
      if (["second-missing-invoice", "two-valid", "short-pages"].includes(paymentScope)) data.push({ id: 52, subscriber_id: 2, invoice_id: 42, amount: 10, paid_at: now.toISOString() });
      if (paymentScope === "same-invoice") data.push({ id: 52, subscriber_id: 1, invoice_id: 41, amount: 10, paid_at: now.toISOString() });
      if (pageFault === "payment-null") return { data: null, error: null };
      if (pageFault === "payment-object") return { data: {}, error: null };
      if (pageFault === "payment-empty") return { data: [], error: null };
      if (pageFault === "payment") data.push(data[0]);
      const remaining = data.filter(row => row.id > Number(a.p_after_payment_id));
      return { data: paymentScope === "short-pages" ? remaining.slice(0, 1) : remaining, error: null };
    }
    if (name === "powerhub_touch_unified_automation_run_v2") {
      expect(args).toMatchObject({ p_attempt_id: claimedAttempt });
      return { data: true, error: null };
    }
    if (name === "powerhub_queue_automation_page_v2") {
      const a = args as Record<string, unknown>;
      expect(a).toMatchObject({ p_tenant_id: 20, p_site_id: 30, p_automation_id: 9, p_attempt_id: claimedAttempt });
      const rows = a.p_rows as Array<Record<string, unknown>>;
      upserts(rows);
      const linkRejected = rows.some(row => row.link_token_hash != null) && ["missing", "revoked", "wrong-invoice", "read-error"].includes(linkWrite);
      if (queueWrite === "not-committed" || linkRejected) return { data: null, error: { message: "atomic page rejected" } };
      for (const row of rows) {
        if (row.link_token_hash != null) {
          expect(row.link_token_hash).toMatch(/^[0-9a-f]{64}$/);
          expect(row.link_token_preview).toMatch(/^[A-Za-z0-9_-]{8}$/);
          committedLinks.push({ invoiceId: row.invoice_id, hash: row.link_token_hash, preview: row.link_token_preview });
        }
        stored.push({ payment_id: null, ...row, id: 101 + stored.length,
          producer_attempt_id: replay === "unfenced-post-write" ? null : claimedAttempt, ...(replay === "wrong-post-write" ? { subscriber_id: 999 } : {}) });
      }
      if (queueWrite === "committed-rejection" || linkWrite === "committed-rejection") throw new Error("response lost");
      if (queueWrite === "committed-error" || linkWrite === "committed-error") return { data: null, error: { message: "response unavailable" } };
      return { data: null, error: null };
    }
    if (name === "powerhub_claim_unified_automation_run_v2") {
      claimedAttempt = (args as Record<string, unknown>).p_attempt_id;
      expect(claimedAttempt).toMatch(/^[0-9a-f-]{36}$/);
      if (claimMode === "rejected") throw new Error("claim response lost");
      if (claimMode === "error") return { data: null, error: { message: "claim response unavailable" } };
      const data = claimMode === "false" ? false : claimMode === "array-false" ? [false] :
        claimMode === "array-true" ? [true] : claimMode === "null" ? null :
        claimMode === "malformed-array" ? [true, false] : true;
      return { data, error: null };
    }
    if (name === "powerhub_finish_unified_automation_run_v2") {
      finish(args);
      const a = args as Record<string, unknown>;
      terminalRow = { status: a.p_status, requested: a.p_requested, queued: a.p_queued,
        skipped: a.p_skipped, failed: a.p_failed, error: a.p_error,
        finished_at: now.toISOString(), lease_until: new Date(now.getTime() - 1).toISOString(), producer_attempt_id: a.p_attempt_id };
      expect(a.p_attempt_id).toBe(claimedAttempt);
      if (finalization === "ok") return { data: null, error: null };
      if (finalization === "processing") terminalRow = { ...terminalRow, status: "processing", finished_at: null, lease_until: now.toISOString() };
      if (finalization === "mismatch") terminalRow = { ...terminalRow, queued: 999 };
      if (finalization === "future-lease") terminalRow = { ...terminalRow, lease_until: new Date(now.getTime() + 60_000).toISOString() };
      if (finalization === "missing-lease") terminalRow = { ...terminalRow, lease_until: null };
      if (finalization === "invalid-lease") terminalRow = { ...terminalRow, lease_until: "invalid" };
      if (finalization === "invalid-finished") terminalRow = { ...terminalRow, finished_at: "invalid" };
      if (finalization === "missing-row") terminalRow = null;
      if (finalization === "committed-rejection") throw new Error("response lost");
      return { data: null, error: { message: "response unavailable" } };
    }
    throw new Error("Unexpected RPC " + name);
  });
  state.from.mockImplementation((table: string) => {
    const query: any = {
      select(columns: string) { query.columns = columns; return query; }, eq(key: string, value: unknown) {
        if (table === "powerhub_message_automation_runs") readFilters.push([key, value]);
        if (table === "invoice_share_links") linkReadFilters.push([key, value]);
        if (table === "powerhub_message_templates") templateReadFilters.push([key, value]);
        return query;
      }, is() { return query; },
      gt() { return query; }, gte() { return query; }, lte() { return query; }, not() { return query; }, like() { return query; }, in(key: string, values: unknown[]) {
        if (key === "id") query.requestedIds = values;
        if (table === "invoices" && key === "id") invoiceReadIds.push([...values]);
        if (key === "operation_key") query.operationKeys = values;
        if (key === "subscriber_id") query.subscriberIds = values;
        return query;
      }, order() { return query; }, limit() { return query; },
      upsert() { throw new Error("Legacy direct queue write is forbidden in v2"); },
      maybeSingle: async () => {
        terminalReads.push(table);
        return {
        data: table === "users" ? { id: 7 } : table === "powerhub_message_templates"
          ? (templateScope === "missing" ? null : {
            id: templateScope === "wrong-id" ? 4 : 3,
            tenant_id: templateScope === "wrong-tenant" ? 21 : 20,
            body: linkMode === "none" && overdueReplay === "none" ? "Hello {{subscriber_name}}" : "{{invoice_link}} {{portal_link}}",
            channel: "sms", is_active: templateActive,
          })
          : table === "invoice_share_links" ? linkRow
          : table === "site_portal_settings" ? { portal_code: "fixture" }
          : table === "powerhub_message_automation_runs" ? terminalRow : null,
        error: (table === "powerhub_message_automation_runs" && finalization === "read-error") ||
          (table === "site_portal_settings" && linkMode === "portal-error") ||
          (table === "invoice_share_links" && linkWrite === "read-error") ? { message: "read unavailable" } : null,
        };
      },
      then(resolve: (value: unknown) => unknown, reject: (reason: unknown) => unknown) {
        terminalReads.push(table);
        let data: unknown[] = [];
        if (table === "powerhub_message_automations") data = [{ id: 9, tenant_id: 20, site_id: 30, template_id: 3,
          event_type: subscriberCreation ? "subscriber_created" : overdueReplay !== "none" ? "invoice_overdue" : linkMode === "none" ? "service_alert" : "payment_received", send_type: schedule === null ? "automatic" : "scheduled", schedule_type: schedule === null ? "none" : "weekly", schedule_anchor_at: "2026-12-01T00:00:00Z", timezone: "Asia/Gaza", created_at: "2026-12-01T00:00:00Z" }];
        if (table === "payments" && linkMode !== "none") {
          data = [{ id: 51, subscriber_id: paymentScope === "missing-subscriber" ? 999 : 1,
            invoice_id: paymentScope === "unallocated" ? null : 41, amount: 10, paid_at: now.toISOString() }];
          if (["second-missing-invoice", "two-valid", "short-pages"].includes(paymentScope)) data.push({ id: 52, subscriber_id: 2, invoice_id: 42, amount: 10, paid_at: now.toISOString() });
        }
        if (table === "invoices" && linkMode !== "none" && paymentScope !== "missing-invoice") {
          data = [{ id: 41, subscriber_id: paymentScope === "wrong-owner" ? 2 : 1, balance_due: 10, total_amount: 20 }];
          if (paymentScope === "two-valid" || paymentScope === "short-pages") {
            data.push({ id: 42, subscriber_id: 2, balance_due: 10, total_amount: 20 });
          }
        }
        if (table === "invoices" && overdueReplay !== "none") {
          data = [
            { id: 41, subscriber_id: 1, balance_due: 10, total_amount: 20, due_date: "2026-12-01T00:00:00Z", status: "overdue" },
            { id: 42, subscriber_id: 2, balance_due: 10, total_amount: 20, due_date: "2026-12-01T00:00:00Z", status: "overdue" },
          ];
        }
        if (table === "subscribers") data = [{ id: 1, full_name: "One", subscriber_no: "SUB-1", phone: "+970599000001" },
          { id: 2, full_name: "Two", subscriber_no: "SUB-2", phone: "+970599000002" }];
        if (query.requestedIds && (table === "subscribers" || table === "invoices")) {
          data = data.filter((row: any) => query.requestedIds.includes(row.id));
        }
        if ((table === "payments" && pageFault === "payment") || (table === "subscribers" && pageFault === "subscriber")) {
          if (data.length) data.push(data[0]);
        }
        if (table === "notification_messages") {
          if (pageFault === "persisted-null") return Promise.resolve({ data: null, error: null }).then(resolve, reject);
          if (pageFault === "persisted-object") return Promise.resolve({ data: {}, error: null }).then(resolve, reject);
          const matching = query.operationKeys ? stored.filter(row => query.operationKeys.includes(row.operation_key)) : stored;
          data = query.writing ? stored : partialReadback ? matching.slice(0, 1) : matching;
        }
        if (table === "notification_messages" && query.writing) {
          if (queueWrite === "committed-rejection") return Promise.reject(new Error("upsert response lost")).then(resolve, reject);
          if (queueWrite !== "ok") return Promise.resolve({ data: null, error: { message: "upsert response unavailable" } }).then(resolve, reject);
        }
        if (table === "invoices") {
          if (query.columns === "id,subscriber_id,balance_due") {
            data = data.filter((row: any) => query.subscriberIds?.includes(row.subscriber_id));
            if (pageFault === "balance-wrong-subscriber") data = [{ id: 41, subscriber_id: 999, balance_due: 10 }];
            if (pageFault === "balance-negative") data = [{ id: 41, subscriber_id: 1, balance_due: -10 }];
            if (pageFault === "balance-zero") data = [{ id: 41, subscriber_id: 1, balance_due: 0 }];
          }
          if (pageFault === "invoice-duplicate" && data.length) data.push(data[0]);
          if (pageFault === "invoice-null") return Promise.resolve({ data: null, error: null }).then(resolve, reject);
          if (pageFault === "invoice-object") return Promise.resolve({ data: {}, error: null }).then(resolve, reject);
        }
        if (table === "powerhub_message_automations") {
          if (pageFault === "automation-null") return Promise.resolve({ data: null, error: null }).then(resolve, reject);
          if (pageFault === "automation-object") return Promise.resolve({ data: {}, error: null }).then(resolve, reject);
        }
        if (table === "subscribers") {
          if (pageFault === "subscriber-null") return Promise.resolve({ data: null, error: null }).then(resolve, reject);
          if (pageFault === "subscriber-object") return Promise.resolve({ data: {}, error: null }).then(resolve, reject);
          if (pageFault === "subscriber-empty") return Promise.resolve({ data: [], error: null }).then(resolve, reject);
        }
        return Promise.resolve({ data, error: null }).then(resolve, reject);
      },
    };
    return query;
  });
  return { stored, finish, readFilters, upserts, linkReadFilters, templateReadFilters, committedLinks, invoiceReadIds, terminalReads };
}

describe("automation producer persistence and audit outcomes", () => {
  beforeEach(() => { state.rpc.mockReset(); state.from.mockReset(); state.audit.mockReset(); });

  it.each([
    ["SUPABASE_URL", "https://wfsaitbkrxjufhihjyim.supabase.co"],
    ["VITE_SUPABASE_URL", "https://wfsaitbkrxjufhihjyim.supabase.co"],
    ["POWERHUB_APPROVED_SUPABASE_ORIGIN", "https://wfsaitbkrxjufhihjyim.supabase.co"],
    ["POWERHUB_CLEAN_LAUNCH_PHASE", ""],
  ] as const)("does not reclaim, claim, queue or audit on a prepared launch target (%s)", async (key,value) => {
    vi.stubEnv(key,value);
    try {
      await expect(processUnifiedMessagingAutomations(now)).rejects.toMatchObject({ code: "PRECONDITION_FAILED" });
      expect(state.rpc).not.toHaveBeenCalled();expect(state.from).not.toHaveBeenCalled();expect(state.audit).not.toHaveBeenCalled();
    } finally { vi.unstubAllEnvs(); }
  });
  it.each([
    { data: null }, { data: [] }, { data: [{ due: "false" }] },
    { data: [{ due: false, occurrence_at: now.toISOString(), occurrence_key: null }] },
    { data: [{ due: true, occurrence_at: "invalid", occurrence_key: "weekly:valid" }] },
    { data: [{ due: true, occurrence_at: new Date(now.getTime() + 60_000).toISOString(), occurrence_key: "weekly:future" }] },
    { data: [{ due: true, occurrence_at: now.toISOString(), occurrence_key: " " }] },
    { data: [{ due: false, occurrence_at: null, occurrence_key: null }, { due: false, occurrence_at: null, occurrence_key: null }] },
  ])("rejects ambiguous scheduled occurrences before claiming: %j", async (schedule) => {
    const { stored, finish, upserts } = setup(false, "ok", true, "ok", "none", "none", "ok", "valid", "valid", "none", "none", "ok", schedule);
    const result = await processUnifiedMessagingAutomations(now);
    expect(result.results).toMatchObject([{ status: "failed" }]);
    expect(state.rpc.mock.calls.some(([name]) => name === "powerhub_claim_unified_automation_run_v2")).toBe(false);
    expect(finish).not.toHaveBeenCalled();
    expect(upserts).not.toHaveBeenCalled();
    expect(stored).toHaveLength(0);
  });
  it.each([false, true])("preserves valid scheduled occurrence decision: due=%s", async (due) => {
    const schedule = { data: [{ due, occurrence_at: due ? now.toISOString() : null, occurrence_key: due ? "weekly:2026-12-07T10:00:00" : null }] };
    const { finish, upserts } = setup(false, "ok", true, "ok", "none", "none", "ok", "valid", "valid", "none", "none", "ok", schedule);
    const result = await processUnifiedMessagingAutomations(now);
    expect(result.results).toMatchObject([{ status: due ? "completed" : "skipped" }]);
    expect(finish).toHaveBeenCalledTimes(due ? 1 : 0);
    expect(upserts).toHaveBeenCalledTimes(due ? 1 : 0);
  });
  it.each(["error", "rejected", "null", "malformed-array"] as const)("does not process or finalize an unconfirmed claim: %s", async (mode) => {
    const { stored, finish, upserts } = setup(false, "ok", true, "ok", "none", "fresh", "ok", "valid", "valid", "none", "none", mode);
    const result = await processUnifiedMessagingAutomations(now);
    expect(result).toMatchObject({ unconfirmedClaims: 1, unconfirmedFinalizations: 0, results: [{ status: "unconfirmed", claimState: "unconfirmed" }] });
    expect(state.rpc.mock.calls.filter(([name]) => name === "powerhub_claim_unified_automation_run_v2")).toHaveLength(1);
    expect(state.rpc.mock.calls.some(([name]) => name === "powerhub_create_invoice_share_link")).toBe(false);
    expect(stored).toHaveLength(0);
    expect(upserts).not.toHaveBeenCalled();
    expect(finish).not.toHaveBeenCalled();
    expect(state.audit).not.toHaveBeenCalled();
  });
  it.each(["false", "array-false"] as const)("skips an explicit negative claim: %s", async (mode) => {
    const { finish, upserts } = setup(false, "ok", true, "ok", "none", "none", "ok", "valid", "valid", "none", "none", mode);
    const result = await processUnifiedMessagingAutomations(now);
    expect(result).toMatchObject({ unconfirmedClaims: 0, unconfirmedFinalizations: 0, results: [{ status: "skipped" }] });
    expect(finish).not.toHaveBeenCalled();
    expect(upserts).not.toHaveBeenCalled();
    expect(state.audit).not.toHaveBeenCalled();
  });
  it("consumes the subscriber creation page RPC and persists a non-payment message", async () => {
    const { stored, finish, upserts } = setup(false, "ok", true, "ok", "none", "none", "ok", "valid", "valid", "none", "none", "ok", null, true);
    const result = await processUnifiedMessagingAutomations(now);
    expect(result.results).toMatchObject([{ status: "completed", requested: 1, queued: 1 }]);
    expect(upserts).toHaveBeenCalledTimes(1);
    expect(stored).toMatchObject([{ subscriber_id: 1, invoice_id: null, payment_id: null,
      event_type: "subscriber_reference", operation_key: "automation:9:subscriber:1" }]);
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "completed", p_queued: 1 }));
  });
  it.each(["subscriber-null", "subscriber-object", "subscriber"] as const)("fails closed on malformed subscriber creation RPC: %s", async (fault) => {
    const { stored, finish, upserts } = setup(false, "ok", true, "ok", "none", "none", "ok", "valid", "valid", fault, "none", "ok", null, true);
    const result = await processUnifiedMessagingAutomations(now);
    expect(result.results).toMatchObject([{ status: "failed" }]);
    expect(upserts).not.toHaveBeenCalled();
    expect(stored).toHaveLength(0);
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "failed", p_requested: 0, p_queued: 0 }));
  });
  it("accepts a single-element positive claim response", async () => {
    const { finish, stored } = setup(false, "ok", true, "ok", "none", "none", "ok", "valid", "valid", "none", "none", "array-true");
    const result = await processUnifiedMessagingAutomations(now);
    expect(result).toMatchObject({ unconfirmedClaims: 0, results: [{ status: "completed", queued: 2 }] });
    expect(stored).toHaveLength(2);
    expect(finish).toHaveBeenCalledTimes(1);
  });
  it("accepts strictly increasing numeric and canonical string IDs, including an empty page", () => {
    expect(validateAutomationIdPage([{ id: 8 }, { id: "11" }], 7)).toBe(11);
    expect(validateAutomationIdPage([], 11)).toBe(11);
    expect(validateAutomationIdPage(Array.from({ length: 500 }, (_, i) => ({ id: i + 1 })), 0)).toBe(500);
  });
  it.each([
    [{ id: 7 }], [{ id: 9 }, { id: 9 }], [{ id: 10 }, { id: 9 }],
    [{ id: "invalid" }], [{ id: Number.MAX_SAFE_INTEGER + 1 }], [{ id: true }], [{ id: null }],
    Array.from({ length: 501 }, (_, i) => ({ id: i + 8 })),
  ].map(rows => ({ rows })))("rejects an invalid cursor page", ({ rows }) => {
    expect(() => validateAutomationIdPage(rows, 7)).toThrow();
  });
  it.each(["payment", "subscriber"] as const)("rejects a malformed %s page before accounting or rendering", async (fault) => {
    const { stored, finish, upserts } = setup(false, "ok", true, "ok", "none", fault === "payment" ? "fresh" : "none", "ok", "valid", "valid", fault);
    const result = await processUnifiedMessagingAutomations(now);
    expect(result.results).toMatchObject([{ status: "failed" }]);
    expect(finish).toHaveBeenCalledTimes(1);
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "failed", p_requested: 0, p_queued: 0, p_skipped: 0 }));
    expect(upserts).not.toHaveBeenCalled();
    expect(stored).toHaveLength(0);
    expect(state.rpc.mock.calls.some(([name]) => name === "powerhub_create_invoice_share_link")).toBe(false);
    expect(state.audit).not.toHaveBeenCalled();
  });
  it.each(["persisted-null", "persisted-object", "subscriber-null", "subscriber-object", "subscriber", "invoice-null", "invoice-object", "invoice-duplicate", "balance-wrong-subscriber", "balance-negative", "balance-zero"] as const)("rejects an incomplete or ambiguous payment dependency response: %s", async (fault) => {
    const { stored, finish, upserts } = setup(false, "ok", true, "ok", "none", "fresh", "ok", "valid", "valid", fault);
    const result = await processUnifiedMessagingAutomations(now);
    expect(result.results).toMatchObject([{ status: "failed" }]);
    expect(upserts).not.toHaveBeenCalled();
    expect(stored).toHaveLength(0);
    expect(finish).toHaveBeenCalledTimes(1);
    expect(state.audit).not.toHaveBeenCalled();
  });
  it.each(["missing-subscriber", "missing-invoice", "wrong-owner", "second-missing-invoice"] as const)("rejects unresolved fresh payment associations before rendering: %s", async (mode) => {
    const { stored, finish, upserts } = setup(false, "ok", true, "ok", "none", "fresh", "ok", "valid", mode);
    const result = await processUnifiedMessagingAutomations(now);
    expect(result.results).toMatchObject([{ status: "failed" }]);
    expect(state.rpc.mock.calls.some(([name]) => name === "powerhub_create_invoice_share_link")).toBe(false);
    expect(upserts).not.toHaveBeenCalled();
    expect(stored).toHaveLength(0);
    expect(finish).toHaveBeenCalledTimes(1);
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "failed", p_queued: 0, p_skipped: 0 }));
    expect(state.audit).not.toHaveBeenCalled();
  });
  it.each(["wrong-subscriber", "wrong-invoice"] as const)("rejects a later inconsistent overdue replay before creating an earlier fresh link: %s", async (mode) => {
    const { stored, finish, upserts } = setup(false, "ok", true, "ok", "none", "none", "ok", "valid", "valid", "none", mode);
    const original = JSON.stringify(stored);
    const result = await processUnifiedMessagingAutomations(now);
    expect(result.results).toMatchObject([{ status: "failed" }]);
    expect(state.rpc.mock.calls.some(([name]) => name === "powerhub_create_invoice_share_link" || name === "powerhub_public_base_url")).toBe(false);
    expect(upserts).not.toHaveBeenCalled();
    expect(JSON.stringify(stored)).toBe(original);
    expect(finish).toHaveBeenCalledTimes(1);
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "failed", p_requested: 2, p_queued: 0 }));
    expect(state.audit).not.toHaveBeenCalled();
  });
  it("preserves a valid overdue replay while creating only the fresh candidate", async () => {
    const { stored, finish, upserts } = setup(false, "ok", true, "ok", "none", "none", "ok", "valid", "valid", "none", "valid");
    const original = JSON.stringify(stored[0]);
    const result = await processUnifiedMessagingAutomations(now);
    expect(result.results).toMatchObject([{ status: "completed", requested: 2, queued: 1, skipped: 1 }]);
    expect(state.rpc.mock.calls.filter(([name]) => name === "powerhub_create_invoice_share_link")).toHaveLength(0);
    expect(upserts).toHaveBeenCalledTimes(1);
    expect(stored).toHaveLength(2);
    expect(JSON.stringify(stored[0])).toBe(original);
    expect(stored[1]).toMatchObject({ subscriber_id: 1, invoice_id: 41, event_type: "invoice_overdue" });
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "completed", p_queued: 1, p_skipped: 1 }));
  });
  it("resolves common link dependencies once per fresh payment page", async () => {
    const { stored, finish, upserts, terminalReads } = setup(false, "ok", true, "ok", "none", "fresh", "ok", "valid", "two-valid");
    const result = await processUnifiedMessagingAutomations(now);
    expect(result.results).toMatchObject([{ status: "completed", requested: 2, queued: 2, skipped: 0 }]);
    expect(state.rpc.mock.calls.filter(([name]) => name === "powerhub_public_base_url")).toHaveLength(1);
    expect(state.from.mock.calls.filter(([table]) => table === "site_portal_settings")).toHaveLength(1);
    expect(state.rpc.mock.calls.filter(([name]) => name === "powerhub_create_invoice_share_link")).toHaveLength(0);
    expect(upserts).toHaveBeenCalledTimes(1);
    expect(stored.map(row => row.invoice_id)).toEqual([41, 42]);
    expect(upserts.mock.calls[0][0].map((row: Record<string, unknown>) => row.link_token_hash)).toEqual([expect.stringMatching(/^[0-9a-f]{64}$/), expect.stringMatching(/^[0-9a-f]{64}$/)]);
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "completed", p_queued: 2 }));
    expect(finish).toHaveBeenCalledTimes(1);
    expect(new Set(stored.map(row => row.operation_key)).size).toBe(2);
    // Synthetic adapter counts only. The audit boundary is mocked separately;
    // these are not measured Cloudflare subrequests.
    expect({ terminalDbReads: terminalReads.length, rpcAttempts: state.rpc.mock.calls.length,
      auditBoundaryCalls: state.audit.mock.calls.length }).toEqual({ terminalDbReads: 10, rpcAttempts: 8, auditBoundaryCalls: 1 });
  });
  it("continues short payment pages until an explicit empty page", async () => {
    const { stored, finish, upserts, terminalReads } = setup(false, "ok", true, "ok", "none", "fresh", "ok", "valid", "short-pages");
    const result = await processUnifiedMessagingAutomations(now);
    expect(result.results).toMatchObject([{ status: "completed", requested: 2, queued: 2, skipped: 0 }]);
    expect(stored.map(row => row.payment_id)).toEqual([51, 52]);
    expect(upserts).toHaveBeenCalledTimes(2);
    expect(state.rpc.mock.calls.filter(([name]) => name === "powerhub_payment_completion_page_v2").map(([, args]) => args.p_after_payment_id)).toEqual([0, 51, 52]);
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "completed", p_queued: 2 }));
    expect(finish).toHaveBeenCalledTimes(1);
    expect(new Set(stored.map(row => row.operation_key)).size).toBe(2);
    expect({ terminalDbReads: terminalReads.length, rpcAttempts: state.rpc.mock.calls.length,
      auditBoundaryCalls: state.audit.mock.calls.length }).toEqual({ terminalDbReads: 16, rpcAttempts: 12, auditBoundaryCalls: 1 });
  });
  it("loads a shared invoice once while retaining two independent payment receipts", async () => {
    const { stored, finish, invoiceReadIds } = setup(false, "ok", true, "ok", "none", "fresh", "ok", "valid", "same-invoice");
    const result = await processUnifiedMessagingAutomations(now);
    expect(invoiceReadIds).toEqual([[41]]);
    expect(result.results).toMatchObject([{ status: "completed", requested: 2, queued: 2 }]);
    expect(stored.map(row => [row.payment_id, row.invoice_id])).toEqual([[51, 41], [52, 41]]);
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "completed", p_queued: 2 }));
  });
  it("preserves the valid unallocated payment path without an invoice link", async () => {
    const { stored, finish, upserts } = setup(false, "ok", true, "ok", "none", "fresh", "ok", "valid", "unallocated");
    const result = await processUnifiedMessagingAutomations(now);
    expect(result.results).toMatchObject([{ status: "completed", requested: 1, queued: 1, skipped: 0 }]);
    expect(state.rpc.mock.calls.some(([name]) => name === "powerhub_create_invoice_share_link")).toBe(false);
    expect(upserts).toHaveBeenCalledTimes(1);
    expect(stored[0]).toMatchObject({ invoice_id: null, subscriber_id: 1, link_token_hash: null });
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "completed", p_queued: 1 }));
  });
  it.each(["missing", "wrong-tenant", "wrong-id"] as const)("rejects an unconfirmed automation template scope: %s", async (mode) => {
    const { stored, finish, upserts, templateReadFilters } = setup(false, "ok", true, "ok", "none", "none", "ok", mode);
    const result = await processUnifiedMessagingAutomations(now);
    expect(templateReadFilters).toEqual([["id", 3], ["tenant_id", 20]]);
    expect(result.results).toMatchObject([{ automationId: 9, status: "failed" }]);
    expect(state.rpc.mock.calls.some(([name]) => name === "powerhub_claim_unified_automation_run_v2")).toBe(false);
    expect(finish).not.toHaveBeenCalled();
    expect(upserts).not.toHaveBeenCalled();
    expect(stored).toHaveLength(0);
    expect(state.audit).not.toHaveBeenCalled();
  });
  it.each(["committed-error", "committed-rejection"] as const)("reconciles a committed atomic link/queue page after %s", async (mode) => {
    const { stored, finish, upserts, committedLinks } = setup(false, "ok", true, "ok", "none", "fresh", mode);
    const result = await processUnifiedMessagingAutomations(now);
    expect(state.rpc.mock.calls.filter(([name]) => name === "powerhub_queue_automation_page_v2")).toHaveLength(1);
    expect(state.rpc.mock.calls.some(([name]) => name === "powerhub_create_invoice_share_link")).toBe(false);
    expect(result.results).toMatchObject([{ status: "completed", requested: 1, queued: 1 }]);
    expect(upserts).toHaveBeenCalledTimes(1);
    expect(committedLinks).toMatchObject([{ invoiceId: 41, hash: expect.stringMatching(/^[0-9a-f]{64}$/) }]);
    expect(stored[0]).toMatchObject({ invoice_id: 41, subscriber_id: 1 });
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "completed", p_queued: 1 }));
  });
  it.each(["missing", "revoked", "wrong-invoice", "read-error"] as const)("does not account for a rejected atomic page: %s", async (mode) => {
    const { finish, upserts, stored, committedLinks } = setup(false, "ok", true, "ok", "none", "fresh", mode);
    const result = await processUnifiedMessagingAutomations(now);
    expect(state.rpc.mock.calls.filter(([name]) => name === "powerhub_queue_automation_page_v2")).toHaveLength(1);
    expect(state.rpc.mock.calls.some(([name]) => name === "powerhub_create_invoice_share_link")).toBe(false);
    expect(result.results).toMatchObject([{ status: "failed" }]);
    expect(upserts).toHaveBeenCalledTimes(1);
    expect(stored).toHaveLength(0);
    expect(committedLinks).toHaveLength(0);
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "failed", p_queued: 0 }));
    expect(state.audit).not.toHaveBeenCalled();
  });
  it("does not create another invoice link or rewrite a historical payment message", async () => {
    const { stored, finish, upserts } = setup(false, "ok", true, "ok", "none", "historical");
    const original = JSON.stringify(stored);
    const result = await processUnifiedMessagingAutomations(now);
    expect(result.results).toMatchObject([{ status: "completed", requested: 1, queued: 0, skipped: 1 }]);
    expect(upserts).not.toHaveBeenCalled();
    expect(state.rpc.mock.calls.some(([name]) => name === "powerhub_create_invoice_share_link" || name === "powerhub_public_base_url")).toBe(false);
    expect(JSON.stringify(stored)).toBe(original);
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "completed", p_skipped: 1, p_queued: 0 }));
  });
  it.each(["malformed-subscriber", "malformed-invoice", "missing-invoice-identity"] as const)(
    "rejects malformed source associations before counting historical payments: %s", async (mode) => {
      const { stored, finish, upserts } = setup(false, "ok", true, "ok", "none", "historical", "ok", "valid", mode);
      const before = JSON.stringify(stored);
      const result = await processUnifiedMessagingAutomations(now);
      expect(result.results).toMatchObject([{ status: "failed" }]);
      expect(upserts).not.toHaveBeenCalled();
      expect(JSON.stringify(stored)).toBe(before);
      expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "failed", p_requested: 0, p_queued: 0 }));
    });
  it.each([undefined, null, 52])("rejects a historical payment message with unconfirmed identity %s", async (paymentId) => {
    const { stored, finish, upserts } = setup(false, "ok", true, "ok", "none", "historical");
    stored[0].payment_id = paymentId;
    const original = JSON.stringify(stored);
    const result = await processUnifiedMessagingAutomations(now);
    expect(result.results).toMatchObject([{ status: "failed" }]);
    expect(upserts).not.toHaveBeenCalled();
    expect(JSON.stringify(stored)).toBe(original);
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "failed", p_queued: 0 }));
  });
  it("does not mint an invoice link if the required portal lookup fails", async () => {
    const { finish, upserts } = setup(false, "ok", true, "ok", "none", "portal-error");
    const result = await processUnifiedMessagingAutomations(now);
    expect(result.results).toMatchObject([{ status: "failed" }]);
    expect(state.rpc.mock.calls.some(([name]) => name === "powerhub_create_invoice_share_link")).toBe(false);
    expect(upserts).not.toHaveBeenCalled();
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "failed", p_queued: 0 }));
  });
  it.each(["payment-null", "payment-object", "subscriber-null", "subscriber-object"] as const)(
    "does not finalize malformed source pages as empty success: %s", async (fault) => {
      const { stored, finish, upserts } = setup(false, "ok", true, "ok", "none",
        fault.startsWith("payment") ? "fresh" : "none", "ok", "valid", "valid", fault);
      const result = await processUnifiedMessagingAutomations(now);
      expect(result.results).toMatchObject([{ status: "failed" }]);
      expect(finish).toHaveBeenCalledTimes(1);
      expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "failed", p_requested: 0, p_queued: 0 }));
      expect(upserts).not.toHaveBeenCalled();
      expect(stored).toHaveLength(0);
      expect(state.audit).not.toHaveBeenCalled();
    }
  );
  it.each(["payment-empty", "subscriber-empty"] as const)(
    "accepts only an actual empty array as an empty successful page: %s", async (fault) => {
      const { stored, finish, upserts } = setup(false, "ok", true, "ok", "none",
        fault.startsWith("payment") ? "fresh" : "none", "ok", "valid", "valid", fault);
      const result = await processUnifiedMessagingAutomations(now);
      expect(result.results).toMatchObject([{ status: "completed", requested: 0, queued: 0 }]);
      expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "completed", p_requested: 0, p_queued: 0 }));
      expect(upserts).not.toHaveBeenCalled();
      expect(stored).toHaveLength(0);
    }
  );
  it.each(["invoice-null", "invoice-object"] as const)(
    "does not publish an assumed zero total when invoice data is malformed: %s", async (fault) => {
      const { stored, finish, upserts } = setup(false, "ok", true, "ok", "none",
        "none", "ok", "valid", "valid", fault);
      const result = await processUnifiedMessagingAutomations(now);
      expect(result.results).toMatchObject([{ status: "failed" }]);
      expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "failed", p_queued: 0 }));
      expect(upserts).not.toHaveBeenCalled();
      expect(stored).toHaveLength(0);
      expect(state.audit).not.toHaveBeenCalled();
    }
  );
  it.each(["automation-null", "automation-object"] as const)(
    "rejects malformed automation discovery before claiming a run: %s", async (fault) => {
      const { finish, upserts } = setup(false, "ok", true, "ok", "none",
        "none", "ok", "valid", "valid", fault);
      await expect(processUnifiedMessagingAutomations(now)).rejects.toThrow();
      expect(state.rpc.mock.calls.some(([name]) => name === "powerhub_claim_unified_automation_run_v2")).toBe(false);
      expect(finish).not.toHaveBeenCalled();
      expect(upserts).not.toHaveBeenCalled();
    }
  );
  it("creates one invoice link for a fresh payment after resolving read-only dependencies", async () => {
    const { stored, finish, upserts } = setup(false, "ok", true, "ok", "none", "fresh");
    const result = await processUnifiedMessagingAutomations(now);
    expect(result.results).toMatchObject([{ status: "completed", requested: 1, queued: 1 }]);
    expect(state.rpc.mock.calls.filter(([name]) => name === "powerhub_create_invoice_share_link")).toHaveLength(0);
    expect(upserts).toHaveBeenCalledTimes(1);
    expect(stored[0]).toMatchObject({ invoice_id: 41, subscriber_id: 1, event_type: "payment_received", link_token_hash: expect.stringMatching(/^[0-9a-f]{64}$/) });
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "completed", p_queued: 1 }));
  });
  it("reuses a valid existing message without another write for its operation", async () => {
    const { stored, finish, upserts } = setup(false, "ok", true, "ok", "valid");
    const result = await processUnifiedMessagingAutomations(now);
    expect(stored).toHaveLength(2);
    expect(upserts).toHaveBeenCalledTimes(1);
    expect(upserts.mock.calls[0][0]).toHaveLength(1);
    expect(upserts.mock.calls[0][0][0].subscriber_id).toBe(2);
    expect(result.results).toMatchObject([{ status: "completed", requested: 2, queued: 2 }]);
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "completed", p_queued: 2 }));
  });
  it.each(["wrong-subscriber", "duplicate", "missing-occurrence", "unfenced"] as const)("rejects inconsistent existing message identity: %s", async (mode) => {
    const { finish, upserts } = setup(false, "ok", true, "ok", mode);
    const result = await processUnifiedMessagingAutomations(now);
    expect(result.results).toMatchObject([{ status: "failed" }]);
    expect(upserts).not.toHaveBeenCalled();
    expect(finish).toHaveBeenCalledTimes(1);
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "failed", p_queued: 0 }));
    expect(state.audit).not.toHaveBeenCalled();
  });
  it.each(["wrong-post-write", "unfenced-post-write"] as const)("rejects ambiguous post-write proof: %s", async (mode) => {
    const { finish, upserts } = setup(false, "ok", true, "ok", mode);
    const result = await processUnifiedMessagingAutomations(now);
    expect(result.results).toMatchObject([{ status: "failed" }]);
    expect(upserts).toHaveBeenCalledTimes(1);
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "failed", p_queued: 0 }));
    expect(state.audit).not.toHaveBeenCalled();
  });
  it.each(["committed-error", "committed-rejection"] as const)("reconciles a committed queue write after %s", async (mode) => {
    const { stored, finish } = setup(false, "ok", true, mode);
    const result = await processUnifiedMessagingAutomations(now);
    expect(stored).toHaveLength(2);
    expect(result.results).toMatchObject([{ status: "completed", requested: 2, queued: 2 }]);
    expect(finish).toHaveBeenCalledTimes(1);
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "completed", p_queued: 2 }));
    expect(state.audit).toHaveBeenCalledTimes(1);
  });
  it("does not report a queue write complete without durable rows", async () => {
    const { stored, finish } = setup(false, "ok", true, "not-committed");
    const result = await processUnifiedMessagingAutomations(now);
    expect(stored).toHaveLength(0);
    expect(result.results).toMatchObject([{ status: "failed" }]);
    expect(finish).toHaveBeenCalledTimes(1);
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "failed", p_queued: 0 }));
    expect(state.audit).not.toHaveBeenCalled();
  });
  it("does not finalize a partially confirmed queue batch as completed", async () => {
    const { stored, finish } = setup(true);
    const result = await processUnifiedMessagingAutomations(now);
    expect(stored).toHaveLength(2);
    expect(result.results).toMatchObject([{ automationId: 9, status: "failed" }]);
    expect(finish).toHaveBeenCalledTimes(1);
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "failed", p_requested: 2, p_queued: 0 }));
    expect(state.audit).not.toHaveBeenCalled();
  });
  it.each([false, true])("keeps completed queue outcomes when audit rejection is %s", async (rejectAudit) => {
    const { stored, finish } = setup();
    if (rejectAudit) state.audit.mockRejectedValueOnce(new Error("audit response unavailable"));
    else state.audit.mockResolvedValueOnce(undefined);
    const log = vi.spyOn(console, "error").mockImplementation(() => {});
    try {
      const result = await processUnifiedMessagingAutomations(now);
      expect(stored).toHaveLength(2);
      expect(result).toMatchObject({ automations: 1, unconfirmedAudits: rejectAudit ? 1 : 0,
        results: [{ automationId: 9, status: "completed", requested: 2, queued: 2, failed: 0, skipped: 0,
          auditState: rejectAudit ? "unconfirmed" : "recorded" }] });
      expect(finish).toHaveBeenCalledTimes(1);
      expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "completed", p_queued: 2 }));
      expect(state.audit).toHaveBeenCalledTimes(1);
    } finally { log.mockRestore(); }
  });
  it.each(["committed-error", "committed-rejection"] as const)("reconciles a durable completion after %s without a second terminal write", async (mode) => {
    const { finish, readFilters, stored, terminalReads } = setup(false, mode);
    const result = await processUnifiedMessagingAutomations(now);
    expect(result).toMatchObject({ unconfirmedFinalizations: 0, results: [{ status: "completed", requested: 2, queued: 2 }] });
    expect(stored).toHaveLength(2);
    expect(finish).toHaveBeenCalledTimes(1);
    expect(terminalReads.filter(table => table === "powerhub_message_automation_runs")).toHaveLength(1);
    expect(readFilters).toEqual([["tenant_id", 20], ["site_id", 30], ["automation_id", 9], ["occurrence_key", expect.any(String)]]);
    expect(state.audit).toHaveBeenCalledTimes(1);
  });
  it.each(["processing", "mismatch", "read-error", "missing-row", "future-lease", "missing-lease", "invalid-lease", "invalid-finished"] as const)("reports unresolved finalization for %s without reclassification or audit", async (mode) => {
    const { finish } = setup(false, mode);
    const result = await processUnifiedMessagingAutomations(now);
    expect(result).toMatchObject({ unconfirmedFinalizations: 1, results: [{ status: "unconfirmed" }] });
    expect(finish).toHaveBeenCalledTimes(1);
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "completed" }));
    expect(state.audit).not.toHaveBeenCalled();
  });
  it("reconciles skipped finalization without recording a failure", async () => {
    const { finish, stored } = setup(false, "committed-error", false);
    const result = await processUnifiedMessagingAutomations(now);
    expect(result).toMatchObject({ unconfirmedFinalizations: 0, results: [{ status: "skipped" }] });
    expect(stored).toHaveLength(0);
    expect(finish).toHaveBeenCalledTimes(1);
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "skipped" }));
    expect(state.audit).not.toHaveBeenCalled();
  });
  it("reports an unconfirmed failed terminal write without retrying it", async () => {
    const { finish } = setup(true, "read-error");
    const result = await processUnifiedMessagingAutomations(now);
    expect(result).toMatchObject({ unconfirmedFinalizations: 1, results: [{ status: "unconfirmed" }] });
    expect(finish).toHaveBeenCalledTimes(1);
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "failed" }));
    expect(state.audit).not.toHaveBeenCalled();
  });
  it("retains the production failure when its durable failed outcome is reconciled", async () => {
    const { finish } = setup(true, "committed-error");
    const result = await processUnifiedMessagingAutomations(now);
    expect(result).toMatchObject({ unconfirmedFinalizations: 0, results: [{ status: "failed" }] });
    expect(finish).toHaveBeenCalledTimes(1);
    expect(finish).toHaveBeenCalledWith(expect.objectContaining({ p_status: "failed" }));
    expect(state.audit).not.toHaveBeenCalled();
  });
});
