import type { supabaseAdmin } from "./supabase-admin";

type Reader = Pick<ReturnType<typeof supabaseAdmin>, "from">;

// One existing ordinary due-page SELECT. No reclaim, claim, audit, provider,
// or cursor behavior belongs to this read helper.
export async function queryDueInvoiceSmsRows(admin: Reader, now: Date) {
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
