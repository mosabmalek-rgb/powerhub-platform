import { TRPCError } from "@trpc/server";
import { z } from "zod";
import { hasExactCentPrecision } from "./decimal-money";
import { protectedProcedure, router } from "./_core/trpc";
import { requireSupabaseSiteRole } from "./powerhub-supabase";
import { retryRolledBackRpc } from "./rolled-back-rpc-retry";
import { supabaseAdmin } from "./supabase-admin";

const siteId = z.number().int().positive();
const accessFor = (userId: number, site: number) =>
  requireSupabaseSiteRole(userId, site, ["owner", "manager", "accountant"], "collectPayments");

const ACCOUNT_PAGE_SIZE = 100;

// PostgREST can cap an otherwise successful response. A truncated list of
// account/site links must never make an account appear unrestricted.
async function readAccountPages<T>(
  read: (from: number, to: number) => PromiseLike<{
    data: T[] | null; count: number | null; error: unknown;
  }>,
  identity: (row: T) => string,
  message: string,
): Promise<T[]> {
  const rows: T[] = [];
  const identities = new Set<string>();
  let total: number | undefined;
  for (;;) {
    const { data, count, error } = await read(rows.length, rows.length + ACCOUNT_PAGE_SIZE - 1);
    if (error || !Array.isArray(data) || count === null || !Number.isSafeInteger(count)
      || count < 0 || (total !== undefined && total !== count)
      || rows.length + data.length > count || data.length > ACCOUNT_PAGE_SIZE
      || (data.length === 0 && rows.length < count)) {
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message });
    }
    total = count;
    for (const row of data) {
      const key = identity(row);
      if (identities.has(key)) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message });
      identities.add(key);
      rows.push(row);
    }
    if (rows.length === total) return rows;
  }
}

// The onboarding form keeps its existing explicit branch-link policy.
// Quick receipts also allow active, unlinked company-wide accounts.
export async function listSecurityDepositReceiveAccounts(
  tenantId: number, branchId: number, allowUnlinked: boolean,
) {
  const admin = supabaseAdmin();
  const accountRows = await readAccountPages(
    (from, to) => admin.from("company_accounts").select("id,name,account_type", { count: "exact" })
      .eq("tenant_id", tenantId).eq("is_active", true).order("id").range(from, to),
    row => String(row.id), "تعذر تحميل الحسابات المستقبلة للتأمين.",
  );
  const linked = new Set<number>();
  const local = new Set<number>();
  for (let offset = 0; offset < accountRows.length; offset += ACCOUNT_PAGE_SIZE) {
    const ids = accountRows.slice(offset, offset + ACCOUNT_PAGE_SIZE).map(row => Number(row.id));
    const links = await readAccountPages(
      (from, to) => admin.from("company_account_sites").select("account_id,site_id", { count: "exact" })
        .eq("tenant_id", tenantId).in("account_id", ids)
        .order("account_id").order("site_id").range(from, to),
      row => `${row.account_id}:${row.site_id}`, "تعذر تأكيد نطاق الحسابات المستقبلة للتأمين.",
    );
    for (const link of links) {
      linked.add(Number(link.account_id));
      if (Number(link.site_id) === branchId) local.add(Number(link.account_id));
    }
  }
  return accountRows.filter(row => local.has(Number(row.id)) || (allowUnlinked && !linked.has(Number(row.id))))
    .map(row => ({ id: Number(row.id), name: String(row.name), accountType: String(row.account_type) }));
}

export const quickSecurityDepositsRouter = router({
  accounts: protectedProcedure.input(z.object({ siteId })).query(async ({ ctx, input }) => {
    const { tenantId } = await accessFor(ctx.user.id, input.siteId);
    return (await listSecurityDepositReceiveAccounts(tenantId, input.siteId, true))
      .map(({ id, name, accountType }) => ({ id, name, cash: accountType === "cash" }));
  }),
  receive: protectedProcedure.input(z.object({
    siteId, subscriberId: z.number().int().positive(), companyAccountId: z.number().int().positive(),
    amount: z.number().positive().max(100000000).refine(hasExactCentPrecision, "مبلغ التأمين يجب ألا يتجاوز منزلتين عشريتين."),
    paymentMethod: z.enum(["cash", "jawwal_pay", "palpay", "bank_of_palestine", "wallet", "bank_transfer", "card"]),
    referenceNo: z.string().trim().max(120).optional(), clientOperationId: z.string().uuid(),
    expectedAuthUserId: z.string().uuid().optional(),
  })).mutation(async ({ ctx, input }) => {
    // Older clients omit the binding, but a bound request can never be
    // reassigned to the account that acquired a later browser token.
    if (input.expectedAuthUserId !== undefined && input.expectedAuthUserId !== ctx.user.openId)
      throw new TRPCError({ code: "CONFLICT", message: "هذه المحاولة مرتبطة بالحساب الذي بدأها. تحقّق من الجلسة قبل إعادة المحاولة." });
    const { tenantId } = await accessFor(ctx.user.id, input.siteId);
    // PostgreSQL canonicalizes UUID case, but records the receipt number as
    // case-sensitive text in the same operation fingerprint. Keep both stable.
    const operationId = input.clientOperationId.toLowerCase();
    const paymentNo = "DEP-" + operationId;
    // Retry the same financial request on the same database client. A
    // runtime binding change during the backoff must not retarget the receipt.
    const admin = supabaseAdmin();
    const { data, error } = await retryRolledBackRpc(operationId, () => admin.rpc("powerhub_record_security_deposit_receipt", {
      p_tenant_id: tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id,
      p_subscriber_id: input.subscriberId, p_payment_no: paymentNo, p_amount: input.amount,
      p_company_account_id: input.companyAccountId, p_payment_method: input.paymentMethod,
      p_reference_no: input.referenceNo || null, p_client_operation_id: operationId,
    }));
    if (!error && Array.isArray(data) && data.length === 1) {
      const row = data[0];
      const id = Number(row?.payment_id);
      if ((typeof row?.payment_id === "number" || (typeof row?.payment_id === "string" && /^[1-9][0-9]*$/.test(row.payment_id))) && Number.isSafeInteger(id) && id > 0 && typeof row?.replayed === "boolean") {
        return { paymentId: id, paymentNo, replayed: row.replayed };
      }
    }
    const reason = String(error?.message ?? "");
    if (/SUBSCRIBER_OUT_OF_SCOPE|COMPANY_ACCOUNT_(NOT_FOUND|OUT_OF_SCOPE)/.test(reason))
      throw new TRPCError({ code: "NOT_FOUND", message: "المشترك أو الحساب غير متاح ضمن الفرع." });
    if (reason.includes("COMPANY_ACCOUNT_TYPE_MISMATCH"))
      throw new TRPCError({ code: "BAD_REQUEST", message: "طريقة القبض لا تطابق نوع الحساب." });
    if (reason.includes("FINANCIAL_PERIOD_LOCKED"))
      throw new TRPCError({ code: "FORBIDDEN", message: "الفترة المالية مقفلة." });
    if (reason.includes("SECURITY_DEPOSIT_OPERATION_CONFLICT"))
      throw new TRPCError({ code: "CONFLICT", message: "معرّف التأمين مستخدم مع بيانات مختلفة؛ راجع سجل التأمين قبل إعادة المحاولة." });
    throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "لم يتأكد تسجيل التأمين. أعد محاولة العملية نفسها دون تغيير بياناتها." });
  }),
});
