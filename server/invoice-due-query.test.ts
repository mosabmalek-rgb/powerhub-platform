import { describe, expect, it, vi } from "vitest";
import { queryDueInvoiceSmsRows } from "./invoice-due-query";
import { inspectInvoiceScheduleCandidate } from "./invoice-schedule-inspector-candidate";

const at = new Date("2026-12-31T19:00:00.000Z");
function reader(data: unknown, error: unknown = null) {
  const calls: unknown[][] = [];
  const q: any = { then: (resolve: any, reject: any) => Promise.resolve({ data, error }).then(resolve, reject) };
  for (const operation of ["select", "eq", "or", "order", "limit"]) {
    q[operation] = (...args: unknown[]) => { calls.push([operation, ...args]); return q; };
  }
  const from = vi.fn((table: string) => { calls.push(["from", table]); return q; });
  return { admin: { from } as unknown as Parameters<typeof queryDueInvoiceSmsRows>[0], calls, from };
}

describe("ordinary invoice due query shared with unmounted read-only candidate", () => {
  it("uses exactly one bounded ordered invoice SELECT for existing and candidate paths", async () => {
    const raw = [{ id: 27, tenant_id: 4 }, { id: 29, tenant_id: 4 }];
    const a = reader(raw), b = reader(raw);
    expect(await queryDueInvoiceSmsRows(a.admin, at)).toEqual({ data: raw, error: null });
    const estimate = await inspectInvoiceScheduleCandidate(b.admin, at, 13);
    expect(estimate).toMatchObject({
      state: "prepared", readAttempts: 1,
      plannedCount: 1, projectedDeferredObserved: 1,
      projectedContinuation: "fresh_scan_required", executionAuthorized: false,
      actualMessageAttempts: 0, databaseWriteAdapterCalls: 0, providerAdapterCalls: 0,
      cloudflareSubrequestBoundVerified: false, automaticRetryAuthorized: false,
    });
    const expected = [
      ["from", "notification_messages"], ["select", "id, tenant_id"], ["eq", "channel", "sms"],
      ["eq", "event_type", "invoice_issued"], ["eq", "status", "pending"],
      ["or", "scheduled_at.is.null,scheduled_at.lte.2026-12-31T19:00:00.000Z"],
      ["order", "scheduled_at", { ascending: true }], ["order", "created_at", { ascending: true }],
      ["order", "id", { ascending: true }], ["limit", 200],
    ];
    expect(estimate).not.toHaveProperty("selected");
    expect(a.calls).toEqual(expected);
    expect(b.calls).toEqual(expected);
    expect(a.from).toHaveBeenCalledOnce();
    expect(b.from).toHaveBeenCalledOnce();
  });

  it("rejects invalid budget or time before reading", async () => {
    const f = reader([]);
    await expect(inspectInvoiceScheduleCandidate(f.admin, at, 41)).rejects.toThrow("INVOICE_BUDGET_RANGE");
    await expect(inspectInvoiceScheduleCandidate(f.admin, new Date(NaN))).rejects.toThrow();
    expect(f.from).not.toHaveBeenCalled();
  });

  it("does not plan malformed, duplicated, errored or absent pages", async () => {
    for (const f of [reader([], { message: "fixture error" }), reader(null),
      reader([{ id: 1, tenant_id: 2 }, { id: 1, tenant_id: 2 }]),
      reader([{ id: 1, tenant_id: "2\n" }])]) {
      await expect(inspectInvoiceScheduleCandidate(f.admin, at)).resolves.toMatchObject({
        state: "read_unconfirmed", readAttempts: 1, observed: null, plannedCount: null,
        projectedDeferredObserved: null, automaticRetryAuthorized: false, executionAuthorized: false,
      });
      expect(f.from).toHaveBeenCalledOnce();
    }
  });
  it("reports a transport rejection as unconfirmed without a second read", async () => {
    const f = reader([]);
    f.from.mockImplementationOnce(() => { throw new Error("fixture transport"); });
    await expect(inspectInvoiceScheduleCandidate(f.admin, at)).resolves.toMatchObject({
      state: "read_unconfirmed", readAttempts: 1, observed: null,
      automaticRetryAuthorized: false, executionAuthorized: false,
    });
    expect(f.from).toHaveBeenCalledOnce();
  });
});
