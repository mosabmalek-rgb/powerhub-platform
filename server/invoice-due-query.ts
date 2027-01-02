// Portable structural read-only subset shared by the existing Node reader
// and unmounted preparation inspector. It grants no connection or authority.
type InvoiceDuePage = {
  data: unknown;
  error: { code?: string | null; message?: string | null } | null | undefined;
};
interface InvoiceDueFilters {
  eq(column: "channel" | "event_type" | "status", value: string): InvoiceDueFilters;
  or(filters: string): InvoiceDueFilters;
  order(column: "scheduled_at" | "created_at" | "id", options: { ascending: true }): InvoiceDueFilters;
  limit(count: number): PromiseLike<InvoiceDuePage>;
}
export interface InvoiceDueReader {
  from(table: "notification_messages"): {
    select(columns: "id, tenant_id"): InvoiceDueFilters;
  };
}

// One existing ordinary due-page SELECT. No reclaim, claim, audit, provider,
// or cursor behavior belongs to this read helper.
export async function queryDueInvoiceSmsRows(admin: InvoiceDueReader, now: Date) {
  const at = now.toISOString();
  return await admin.from("notification_messages")
    .select("id, tenant_id")
    .eq("channel", "sms")
    .eq("event_type", "invoice_issued")
    .eq("status", "pending")
    .or(`scheduled_at.is.null,scheduled_at.lte.${at}`)
    .order("scheduled_at", { ascending: true })
    .order("created_at", { ascending: true })
    .order("id", { ascending: true })
    .limit(200);
}
