import { describe, expect, it } from "vitest";
import { planInvoiceSchedulerBudgetCandidate as plan } from "./invoice-scheduler-budget-candidate";

const due = (tenantIds: number[]) => tenantIds.map((tenant_id, i) => ({ id: i + 1, tenant_id }));

describe("invoice schedule candidate application-call estimate (not a worker)", () => {
  it("reserves discovery, whole units, and tenant audit before selecting", () => {
    const r = plan(due(Array(200).fill(1)));
    expect(r).toMatchObject({
      selected: [1, 2, 3, 4].map(id => ({ id, tenantId: 1 })),
      reservedCalls: 37, remainingApplicationCalls: 3, observed: 200,
      deferredObserved: 196, scanLimitReached: true, continuation: "fresh_scan_required",
      executionAuthorized: false, cloudflareSubrequestBoundVerified: false,
    });
    const d = plan(due(Array.from({ length: 200 }, (_, i) => i + 1)));
    expect(d.selected.map(x => x.id)).toEqual([1, 2, 3]);
    expect(d.reservedCalls).toBe(33);
    expect(d.deferredObserved).toBe(197);
  });

  it("preserves observed due order without skipping an unaffordable row", () => {
    const r = plan([{ id: 17, tenant_id: 1 }, { id: 4, tenant_id: 2 },
      { id: 20, tenant_id: 1 }, { id: 8, tenant_id: 2 }, { id: 5, tenant_id: 1 }]);
    expect(r.selected.map(x => x.id)).toEqual([17, 4, 20, 8]);
    expect(r.reservedCalls).toBe(39);
    expect(r.deferredObserved).toBe(1);
    const partial = plan(due([1, 2, 1]), 22);
    expect(partial.selected.map(x => x.id)).toEqual([1]);
    expect(partial.deferredObserved).toBe(2);
    expect(partial.continuation).toBe("fresh_scan_required");
  });

  it("does not admit a unit without complete estimated cost", () => {
    expect(plan(due([1]), 12)).toMatchObject({ selected: [], reservedCalls: 3, deferredObserved: 1 });
    expect(plan(due([1]), 13)).toMatchObject({
      selected: [{ id: 1, tenantId: 1 }], reservedCalls: 13, remainingApplicationCalls: 0,
    });
    expect(plan([])).toMatchObject({
      reservedCalls: 3, deferredObserved: 0, scanLimitReached: false,
      continuation: "no_observed_deferral",
    });
  });

  it("accepts exact safe numeric identifiers and rejects incomplete observed pages", () => {
    expect(plan([{ id: "9", tenant_id: "2" }]).selected).toEqual([{ id: 9, tenantId: 2 }]);
    for (const raw of [
      null, {}, [...due([1]), { id: 1, tenant_id: 2 }], due(Array(201).fill(1)),
      [...due([1, 1, 1, 1]), { id: " 5", tenant_id: 1 }],
      [{ id: "5\n", tenant_id: 1 }],
      [{ id: "9007199254740992", tenant_id: 1 }], [{ id: 1 }], [{ id: 0, tenant_id: 1 }],
    ]) expect(() => plan(raw)).toThrow("INVOICE_DUE_PAGE_UNVERIFIED");
    for (const budget of [2, 41, 3.5, NaN, Infinity]) {
      expect(() => plan([], budget)).toThrow("INVOICE_BUDGET_RANGE");
    }
  });
});
