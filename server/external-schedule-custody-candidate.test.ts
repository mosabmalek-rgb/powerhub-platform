import { describe, it, expect } from "vitest";
import { inspectMockExternalScheduleCustody as inspect } from "./external-schedule-custody-candidate";

const phases = ["invoice_dispatch", "unified_automation", "unified_dispatch", "fuel_alerts", "maintenance_alerts"];
const receipt = (phase: string, outcome = "completed", budget = 10, reservedCalls = 8, observedCalls = 6) =>
  ({ phase, outcome, budget, reservedCalls, observedCalls, mock: true });
const deny = {
  automaticRetryAuthorized: false, continuationAuthorized: false, activationAuthorized: false,
  executionAuthorized: false, releaseAuthorized: false, platformSubrequestBoundVerified: false,
  semanticWorkerSafetyAccepted: false, physicalWorkerGatePassed: false,
};

describe("synthetic external-scheduler phase custody", () => {
  it("tracks a pending planning phase and separate schedule families", () => {
    expect(inspect("notification_cycle", [])).toMatchObject({ ...deny, state: "mock-phase-pending", accepted: [], pendingPhases: phases, nextPhasePlanningOnly: phases[0] });
    expect(inspect("notification_cycle", [receipt(phases[0])])).toMatchObject({ ...deny, pendingPhases: phases.slice(1), nextPhasePlanningOnly: phases[1] });
    expect(inspect("subscriber_retention", [])).toMatchObject({ pendingPhases: ["subscriber_retention"], sourceBudgetEstimates: [{ phase: "subscriber_retention", kind: "rpc-invocation-estimate", ceiling: 17 }] });
    expect(inspect("image_retention", [])).toMatchObject({ pendingPhases: ["image_retention"], sourceBudgetEstimates: [{ phase: "image_retention", kind: "not-derived", ceiling: null }] });
  });

  it("simulates all notification phases without claiming capacity for unknown families", () => {
    const out = inspect("notification_cycle", phases.map(phase => receipt(phase)));
    expect(out).toMatchObject({ ...deny, state: "mock-pass-complete", scope: "synthetic-only", pendingPhases: [], nextPhasePlanningOnly: null });
    expect(out.sourceBudgetEstimates).toEqual([{ phase: phases[0], kind: "application-estimate", ceiling: 40 },
      ...phases.slice(1).map(phase => ({ phase, kind: "not-derived", ceiling: null }))]);
  });

  it("preserves known deferred versus possible backlog without retry", () => {
    const out = inspect("notification_cycle", [receipt(phases[0], "completed_with_deferred"),
      receipt(phases[1], "completed_with_possible_backlog"), ...phases.slice(2).map(p => receipt(p))]);
    expect(out).toMatchObject({ ...deny, state: "mock-pass-complete-with-deferral", knownDeferredPhases: [phases[0]], possibleBacklogPhases: [phases[1]], pendingPhases: [], nextPhasePlanningOnly: null });
    expect(inspect("notification_cycle", [receipt(phases[0], "completed_with_deferred")])).toMatchObject({ ...deny, nextPhasePlanningOnly: phases[1], knownDeferredPhases: [phases[0]] });
  });

  it("halts on unconfirmed phase and rejects later receipts", () => {
    const prefix = [receipt(phases[0]), receipt(phases[1], "completed_with_unresolved")];
    expect(inspect("notification_cycle", prefix)).toMatchObject({ ...deny, state: "mock-reconciliation-required", reason: "outcome-unconfirmed", pendingPhases: phases.slice(2), nextPhasePlanningOnly: null });
    const later = inspect("notification_cycle", [...prefix, receipt(phases[2])]);
    expect(later).toMatchObject({ ...deny, state: "mock-reconciliation-required", reason: "receipt-unverified", nextPhasePlanningOnly: null });
    expect(later.accepted).toHaveLength(2);
  });

  it("rejects missing middle, duplicate, reordered, cross-family and extra-field receipts", () => {
    for (const raw of [[receipt(phases[1])], [receipt(phases[0]), receipt(phases[2])],
      [receipt(phases[0]), receipt(phases[0])], [receipt("subscriber_retention")],
      [{ ...receipt(phases[0]), notificationId: "must-not-echo" }], [{ ...receipt(phases[0]), mock: false }],
      [{ ...receipt(phases[0]), outcome: "unknown" }], null]) {
      const out = inspect("notification_cycle", raw);
      expect(out).toMatchObject({ ...deny, state: "mock-reconciliation-required", reason: "receipt-unverified", nextPhasePlanningOnly: null });
      expect(JSON.stringify(out)).not.toContain("must-not-echo");
    }
    expect(() => inspect("__proto__", [])).toThrow("EXTERNAL_SCHEDULE_JOB_UNVERIFIED");
  });

  it("fails closed on malformed or excess budgets, without inventing an unknown real bound", () => {
    for (const r of [receipt(phases[0], "completed", 41, 8, 6), receipt(phases[0], "completed", 10, 11, 6),
      receipt(phases[0], "completed", 10, 8, 9), receipt(phases[0], "completed", 0, 0, 0),
      { ...receipt(phases[0]), observedCalls: "6" }, { ...receipt(phases[0]), reservedCalls: NaN }]) {
      expect(inspect("notification_cycle", [r])).toMatchObject({ ...deny, state: "mock-reconciliation-required", reason: "capacity-unverified", nextPhasePlanningOnly: null });
    }
    expect(inspect("subscriber_retention", [receipt("subscriber_retention", "completed", 18, 17, 17)])).toMatchObject({ reason: "capacity-unverified", nextPhasePlanningOnly: null });
    expect(inspect("image_retention", [receipt("image_retention", "completed", 50, 40, 8)])).toMatchObject({ ...deny, state: "mock-pass-complete", sourceBudgetEstimates: [{ phase: "image_retention", kind: "not-derived", ceiling: null }] });
  });
});
