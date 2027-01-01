// Opt-in offline local Deno portability; no Edge handler, live client or actor.
import { queryDueInvoiceSmsRows, type InvoiceDueReader } from "../server/invoice-due-query.ts";
import { inspectInvoiceScheduleCandidate } from "../server/invoice-schedule-inspector-candidate.ts";
import { planInvoiceSchedulerBudgetCandidate } from "../server/invoice-scheduler-budget-candidate.ts";

function assert(value: unknown, message: string): asserts value {
  if (!value) throw new Error(message);
}
assert(Deno.version.deno === "2.9.9", "unreviewed Deno version");
const denied = await Promise.all([
  Deno.permissions.query({ name: "net" }), Deno.permissions.query({ name: "read" }),
  Deno.permissions.query({ name: "write" }), Deno.permissions.query({ name: "env" }),
  Deno.permissions.query({ name: "run" }), Deno.permissions.query({ name: "ffi" }),
  Deno.permissions.query({ name: "sys" }),
]);
assert(denied.every(permission => permission.state === "denied"), "resource permission not denied");

type Filter = ReturnType<ReturnType<InvoiceDueReader["from"]>["select"]>;
function reader(data: unknown, error: { code?: string | null; message?: string | null } | null = null) {
  const calls: unknown[][] = [];
  const filter: Filter = {
    eq(column, value) { calls.push(["eq", column, value]); return filter; },
    or(filters) { calls.push(["or", filters]); return filter; },
    order(column, options) { calls.push(["order", column, options]); return filter; },
    limit(count) { calls.push(["limit", count]); return Promise.resolve({ data, error }); },
  };
  const admin: InvoiceDueReader = {
    from(table) {
      calls.push(["from", table]);
      return { select(columns) { calls.push(["select", columns]); return filter; } };
    },
  };
  return { admin, calls };
}
const at = new Date("2026-12-31T19:00:00.000Z");
const expected = [
  ["from", "notification_messages"], ["select", "id, tenant_id"], ["eq", "channel", "sms"],
  ["eq", "event_type", "invoice_issued"], ["eq", "status", "pending"],
  ["or", "scheduled_at.is.null,scheduled_at.lte.2026-12-31T19:00:00.000Z"],
  ["order", "scheduled_at", { ascending: true }], ["order", "created_at", { ascending: true }],
  ["order", "id", { ascending: true }], ["limit", 200],
];
const raw = [{ id: 1, tenant_id: 2 }, { id: 3, tenant_id: 2 }, { id: 4, tenant_id: 3 }];
const ordinary = reader(raw);
const candidate = reader(raw);
const ordinaryPage = await queryDueInvoiceSmsRows(ordinary.admin, at);
assert(ordinaryPage.data === raw && ordinaryPage.error === null, "ordinary read shape drift");
const inspected = await inspectInvoiceScheduleCandidate(candidate.admin, at, 21);
assert(JSON.stringify(ordinary.calls) === JSON.stringify(expected) &&
       JSON.stringify(candidate.calls) === JSON.stringify(expected), "query shape drift");
assert(inspected.state === "prepared" && inspected.observed === 3 && inspected.plannedCount === 2 &&
       inspected.projectedDeferredObserved === 1 && inspected.reservedCalls === 21 &&
       inspected.databaseWriteAdapterCalls === 0 && inspected.providerAdapterCalls === 0 &&
       inspected.actualMessageAttempts === 0 && !("selected" in inspected) &&
       !inspected.executionAuthorized && !inspected.activationAuthorized &&
       !inspected.releaseAuthorized, "portable preparation contract drift");
assert(planInvoiceSchedulerBudgetCandidate(raw, 21).selected.length === 2, "portable budget drift");
const unavailable = reader(null, { code: "synthetic_read_error" });
const result = await inspectInvoiceScheduleCandidate(unavailable.admin, at);
assert(result.state === "read_unconfirmed" && result.observed === null &&
       result.reservedCalls === null && !result.executionAuthorized, "uncertain read claimed zero");
const empty = await inspectInvoiceScheduleCandidate(reader([]).admin, at);
assert(empty.state === "prepared" && empty.observed === 0 && empty.plannedCount === 0 &&
       empty.reservedCalls === 3 && !empty.executionAuthorized, "zero vs unknown drift");
console.log("PR359_CBA_INVOICE_PREPARER_DENO_PORTABILITY_PASS deno=2.9.9 local_graph=true runtime_permissions_denied=true query_shape_unchanged=true budget_derived=true zero_unknown_distinct=true edge_invoked=false live_actor_verified=false provider_attempts=0 execution_authorized=false activation_authorized=false release_authorized=false");
