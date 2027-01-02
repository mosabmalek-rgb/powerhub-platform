import { INVOICE_APPLICATION_CALL_BUDGET } from "./invoice-scheduler-budget-candidate";
import { CBA_RETENTION_MAX_RPCS } from "./subscriber-retention-candidate";

// Synthetic design verification only: no callback, route, credentials,
// worker, provider, actual execution, or message identifiers.
const schedules = {
  notification_cycle: ["invoice_dispatch", "unified_automation", "unified_dispatch", "fuel_alerts", "maintenance_alerts"],
  subscriber_retention: ["subscriber_retention"],
  image_retention: ["image_retention"],
} as const;
type Job = keyof typeof schedules;
type Phase = (typeof schedules)[Job][number];
const outcomes = ["completed", "completed_with_deferred", "completed_with_possible_backlog", "completed_with_unresolved"] as const;
type Outcome = typeof outcomes[number];
type Summary = { phase: Phase; outcome: Outcome; budget: number; reservedCalls: number; observedCalls: number };
type State = "mock-phase-pending" | "mock-pass-complete" | "mock-pass-complete-with-deferral" | "mock-reconciliation-required";
const sourceBound = (phase: Phase) => phase === "invoice_dispatch"
  ? { kind: "application-estimate" as const, ceiling: INVOICE_APPLICATION_CALL_BUDGET }
  : phase === "subscriber_retention"
    ? { kind: "rpc-invocation-estimate" as const, ceiling: CBA_RETENTION_MAX_RPCS }
    : { kind: "not-derived" as const, ceiling: null };
const count = (x: unknown): x is number => typeof x === "number" && Number.isSafeInteger(x) && x >= 0;

export function inspectMockExternalScheduleCustody(job: unknown, raw: unknown) {
  if (typeof job !== "string" || !Object.prototype.hasOwnProperty.call(schedules, job)) {
    throw new Error("EXTERNAL_SCHEDULE_JOB_UNVERIFIED");
  }
  const expected = schedules[job as Job] as readonly Phase[];
  const accepted: Summary[] = [];
  const finish = (state: State, reason: "receipt-unverified" | "capacity-unverified" | "outcome-unconfirmed" | null = null) => ({
    scope: "synthetic-only" as const, job, state, reason, accepted,
    pendingPhases: expected.slice(accepted.length),
    nextPhasePlanningOnly: state === "mock-phase-pending" ? expected[accepted.length] : null,
    knownDeferredPhases: accepted.filter(x => x.outcome === "completed_with_deferred").map(x => x.phase),
    possibleBacklogPhases: accepted.filter(x => x.outcome === "completed_with_possible_backlog").map(x => x.phase),
    sourceBudgetEstimates: expected.map(phase => ({ phase, ...sourceBound(phase) })),
    platformSubrequestBoundVerified: false as const,
    semanticWorkerSafetyAccepted: false as const, physicalWorkerGatePassed: false as const,
    automaticRetryAuthorized: false as const, continuationAuthorized: false as const,
    activationAuthorized: false as const, executionAuthorized: false as const, releaseAuthorized: false as const,
  });
  if (!Array.isArray(raw) || raw.length > expected.length) {
    return finish("mock-reconciliation-required", "receipt-unverified");
  }
  for (const [i, receipt] of raw.entries()) {
    if (!receipt || typeof receipt !== "object" || Array.isArray(receipt) ||
        Object.keys(receipt).sort().join(",") !== "budget,mock,observedCalls,outcome,phase,reservedCalls" ||
        receipt.mock !== true || receipt.phase !== expected[i] || !outcomes.includes(receipt.outcome)) {
      return finish("mock-reconciliation-required", "receipt-unverified");
    }
    const { phase, outcome, budget, reservedCalls, observedCalls } = receipt as Summary;
    const bound = sourceBound(phase);
    if (!count(budget) || budget === 0 || !count(reservedCalls) || !count(observedCalls) ||
        observedCalls > reservedCalls || reservedCalls > budget ||
        (bound.ceiling !== null && budget > bound.ceiling)) {
      return finish("mock-reconciliation-required", "capacity-unverified");
    }
    accepted.push({ phase, outcome, budget, reservedCalls, observedCalls });
    if (outcome === "completed_with_unresolved") {
      return finish("mock-reconciliation-required", i + 1 === raw.length ? "outcome-unconfirmed" : "receipt-unverified");
    }
  }
  if (accepted.length < expected.length) return finish("mock-phase-pending");
  return finish(accepted.some(x => x.outcome !== "completed") ? "mock-pass-complete-with-deferral" : "mock-pass-complete");
}
