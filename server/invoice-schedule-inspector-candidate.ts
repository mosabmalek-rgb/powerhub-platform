import type { supabaseAdmin } from "./supabase-admin";
import { queryDueInvoiceSmsRows } from "./invoice-due-query";
import {
  INVOICE_APPLICATION_CALL_BUDGET, planInvoiceSchedulerBudgetCandidate,
} from "./invoice-scheduler-budget-candidate";

// Unmounted read-only candidate for a future separately approved external
// phase. The returned estimate is not admission or a provider/platform limit.
export async function inspectInvoiceScheduleCandidate(
  admin: Pick<ReturnType<typeof supabaseAdmin>, "from">,
  now: Date,
  totalBudget = INVOICE_APPLICATION_CALL_BUDGET,
) {
  planInvoiceSchedulerBudgetCandidate([], totalBudget);
  const observedAt = now.toISOString(); // reject invalid time before any read
  const base = {
    phase: "invoice_due_discovery" as const, observedAt,
    readAttempts: 1 as const, actualMessageAttempts: 0 as const,
    databaseWriteAdapterCalls: 0 as const, providerAdapterCalls: 0 as const,
    activationAuthorized: false as const, executionAuthorized: false as const, releaseAuthorized: false as const,
    cloudflareSubrequestBoundVerified: false as const, automaticRetryAuthorized: false as const,
  };
  const unconfirmed = () => ({
    ...base, state: "read_unconfirmed" as const,
    observed: null, plannedCount: null, projectedDeferredObserved: null,
    projectedContinuation: null, scanLimitReached: null,
    reservedCalls: null, remainingApplicationCalls: null,
  });
  try {
    const { data, error } = await queryDueInvoiceSmsRows(admin, new Date(observedAt));
    if (error !== null) return unconfirmed();
    const estimate = planInvoiceSchedulerBudgetCandidate(data, totalBudget);
    // Never export actionable message IDs or a delivery cursor.
    return {
      ...base, state: "prepared" as const,
      observed: estimate.observed, plannedCount: estimate.selected.length,
      projectedDeferredObserved: estimate.deferredObserved,
      projectedContinuation: estimate.continuation,
      scanLimitReached: estimate.scanLimitReached,
      reservedCalls: estimate.reservedCalls, remainingApplicationCalls: estimate.remainingApplicationCalls,
    };
  } catch {
    // No second read, cursor, or false empty-page claim on uncertainty.
    return unconfirmed();
  }
}
