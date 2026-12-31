// Source-level application adapter estimates for a future bounded invoice
// schedule phase only. Do not interpret as a verified platform subrequest
// budget, provider authorization, or a cursor for resending work.
export const INVOICE_DISCOVERY_CALL_RESERVE = 3;
export const INVOICE_TENANT_AUDIT_CALL_RESERVE = 2;
export const INVOICE_UNIT_CALL_RESERVE = 8;
export const INVOICE_APPLICATION_CALL_BUDGET = 40;
export const INVOICE_DUE_SCAN_LIMIT = 200;

type Due = { id: number; tenantId: number };
function exactId(value: unknown): number | null {
  if (typeof value !== "number" &&
      !(typeof value === "string" && value === value.trim() && /^[1-9][0-9]*$/.test(value))) return null;
  const id = Number(value);
  return Number.isSafeInteger(id) && id > 0 ? id : null;
}

export function planInvoiceSchedulerBudgetCandidate(
  raw: unknown, totalBudget = INVOICE_APPLICATION_CALL_BUDGET,
) {
  if (!Number.isSafeInteger(totalBudget) ||
      totalBudget < INVOICE_DISCOVERY_CALL_RESERVE ||
      totalBudget > INVOICE_APPLICATION_CALL_BUDGET) {
    throw new RangeError("INVOICE_BUDGET_RANGE");
  }
  if (!Array.isArray(raw) || raw.length > INVOICE_DUE_SCAN_LIMIT) {
    throw new Error("INVOICE_DUE_PAGE_UNVERIFIED");
  }
  const rows: Due[] = [];
  const ids = new Set<number>();
  for (const row of raw) {
    if (!row || typeof row !== "object" || Array.isArray(row)) {
      throw new Error("INVOICE_DUE_PAGE_UNVERIFIED");
    }
    const id = exactId(row.id), tenantId = exactId(row.tenant_id);
    if (id === null || tenantId === null || ids.has(id)) {
      throw new Error("INVOICE_DUE_PAGE_UNVERIFIED");
    }
    ids.add(id);
    rows.push({ id, tenantId });
  }

  const selected: Due[] = [];
  const tenants = new Set<number>();
  let reservedCalls = INVOICE_DISCOVERY_CALL_RESERVE;
  for (const row of rows) {
    const cost = INVOICE_UNIT_CALL_RESERVE +
      (tenants.has(row.tenantId) ? 0 : INVOICE_TENANT_AUDIT_CALL_RESERVE);
    if (reservedCalls + cost > totalBudget) break;
    reservedCalls += cost;
    tenants.add(row.tenantId);
    selected.push(row);
  }
  const deferredObserved = rows.length - selected.length;
  return {
    selected, observed: rows.length, deferredObserved,
    scanLimitReached: rows.length === INVOICE_DUE_SCAN_LIMIT,
    reservedCalls, remainingApplicationCalls: totalBudget - reservedCalls,
    continuation: deferredObserved > 0 ? "fresh_scan_required" as const
      : rows.length === INVOICE_DUE_SCAN_LIMIT ? "fresh_scan_may_be_required" as const
      : "no_observed_deferral" as const,
    executionAuthorized: false as const,
    cloudflareSubrequestBoundVerified: false as const,
  };
}
