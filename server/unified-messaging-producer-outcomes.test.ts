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

const now = new Date("2026-12-07T08:00:00.000Z");

function setup(partialReadback = false) {
  const stored: Array<Record<string, unknown>> = [];
  const finish = vi.fn();
  state.rpc.mockImplementation(async (name: string, args: unknown) => {
    if (name === "powerhub_reclaim_stale_sms_notifications") return { data: 0, error: null };
    if (name === "powerhub_claim_unified_automation_run") return { data: true, error: null };
    if (name === "powerhub_finish_unified_automation_run") { finish(args); return { data: null, error: null }; }
    throw new Error("Unexpected RPC " + name);
  });
  state.from.mockImplementation((table: string) => {
    const query: any = {
      select() { return query; }, eq() { return query; }, is() { return query; },
      gt() { return query; }, in() { return query; }, order() { return query; }, limit() { return query; },
      upsert(rows: Array<Record<string, unknown>>) {
        stored.push(...rows.map((row, i) => ({ ...row, id: i + 101 })));
        query.writing = true;
        return query;
      },
      maybeSingle: async () => ({
        data: table === "users" ? { id: 7 } : table === "powerhub_message_templates"
          ? { id: 3, body: "Hello {{subscriber_name}}", channel: "sms", is_active: true } : null,
        error: null,
      }),
      then(resolve: (value: unknown) => unknown) {
        let data: unknown[] = [];
        if (table === "powerhub_message_automations") data = [{ id: 9, tenant_id: 20, site_id: 30, template_id: 3,
          event_type: "service_alert", send_type: "automatic", schedule_type: "none", created_at: "2026-12-01T00:00:00Z" }];
        if (table === "subscribers") data = [{ id: 1, full_name: "One", subscriber_no: "SUB-1", phone: "+970599000001" },
          { id: 2, full_name: "Two", subscriber_no: "SUB-2", phone: "+970599000002" }];
        if (table === "notification_messages") data = query.writing ? stored : partialReadback ? stored.slice(0, 1) : stored;
        return Promise.resolve({ data, error: null }).then(resolve);
      },
    };
    return query;
  });
  return { stored, finish };
}

describe("automation producer persistence and audit outcomes", () => {
  beforeEach(() => { state.rpc.mockReset(); state.from.mockReset(); state.audit.mockReset(); });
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
});
