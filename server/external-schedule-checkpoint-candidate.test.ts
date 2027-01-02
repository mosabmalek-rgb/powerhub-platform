import { describe, expect, it } from "vitest";
import { closeSync, existsSync, fsyncSync, mkdtempSync, openSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { INVOICE_APPLICATION_CALL_BUDGET, planInvoiceSchedulerBudgetCandidate } from "./invoice-scheduler-budget-candidate";
import { inspectMockExternalScheduleCustody } from "./external-schedule-custody-candidate";

// A deliberately fixture-only durable checkpoint exercise. No application,
// scheduler, network, DB, provider, credentials, or real workflow is invoked.
// Files contain only generated synthetic IDs and outcomes. Actual local writes
// are synthetic effects, not application-adapter / platform request counts.
const synthetic = Array.from({ length: 7 }, (_, i) => ({ id: i + 1, tenant_id: 1 }));
type MockReceipt = {
  phase: "invoice_dispatch"; mock: true;
  outcome: "completed" | "completed_with_deferred";
  budget: number; reservedCalls: number; observedCalls: number;
};

function writeExclusive(root: string, name: string, value: unknown) {
  // An existing or partially written reservation is never overwritten.
  const fd = openSync(join(root, name), "wx", 0o600);
  try {
    writeFileSync(fd, JSON.stringify(value));
    fsyncSync(fd);
  } finally { closeSync(fd); }
  const dir = openSync(root, "r");
  try { fsyncSync(dir); } finally { closeSync(dir); }
}

function withIsolatedFixture(run: (root: string) => void) {
  const root = mkdtempSync(join(tmpdir(), "cba-synthetic-checkpoint-"));
  try { run(root); } finally { rmSync(root, { recursive: true, force: true }); }
}

function readCheckpoint(root: string, name: string) {
  return JSON.parse(readFileSync(join(root, name), "utf8"));
}

// The fixture's disk is reopened after every simulated wake. No next pass is
// automatic. A reservation without a complete, valid receipt is unresolved,
// even when some synthetic units are durable.
function inspectPrior(root: string, pass: 1 | 2) {
  if (!existsSync(join(root, "reserve-" + pass))) return existsSync(join(root, "complete-" + pass)) ? "reconciliation_required" : "absent";
  if (!existsSync(join(root, "complete-" + pass))) return "reconciliation_required";
  try {
    const reserved = readCheckpoint(root, "reserve-" + pass);
    const done = readCheckpoint(root, "complete-" + pass);
    if (reserved.pass !== pass || done.pass !== pass ||
        !Array.isArray(reserved.selected) || !Array.isArray(done.effectIds) ||
        JSON.stringify(done.effectIds) !== JSON.stringify(reserved.selected) ||
        done.receipt.reservedCalls !== reserved.reservedCalls ||
        done.receipt.observedCalls !== done.effectIds.length ||
        done.receipt.outcome !== (reserved.deferredObserved ? "completed_with_deferred" : "completed") ||
        !done.effectIds.every((id: number) => synthetic.some(row => row.id === id) &&
          readCheckpoint(root, "unit-" + id).pass === pass)) return "reconciliation_required";
    const custody = inspectMockExternalScheduleCustody("notification_cycle", [done.receipt]);
    return custody.state === "mock-phase-pending" ? "complete" : "reconciliation_required";
  } catch { return "reconciliation_required"; }
}

// Positive local synthetic execution only: each chosen unit is an exclusive
// test file. No worker is called. No claim/budget estimate is derived from
// filesystem I/O; observedCalls counts these synthetic unit effects only.
function simulateBoundedWake(root: string, pass: 1 | 2, stopAfterFirst = false) {
  if (inspectPrior(root, pass) !== "absent" ||
      (pass === 2 && inspectPrior(root, 1) !== "complete")) return "reconciliation_required";
  const pending = synthetic.filter(row => !existsSync(join(root, "unit-" + row.id)));
  const plan = planInvoiceSchedulerBudgetCandidate(pending);
  const selected = plan.selected.map(row => row.id);
  writeExclusive(root, "reserve-" + pass, { pass, selected,
    reservedCalls: plan.reservedCalls, deferredObserved: plan.deferredObserved });
  const effectIds: number[] = [];
  for (const id of selected) {
    writeExclusive(root, "unit-" + id, { pass, id, syntheticOnly: true });
    effectIds.push(id);
    if (stopAfterFirst) return "interrupted";
  }
  const receipt: MockReceipt = {
    phase: "invoice_dispatch", mock: true, budget: INVOICE_APPLICATION_CALL_BUDGET,
    reservedCalls: plan.reservedCalls, observedCalls: effectIds.length,
    outcome: plan.deferredObserved ? "completed_with_deferred" : "completed",
  };
  writeExclusive(root, "complete-" + pass, { pass, effectIds, receipt });
  return "complete";
}

describe("durable synthetic bounded-scheduler phase checkpoint (non-authorizing)", () => {
  it("persists exact bounded progress, deferral and a new scan, without repeating synthetic effects", () =>
    withIsolatedFixture(root => {
      expect(simulateBoundedWake(root, 1)).toBe("complete");
      expect(inspectPrior(root, 1)).toBe("complete");
      const first = readCheckpoint(root, "reserve-1");
      expect(first).toEqual({ pass: 1, selected: [1,2,3,4], reservedCalls: 37, deferredObserved: 3 });
      expect(inspectMockExternalScheduleCustody("notification_cycle", [readCheckpoint(root, "complete-1").receipt])).toMatchObject({
        state: "mock-phase-pending", knownDeferredPhases: ["invoice_dispatch"],
        continuationAuthorized: false, automaticRetryAuthorized: false,
        platformSubrequestBoundVerified: false, executionAuthorized: false, releaseAuthorized: false,
      });
      // Explicitly modeled later wake, not autonomous continuation.
      expect(simulateBoundedWake(root, 2)).toBe("complete");
      expect(inspectPrior(root, 2)).toBe("complete");
      expect(readCheckpoint(root, "reserve-2")).toEqual({ pass: 2, selected: [5,6,7], reservedCalls: 29, deferredObserved: 0 });
      expect(readdirSync(root).filter(x => x.startsWith("unit-")).sort()).toEqual(synthetic.map(x => "unit-" + x.id));
      const unchanged = readdirSync(root).sort();
      expect(simulateBoundedWake(root, 1)).toBe("reconciliation_required");
      expect(simulateBoundedWake(root, 2)).toBe("reconciliation_required");
      expect(readdirSync(root).sort()).toEqual(unchanged);
    }));

  it("retains a partial durable effect after interrupted reservation and prohibits retry or later wake", () =>
    withIsolatedFixture(root => {
      expect(simulateBoundedWake(root, 1, true)).toBe("interrupted");
      expect(inspectPrior(root, 1)).toBe("reconciliation_required");
      const unchanged = readdirSync(root).sort();
      expect(unchanged).toEqual(["reserve-1", "unit-1"]);
      expect(simulateBoundedWake(root, 1)).toBe("reconciliation_required");
      expect(simulateBoundedWake(root, 2)).toBe("reconciliation_required");
      expect(readCheckpoint(root, "unit-1")).toEqual({ pass: 1, id: 1, syntheticOnly: true });
      expect(readdirSync(root).sort()).toEqual(unchanged);
    }));

  it("fails closed on incomplete durable receipts rather than overwriting them", () =>
    withIsolatedFixture(root => {
      // A reservation is durable, but publication of the completion failed.
      expect(simulateBoundedWake(root, 1, true)).toBe("interrupted");
      writeExclusive(root, "complete-1", { pass: 1, effectIds: [1], receipt: {} });
      expect(inspectPrior(root, 1)).toBe("reconciliation_required");
      expect(simulateBoundedWake(root, 2)).toBe("reconciliation_required");
      expect(readdirSync(root).sort()).toEqual(["complete-1", "reserve-1", "unit-1"]);
    }));
});
