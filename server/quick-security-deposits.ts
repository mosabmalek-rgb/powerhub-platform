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

export const quickSecurityDepositsRouter = router({
  accounts: protectedProcedure.input(z.object({ siteId })).query(async ({ ctx, input }) => {
    const { tenantId } = await accessFor(ctx.user.id, input.siteId);
    const admin = supabaseAdmin();
    const { data, error } = await admin.from("company_accounts").select("id,name,account_type")
      .eq("tenant_id", tenantId).eq("is_active", true).order("id");
    if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل الحسابات المستقبلة للتأمين." });
    if (!data?.length) return [];
    const links = await admin.from("company_account_sites").select("account_id,site_id")
      .eq("tenant_id", tenantId).in("account_id", data.map(row => Number(row.id)));
    if (links.error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تأكيد نطاق الحسابات المستقبلة للتأمين." });
    const linked = new Set((links.data ?? []).map(row => Number(row.account_id)));
    const local = new Set((links.data ?? []).filter(row => Number(row.site_id) === input.siteId).map(row => Number(row.account_id)));
    return data.filter(row => !linked.has(Number(row.id)) || local.has(Number(row.id)))
      .map(row => ({ id: Number(row.id), name: String(row.name), cash: row.account_type === "cash" }));
  }),
  receive: protectedProcedure.input(z.object({
    siteId, subscriberId: z.number().int().positive(), companyAccountId: z.number().int().positive(),
    amount: z.number().positive().max(100000000).refine(hasExactCentPrecision, "مبلغ التأمين يجب ألا يتجاوز منزلتين عشريتين."),
    paymentMethod: z.enum(["cash", "jawwal_pay", "palpay", "bank_of_palestine", "wallet", "bank_transfer", "card"]),
    referenceNo: z.string().trim().max(120).optional(), clientOperationId: z.string().uuid(),
  })).mutation(async ({ ctx, input }) => {
    const { tenantId } = await accessFor(ctx.user.id, input.siteId);
    const paymentNo = "DEP-" + input.clientOperationId;
    const { data, error } = await retryRolledBackRpc(input.clientOperationId, () => supabaseAdmin().rpc("powerhub_record_security_deposit_receipt", {
      p_tenant_id: tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id,
      p_subscriber_id: input.subscriberId, p_payment_no: paymentNo, p_amount: input.amount,
      p_company_account_id: input.companyAccountId, p_payment_method: input.paymentMethod,
      p_reference_no: input.referenceNo || null, p_client_operation_id: input.clientOperationId,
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
