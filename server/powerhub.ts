import { listSecurityDepositReceiveAccounts, quickSecurityDepositsRouter } from "./quick-security-deposits";
import crypto from "node:crypto";
import { TRPCError } from "@trpc/server";
import { retryRolledBackRpc } from "./rolled-back-rpc-retry";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { z } from "zod";
import { supabaseAdmin } from "./supabase-admin";
import { createNewStaffProfile, compensateUnassignedStaffAuth, StaffAuthRecoveryRequired, assertStaffAssignmentRpcAvailable } from "./staff-auth-provisioning";
import { measureB5Stage } from "./b5-request-trace";
import { measureSlowStage, withAbortSignalIfSupported, withTimeout } from "./performance-telemetry";
import { publicProcedure, protectedProcedure, router } from "./_core/trpc";
import { calculateCompanyAccountBalance } from "./company-account-utils";
import { confirmedSubscriberResult, confirmedPaymentResult, confirmedDepositRefundResult, calculateInvoiceAmounts, generateInvoiceShareToken, hashInvoiceShareToken, nextInvoiceNo } from "./powerhub-utils";
import { buildFinancialOverview } from "./financial-overview-utils";
import { buildDashboardPeriodMetrics } from "./dashboard-period-metrics";
import { normalizeSettlementLedgerSnapshot } from "./financial-settlement-snapshot";
import { aggregateAuthorizedFinancialPositions, InvalidFinancialSnapshot, type SiteFinancialSnapshot } from "./financial-multi-site-position";
import { financialTrendMonths } from "./financial-trend-months";
import { reviewFinancialPayrollMonth, InvalidPayrollReview } from "./financial-payroll-review";
import { summarizeAccrualComponents, summarizeInvoiceServiceCycleCoverage, isIssuedFinancialInvoiceStatus, InvalidAccrualComponents } from "./financial-accrual-components";
import { buildDashboardFinancialKpi, type DashboardFinancialKpiMetric } from "./dashboard-financial-kpi";
import { buildFinancialCloseReadiness } from "./financial-close-readiness";
import { financialCloseReadinessScope } from "./financial-d9-scope";
import { isBoundGLDocumentAudit, validateGLMonthlyComparison } from "./financial-gl-comparison";
import { validateGLTrend } from "./financial-gl-trend";
import { isSupplierCorrectionReplayBusy, supplierCorrectionReplayBusyNotice } from "../shared/supplier-correction-replay";
import { validDepositCorrectionEvidence, type DepositCorrectionEvidence } from "./financial-deposit-correction-evidence";
import { buildDashboardKpiRevisions, DASHBOARD_KPI_REVISION_ENTITIES } from "./dashboard-kpi-revisions";
import { invoiceDeliveryPolicyFromSetting, isInvoiceDeliveryChannelEnabled, resolveInvoiceNotificationChannels } from "./notification-channels";
import { defaultInvoiceMessageTemplates, renderInvoiceMessageTemplate } from "./invoice-message-template";
import { decimalAmountToMinorUnits, formatPolicyAwareMessageAmount, hasExactCentPrecision, minorUnitsToAmountString } from "./decimal-money";
import { probeMessagingConnection } from "./messaging-connection";
import { defaultPaymentReceiptSmsTemplate, renderPaymentReceiptMessage, renderPaymentReceiptTemplate, paymentReceiptTemplateParameters } from "./payment-receipt-message";
import { normalizeInternationalPhone, phoneSearchVariants } from "../shared/phone";
import { countUnconfirmedNeedsReviewPersistence, processNotificationById, processNotificationQueueForTenant, processScopedFailedInvoiceSmsRetries } from "./notification-worker";
import { storageGet, storageGetSignedUrl, storagePut, storagePutPrivate, storageRemove } from "./storage";
import { FINANCIAL_OPENING_MIME_EXTENSIONS, InvalidFinancialOpeningDocument, openingDocumentDetails, openingDocumentHashMatches, parseOpeningDocumentBase64, type FinancialOpeningMime } from "./financial-opening-evidence";
import { encryptTenantCredential, hashWebhookVerifyToken } from "./tenant-crypto";
import { isActivePlatformAdmin } from "./platform-admin";
import { activeTenantMembershipOrFilter } from "./tenant-membership-expiry";
import { approveAndIssueMobileReadingRuntime, executeApproveAndIssueMobileReading } from "./powerhub-mobile-approve-runtime";
import { rolesWith, powerCapabilityLabels, type PowerCapability, type PowerRole } from "../shared/powerhub-rbac";
import { delegableCapabilitiesForOwner, permissionsAreDelegable } from "../shared/staff-permission-selection";
import { COOKIE_NAME } from "../shared/const";
import { powerhubUnifiedMessagingRouter } from "./powerhub-unified-messaging";
import { powerhubInventoryRouter } from "./powerhub-inventory-router";
import { powerhubMaintenanceRouter } from "./powerhub-maintenance-router";
import { powerhubOfflineNumberingRouter } from "./powerhub-offline-numbering";
import { getSupabaseDashboardSummary, getSupabaseFinancialOverview, readSupabaseReportPages, listSupabaseReportInvoices, listSupabaseReportPayments, listSupabaseReportExpenses, listSupabaseReportSubscribers, getSupabaseOwnerSubscriberQuota, getSupabaseSite, listSupabaseAccessibleSites, getSupabaseSubscriberAccountStatement, getSupabaseSecurityDepositOverview, listSupabaseSubscriberAccountStatementHistoryPage, listSupabaseSubscriberDirectoryPage, listSupabaseCompanyAccounts, listSupabaseCompanyAccountHistoryPage, requireSupabaseAccessibleSiteIds, listSupabaseExpensePage, listSupabaseExpenses, listSupabaseGenerators, listSupabaseInvoicePage, listSupabaseInvoices, listSupabasePaymentPage, listSupabasePayments, listSupabaseReadingPage, listSupabaseReadings, listSupabaseSubscribers, listSupabaseTariffs, listSupabaseTariffPriceHistory, recordSupabaseQuotaAlert, recordSupabaseSubscriberQuotaAlert, requireSupabaseAllBranchesRole, requireSupabaseSiteAnyCapability, requireSupabaseSiteCapabilities, requireSupabaseSiteRole, resolveSupabaseSiteAccess, resolveSupabaseSiteCapabilityAccess, writeSupabaseAudit } from "./powerhub-supabase";

const createRoles = rolesWith("issueInvoices");

function isMissingDashboardAggregateRpc(error: { code?: string; message?: string } | null | undefined, functionName: string) {
  if (!error) return false;
  return error.code === "PGRST202"
    || error.code === "42883"
    || (String(error.message ?? "").includes(functionName) && /could not find|schema cache|does not exist/i.test(error.message ?? ""));
}
type SupabaseRpcFailure = { code?: string; message?: string } | null | undefined;

function isDefinitivePostgresRpcFailure(error: SupabaseRpcFailure): boolean {
  const code = typeof error?.code === "string" ? error.code : "";
  const ambiguousSqlStateClasses = new Set(["08", "40", "57", "58", "XX"]);
  return /^[0-9A-Z]{5}$/.test(code) &&
    !ambiguousSqlStateClasses.has(code.slice(0, 2)) &&
    code !== "40003";
}

async function cleanupReceiptAfterDefinitiveRpcFailure(
  receiptImageKey: string | undefined,
  error: SupabaseRpcFailure,
  operation: string,
): Promise<void> {
  if (!receiptImageKey) return;
  if (!isDefinitivePostgresRpcFailure(error)) {
    console.warn(`[PowerHub] ${operation} outcome is indeterminate; retaining uploaded receipt for safe replay/reconciliation`, {
      errorCode: error?.code ?? "unknown",
    });
    return;
  }
  try {
    await storageRemove(receiptImageKey);
  } catch (cleanupError) {
    console.error(`[PowerHub] ${operation} receipt cleanup failed after definitive SQL rejection`, cleanupError);
  }
}

async function requirePaymentDocumentationFeature(tenantId: number) {
  const { data, error } = await supabaseAdmin().rpc("powerhub_payment_documentation_access", { p_tenant_id: tenantId });
  if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من إتاحة توثيق الدفع الإلكتروني." });
  if (!data?.[0]?.allowed) throw new TRPCError({ code: "FORBIDDEN", message: "ميزة توثيق الدفع الإلكتروني غير مفعلة لهذا الاشتراك." });
  return data[0] as { allowed: boolean; policy: string; package_code: string | null; entitlement_enabled: boolean };
}

const hasAtMostTwoDecimalPlaces = (value: number) => Number.isFinite(value) && Math.abs(value * 100 - Math.round(value * 100)) < 1e-7;

const paymentDocumentationDateKeySchema = z.string().regex(/^\d{4}-\d{2}-\d{2}$/, "التاريخ يجب أن يكون بصيغة سنة-شهر-يوم.")
  .refine((value) => {
    const date = new Date(`${value}T00:00:00.000Z`);
    return Number.isFinite(date.getTime()) && date.toISOString().slice(0, 10) === value;
  }, "التاريخ المحدد غير صالح.");

function paymentDocumentationGazaDateKey(value = new Date()) {
  const parts = new Intl.DateTimeFormat("en-CA", { timeZone: "Asia/Gaza", year: "numeric", month: "2-digit", day: "2-digit" }).formatToParts(value);
  const get = (type: string) => parts.find((part) => part.type === type)?.value ?? "00";
  return `${get("year")}-${get("month")}-${get("day")}`;
}

function paymentDocumentationGazaDateBoundary(dateKey: string): Date {
  const [year, month, day] = dateKey.split("-").map(Number);
  const wallClock = Date.UTC(year, month - 1, day);
  const formatter = new Intl.DateTimeFormat("en-CA", {
    timeZone: "Asia/Gaza", year: "numeric", month: "2-digit", day: "2-digit",
    hour: "2-digit", minute: "2-digit", second: "2-digit", hourCycle: "h23",
  });
  let candidate = wallClock;
  for (let attempt = 0; attempt < 4; attempt += 1) {
    const parts = formatter.formatToParts(new Date(candidate));
    const get = (kind: string) => Number(parts.find((part) => part.type === kind)?.value ?? 0);
    const represented = Date.UTC(get("year"), get("month") - 1, get("day"), get("hour"), get("minute"), get("second"));
    const delta = represented - candidate;
    if (delta === 0) break;
    candidate = wallClock - delta;
  }
  return new Date(candidate);
}

function paymentDocumentationNextDateKey(dateKey: string): string {
  const [year, month, day] = dateKey.split("-").map(Number);
  const next = new Date(Date.UTC(year, month - 1, day + 1));
  return `${next.getUTCFullYear()}-${String(next.getUTCMonth() + 1).padStart(2, "0")}-${String(next.getUTCDate()).padStart(2, "0")}`;
}

export function isPendingInvoiceSmsDue(scheduledAt: string | Date | null, now = new Date()) {
  if (scheduledAt === null) return true;
  const timestamp = scheduledAt instanceof Date ? scheduledAt.getTime() : Date.parse(scheduledAt);
  return Number.isFinite(timestamp) && timestamp <= now.getTime();
}

export const bulkInvoiceSendAuditActions = ["send_deferred_invoice_notifications", "send_invoice_sms_batch"] as const;
export const quickActionCapabilityById = {
  add_subscriber: "manageSubscribers",
  record_reading: "recordReadings",
  create_invoice: "issueInvoices",
  collect_payment: "collectPayments",
  record_expense: "manageExpenses",
  send_notification: "manageMessaging",
  unassigned_field_subscribers: "manageTeam",
  move_field_subscriber: "manageTeam",
} as const satisfies Record<string, PowerCapability>;
export const quickActionIds = Object.keys(quickActionCapabilityById) as Array<keyof typeof quickActionCapabilityById>;
const quickActionIdSchema = z.enum(["add_subscriber", "record_reading", "create_invoice", "collect_payment", "record_expense", "send_notification", "unassigned_field_subscribers", "move_field_subscriber"]);
function sessionCookie(req: { headers?: { cookie?: string } }) { return (req.headers?.cookie ?? "").split(";").map((part) => part.trim()).find((part) => part.startsWith(`${COOKIE_NAME}=`))?.slice(COOKIE_NAME.length + 1) ?? ""; }
const recordRoles = rolesWith("collectPayments");
const readingRoles = rolesWith("recordReadings");
export const ownerSubaccountRoles = ["manager", "accountant", "collector", "technician", "viewer"] as const;
export type OwnerSubaccountRole = typeof ownerSubaccountRoles[number];
export type SubscriptionPlan = "basic" | "advanced" | "professional" | "business" | "vip";
export const defaultOwnerSubaccountLimits: Record<SubscriptionPlan, number> = { basic: 2, advanced: 2, professional: 3, business: 3, vip: 4 };
export const defaultOwnerSubscriberLimits: Record<SubscriptionPlan, number> = { basic: 150, advanced: 300, professional: 500, business: 750, vip: 900 };
export const defaultBranchLimits: Record<SubscriptionPlan, number> = { basic: 1, advanced: 1, professional: 1, business: 1, vip: 2 };

export function allowedOwnerSubaccountRoles(setting?: { isEnabled: boolean; value: unknown } | null): OwnerSubaccountRole[] {
  if (!setting) return [...ownerSubaccountRoles];
  if (!setting.isEnabled) return [];
  const values = setting.value && typeof setting.value === "object" && !Array.isArray(setting.value)
    ? (setting.value as Record<string, unknown>).allowedRoles
    : undefined;
  if (!Array.isArray(values)) return [...ownerSubaccountRoles];
  return ownerSubaccountRoles.filter((role) => values.includes(role));
}

export function ownerSubaccountLimitForPlan(plan: SubscriptionPlan, setting?: { value: unknown } | null): number {
  const rawLimits = setting?.value && typeof setting.value === "object" && !Array.isArray(setting.value)
    ? (setting.value as Record<string, unknown>).limits
    : undefined;
  const candidate = rawLimits && typeof rawLimits === "object" && !Array.isArray(rawLimits)
    ? (rawLimits as Record<string, unknown>)[plan]
    : undefined;
  const parsed = typeof candidate === "number" ? candidate : typeof candidate === "string" ? Number(candidate) : NaN;
  return Number.isInteger(parsed) && parsed >= 0 && parsed <= 999 ? parsed : defaultOwnerSubaccountLimits[plan];
}

export function ownerSubscriberLimitForPlan(plan: SubscriptionPlan, setting?: { value: unknown } | null): number {
  const rawLimits = setting?.value && typeof setting.value === "object" && !Array.isArray(setting.value)
    ? (setting.value as Record<string, unknown>).limits
    : undefined;
  const candidate = rawLimits && typeof rawLimits === "object" && !Array.isArray(rawLimits)
    ? (rawLimits as Record<string, unknown>)[plan]
    : undefined;
  const parsed = typeof candidate === "number" ? candidate : typeof candidate === "string" ? Number(candidate) : NaN;
  return Number.isInteger(parsed) && parsed >= 0 && parsed <= 100000 ? parsed : defaultOwnerSubscriberLimits[plan];
}

export function branchLimitForPlan(plan: SubscriptionPlan, setting?: { value: unknown } | null): number {
  const rawLimits = setting?.value && typeof setting.value === "object" && !Array.isArray(setting.value)
    ? (setting.value as Record<string, unknown>).defaultLimit
    : undefined;
  const candidate = rawLimits && typeof rawLimits === "object" && !Array.isArray(rawLimits)
    ? (rawLimits as Record<string, unknown>)[plan]
    : undefined;
  const parsed = typeof candidate === "number" ? candidate : typeof candidate === "string" ? Number(candidate) : NaN;
  return Number.isInteger(parsed) && parsed >= 1 && parsed <= 1000 ? parsed : defaultBranchLimits[plan];
}

export function resolveBranchPolicy(input: {
  plan: SubscriptionPlan;
  platformSetting?: { isEnabled: boolean; value: unknown } | null;
  tenantSetting?: { isEnabledOverride: boolean | null; maxBranchesOverride: number | null; disabledBehavior: "read_only" | "suspended" } | null;
  currentCount?: number;
}) {
  const planLimit = branchLimitForPlan(input.plan, input.platformSetting);
  const overrideLimit = input.tenantSetting?.maxBranchesOverride;
  const maxBranches = Number.isInteger(overrideLimit) && (overrideLimit ?? 0) >= 1 ? overrideLimit! : planLimit;
  const platformEnabled = input.platformSetting?.isEnabled ?? false;
  // The effective one-branch quota always overrides any explicit enable flag.
  const isEnabled = maxBranches > 1 &&
    (input.tenantSetting?.isEnabledOverride ?? (platformEnabled && planLimit > 1));
  const currentCount = input.currentCount ?? 0;
  return {
    isEnabled,
    maxBranches,
    planLimit,
    currentCount,
    remaining: Math.max(0, maxBranches - currentCount),
    disabledBehavior: input.tenantSetting?.disabledBehavior ?? "read_only" as const,
  };
}


async function requireTenantMultiBranchEntitlement(tenantId:number) {
  const admin=supabaseAdmin();
  const [subscription,platformSetting,tenantSetting]=await Promise.all([
    admin.from("tenant_subscriptions").select("package_code").eq("tenant_id",tenantId).maybeSingle(),
    admin.from("platform_settings").select("is_enabled,value").eq("setting_key","branch_feature").maybeSingle(),
    admin.from("tenant_branch_settings").select("is_enabled_override,max_branches_override,disabled_behavior")
      .eq("tenant_id",tenantId).maybeSingle(),
  ]);
  if(subscription.error || platformSetting.error || tenantSetting.error) {
    throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
      message:"تعذر التحقق من إتاحة تعدد الفروع لهذا الاشتراك."});
  }
  const policy=resolveBranchPolicy({
    plan:(subscription.data?.package_code??"basic") as SubscriptionPlan,
    platformSetting:platformSetting.data?
      {isEnabled:platformSetting.data.is_enabled,value:platformSetting.data.value}:null,
    tenantSetting:tenantSetting.data?{
      isEnabledOverride:tenantSetting.data.is_enabled_override,
      maxBranchesOverride:tenantSetting.data.max_branches_override,
      disabledBehavior:tenantSetting.data.disabled_behavior as "read_only"|"suspended",
    }:null,
  });
  if(policy.isEnabled!==true || policy.maxBranches<=1)
    throw new TRPCError({code:"FORBIDDEN",message:"هذا الاشتراك لا يتيح منح صلاحية جميع الفروع."});
}

export function reportDateRange(startDate: string, endDate: string) {
  const start = new Date(`${startDate}T00:00:00.000Z`);
  const endExclusive = new Date(`${endDate}T00:00:00.000Z`);
  endExclusive.setUTCDate(endExclusive.getUTCDate() + 1);
  return { start, endExclusive };
}

type InvoiceIssueResult = { id: number; invoiceNo: string; totalAmount: number; notificationIds: number[]; alreadyIssued: boolean };

export function isStaffSuspended(now: Date, startsAt: Date | null, endsAt: Date | null) {
  return Boolean(startsAt && endsAt && now >= startsAt && now < endsAt);
}

const siteInput = z.object({
  name: z.string().min(2).max(160),
  code: z.string().min(2).max(50).transform((value) => value.toUpperCase()),
  city: z.string().max(100).optional(),
  address: z.string().max(1000).optional(),
});

const siteScoped = z.object({ siteId: z.number().int().positive() });
// Retain the distinct, exact positive safe integer IDs of the bounded page.
export function mobileSyncPageIds(values: readonly unknown[]): number[] {
  return [...new Set(values.flatMap(value => {
    if (typeof value !== "number" && (typeof value !== "string" || !/^[1-9][0-9]*$/.test(value))) return [];
    const id = Number(value);
    return Number.isSafeInteger(id) && id > 0 ? [id] : [];
  }))];
}
export const mobileSyncSummaryInput = siteScoped.extend({
  userId: z.number().int().positive().optional(),
  from: z.string().datetime().optional(),
  to: z.string().datetime().optional(),
});
export const mobileSyncReadingsInput = siteScoped.extend({ userId: z.number().int().positive().optional(), from: z.string().datetime().optional(), to: z.string().datetime().optional(), page: z.number().int().min(1).default(1), pageSize: z.number().int().min(10).max(100).default(25) });
export const mobileSyncReadingDetailInput = siteScoped.extend({ readingId: z.number().int().positive() });
export const mobileSyncApproveInput = z.object({ siteId: z.number().int().positive(), readingId: z.number().int().positive(), baseVersion: z.number().int().positive(), sendNow: z.boolean().default(true) });
export const mobileSyncBulkApprovalInput = siteScoped.extend({ userId: z.number().int().positive().optional(), from: z.string().datetime().optional(), to: z.string().datetime().optional(), limit: z.number().int().min(1).max(100).default(100), excludeReadingIds: z.array(z.number().int().positive()).max(500).optional(), sendNow: z.boolean().default(true) });
export const sendDeferredInvoiceNotificationsInput = z.object({ siteId: z.number().int().positive(), limit: z.number().int().min(1).max(200).default(200), invoiceIds: z.array(z.number().int().positive()).min(1).max(200).optional() });
export const retryFailedInvoiceNotificationInput = siteScoped.extend({ notificationId: z.number().int().positive() });
export const retryFailedInvoiceNotificationsInput = siteScoped.extend({ notificationIds: z.array(z.number().int().positive()).min(1).max(200) });
const bulkInvoiceSendDate = z.string().regex(/^\d{4}-\d{2}-\d{2}$/, "صيغة التاريخ يجب أن تكون YYYY-MM-DD.");
export const bulkInvoiceSendLogInput = siteScoped.extend({ from: bulkInvoiceSendDate.optional(), to: bulkInvoiceSendDate.optional() }).refine((input) => !input.from || !input.to || input.from <= input.to, { message: "تاريخ البداية يجب أن يسبق أو يساوي تاريخ النهاية.", path: ["to"] });
export const bulkInvoiceSendDetailsInput = siteScoped.extend({ auditLogId: z.number().int().positive() });

const portalCodeInput = z.string().trim().min(2).max(50).transform((value) => value.toLowerCase());
const subscriberPortalLookupInput = z.object({
  portalCode: portalCodeInput,
  subscriberNo: z.string().trim().min(1).max(50),
  phone: z.string().trim().min(6).max(30),
});

export function generateSubscriberReference(siteCode: string) {
  const compactSiteCode = siteCode.toUpperCase().replace(/[^A-Z0-9]/g, "").slice(0, 14) || "SITE";
  return `PH-${compactSiteCode}-${randomBytes(3).toString("hex").toUpperCase()}`;
}

export function renderSubscriberReferenceMessage(input: { subscriberName: string; subscriberNo: string; portalCode: string }) {
  return `مرحباً ${input.subscriberName}، تم إنشاء اشتراكك بنجاح. رقمك المرجعي: ${input.subscriberNo}. للاستعلام عن الفواتير والاستهلاك، افتح بوابة المشتركين وأدخل الرقم المرجعي مع رقم هاتفك المسجل: /portal?g=${input.portalCode}`;
}

export function subscriberReferenceTemplateParameters(input: { subscriberName: string; subscriberNo: string; portalCode: string }) {
  return [input.subscriberName, input.subscriberNo, `/portal?g=${input.portalCode}`];
}

function isDuplicateKeyError(error: unknown) {
  return typeof error === "object" && error !== null && "code" in error && (error as { code?: string }).code === "ER_DUP_ENTRY";
}

async function getEnabledPortal(portalCode: string) {
  const { data, error } = await supabaseAdmin().rpc("powerhub_subscriber_portal_theme", { p_portal_code: portalCode });
  if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل إعدادات بوابة المشتركين من Supabase." });
  const portal = (data as Array<{ portal_code: string; display_name: string | null; primary_color: string; accent_color: string; site_name: string; city: string | null; logo_key: string | null }> | null)?.[0];
  if (!portal) throw new TRPCError({ code: "NOT_FOUND", message: "رابط بوابة المشتركين غير متاح." });
  return {
    portalCode: portal.portal_code,
    displayName: portal.display_name,
    primaryColor: portal.primary_color,
    accentColor: portal.accent_color,
    siteName: portal.site_name,
    city: portal.city,
    logoUrl: portal.logo_key ? (await storageGetSignedUrl(portal.logo_key)) : null,
  };
}

async function getVerifiedPortalSubscriber(input: z.infer<typeof subscriberPortalLookupInput>) {
  const { data, error } = await supabaseAdmin().rpc("powerhub_subscriber_portal_lookup", {
    p_portal_code: input.portalCode,
    p_subscriber_no: input.subscriberNo,
    p_phone: input.phone,
  });
  if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من بيانات بوابة المشترك في Supabase." });
  const result = data as {
    portal?: { portalCode: string; displayName: string; primaryColor: string; accentColor: string; city: string | null; logoKey?: string | null };
    subscriber?: { subscriberNo: string; fullName: string; phone: string; address: string | null; subscriptionType: string; serviceStatus: string; joinedAt: string };
    invoices?: Array<{ invoiceNo: string; billingPeriod: string; issueDate: string; dueDate: string; consumptionKwh: number | string; totalAmount: number | string; paidAmount: number | string; balanceDue: number | string; status: string }>;
    payments?: Array<{ id: number; paymentNo: string; amount: number | string; paymentMethod: string; status: string; paidAt: string; invoiceNo: string | null }>;
  } | null;
  const portal = result?.portal;
  const subscriber = result?.subscriber;
  if (!portal || !subscriber) {
    throw new TRPCError({ code: "NOT_FOUND", message: "تعذر التحقق من بيانات المشترك. راجع الرقم المرجعي ورقم الهاتف." });
  }
  return {
    portal,
    subscriber,
    invoices: result.invoices ?? [],
    payments: result.payments ?? [],
  };
}

async function getVerifiedPortalInvoice(input: z.infer<typeof subscriberPortalLookupInput> & { invoiceNo: string }) {
  const { data, error } = await supabaseAdmin().rpc("powerhub_subscriber_portal_invoice", {
    p_portal_code: input.portalCode,
    p_subscriber_no: input.subscriberNo,
    p_phone: input.phone,
    p_invoice_no: input.invoiceNo,
  });
  if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل الفاتورة من Supabase." });
  const result = data as {
    portal?: { displayName: string; primaryColor: string; accentColor: string };
    subscriber?: { fullName: string; subscriberNo: string; phone: string; address: string | null };
    invoice?: { invoiceNo: string; billingPeriod: string; issueDate: string; dueDate: string; previousReading: number | string | null; currentReading: number | string | null; consumptionKwh: number | string; pricePerKwh: number | string; fixedFee: number | string; taxAmount: number | string; discountAmount: number | string; totalAmount: number | string; paidAmount: number | string; balanceDue: number | string; status: string };
    lines?: Array<{ description: string; quantity: number | string; unitPrice: number | string; amount: number | string }>;
  } | null;
  const portal = result?.portal;
  const subscriber = result?.subscriber;
  const invoice = result?.invoice;
  if (!portal || !subscriber || !invoice) {
    throw new TRPCError({ code: "NOT_FOUND", message: "الفاتورة غير متاحة للعرض." });
  }
  return { portal, subscriber, invoice, lines: result.lines ?? [] };
}

async function requireCompanyAccountSiteScope(
  access: { role: PowerRole; tenantId: number },
  siteId: number,
  accountIds: number[],
) {
  if (access.role === "owner") return;
  const ids = Array.from(new Set(accountIds));
  if (!ids.length) return;
  const { data, error } = await supabaseAdmin().from("company_account_sites")
    .select("account_id, site_id")
    .eq("tenant_id", access.tenantId)
    .in("account_id", ids);
  if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من نطاق حساب الشركة." });
  const linksByAccount = new Map<number, number[]>();
  for (const row of data ?? []) {
    const accountId = Number(row.account_id);
    linksByAccount.set(accountId, [...(linksByAccount.get(accountId) ?? []), Number(row.site_id)]);
  }
  for (const accountId of ids) {
    const links = linksByAccount.get(accountId) ?? [];
    if (!links.includes(siteId)) {
      throw new TRPCError({ code: "FORBIDDEN", message: "حساب الشركة غير متاح ضمن الفرع المحدد." });
    }
  }
}


async function resolveCompanyAccountBranchScope(
  userId: number,
  siteId: number,
  access: { role: PowerRole; tenantId: number },
  requestedBranchId?: number,
): Promise<number | undefined> {
  if (requestedBranchId !== undefined) {
    const branchAccess = await requireSupabaseSiteRole(userId, requestedBranchId, ["owner", "manager", "accountant"], "manageExpenses");
    if (branchAccess.tenantId !== access.tenantId) {
      throw new TRPCError({ code: "FORBIDDEN", message: "الفرع المحدد لا يتبع مساحة الشركة الحالية." });
    }
    return requestedBranchId;
  }

  if (access.role !== "owner") {
    try {
      await requireSupabaseAllBranchesRole(userId, siteId, ["manager", "accountant"]);
    } catch (error) {
      if (!(error instanceof TRPCError) || error.code !== "FORBIDDEN") throw error;
      return siteId;
    }
  }
  return undefined;
}

async function sendPendingInvoiceSmsRuntime(
  actorUserId: number,
  input: { siteId: number; invoiceIds?: number[]; includeFailed: boolean; dueOnly?: boolean; queueMissing?: boolean },
) {
  const scope = await requireSupabaseSiteRole(actorUserId, input.siteId, ["owner", "manager", "accountant"], "manageMessaging");
  const admin = supabaseAdmin();
  const selectedInvoiceIds = input.invoiceIds?.length ? Array.from(new Set(input.invoiceIds)) : undefined;

  // Database RPCs remain capped at 50 rows. This is an internal safe batch size,
  // not a user-facing limit. Existing failed/review/scheduled messages are not reset here.
  const queueInvoiceIds = async (invoiceIds: number[]) => {
    for (let offset = 0; offset < invoiceIds.length; offset += 50) {
      const chunk = invoiceIds.slice(offset, offset + 50);
      const { error: queueError } = await admin.rpc("powerhub_queue_selected_invoice_sms", {
        p_user_id: actorUserId,
        p_tenant_id: scope.tenantId,
        p_site_id: input.siteId,
        p_invoice_ids: chunk,
      });
      if (queueError) {
        const errorText = `${queueError.code ?? ""} ${queueError.message ?? ""}`;
        if (errorText.includes("INVOICE_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "إحدى الفواتير لا تتبع للفرع المحدد." });
        if (errorText.includes("INVOICE_NOT_SENDABLE")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "لا يمكن إرسال فاتورة مسودة أو ملغاة." });
        if (errorText.includes("SMS_CHANNEL_DISABLED")) throw new TRPCError({ code: "FORBIDDEN", message: "إرسال SMS معطّل من إعدادات المنصة." });
        if (errorText.includes("INVALID_INVOICE_SELECTION")) throw new TRPCError({ code: "BAD_REQUEST", message: "تعذر تقسيم مجموعة الفواتير إلى دفعات داخلية صالحة." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تجهيز إشعارات SMS للفواتير المحددة." });
      }
    }
  };

  if (selectedInvoiceIds?.length) {
    await queueInvoiceIds(selectedInvoiceIds);
  } else if (input.queueMissing) {
    // Discover candidates from the database, not the current UI page; queue them in bounded pages.
    let invoiceOffset = 0;
    for (;;) {
      const { data: invoiceRows, error: invoiceError } = await admin.from("invoices")
        .select("id, status")
        .eq("tenant_id", scope.tenantId)
        .eq("site_id", input.siteId)
        .order("id", { ascending: true })
        .range(invoiceOffset, invoiceOffset + 199);
      if (invoiceError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر اكتشاف فواتير الفرع المؤهلة للإشعار." });
      const invoiceIds = (invoiceRows ?? [])
        .filter((row) => !["draft", "cancelled"].includes(String(row.status)))
        .map((row) => Number(row.id))
        .filter(Number.isInteger);
      await queueInvoiceIds(invoiceIds);
      if ((invoiceRows ?? []).length < 200) break;
      invoiceOffset += 200;
    }
  }

  // Snapshot eligible notification IDs before processing. Offset paging is used
  // only for discovery; processing happens afterward, so status changes cannot
  // shift later pages and cause skipped or duplicated work.
  const notificationIds: number[] = [];
  let pageOffset = 0;
  for (;;) {
    let pendingQuery = admin.from("notification_messages")
      .select("id, invoice_id, subscriber_id, subscribers!inner(site_id)")
      .eq("tenant_id", scope.tenantId)
      .eq("subscribers.site_id", input.siteId)
      .eq("channel", "sms")
      .eq("event_type", "invoice_issued")
      .in("status", input.includeFailed ? ["pending", "failed"] : ["pending"])
      .order("id", { ascending: true })
      .range(pageOffset, pageOffset + 199);

    if (selectedInvoiceIds?.length) pendingQuery = pendingQuery.in("invoice_id", selectedInvoiceIds);
    if (input.dueOnly) pendingQuery = pendingQuery.or("scheduled_at.is.null,scheduled_at.lte." + new Date().toISOString());

    const { data: candidateRows, error: candidatesError } = await pendingQuery;
    if (candidatesError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل رسائل SMS المؤهلة من Supabase." });
    if (!candidateRows?.length) break;

    notificationIds.push(...candidateRows.map((row) => Number(row.id)).filter(Number.isInteger));
    if (candidateRows.length < 200) break;
    pageOffset += 200;
  }

  if (!notificationIds.length) {
    await writeSupabaseAudit({
      userId: actorUserId,
      tenantId: scope.tenantId,
      siteId: input.siteId,
      entityType: "notification_batch",
      entityId: "none",
      action: "send_invoice_sms_batch",
      metadata: { notificationIds: [], requested: 0, submitted: 0, failed: 0, skipped: 0, internalBatchSize: 50, includeFailed: input.includeFailed, dueOnly: Boolean(input.dueOnly) },
    });
    return { requested: 0, submitted: 0, failed: 0, skipped: 0, needsReview: 0, results: [] as Array<{ notificationId: number; status: "submitted" | "failed" | "skipped" | "needs_review"; error?: string }> };
  }

  const { data: notificationRows, error: notificationLookupError } = await admin
    .from("notification_messages")
    .select("id, subscriber_id")
    .eq("tenant_id", scope.tenantId)
    .in("id", notificationIds);
  if (notificationLookupError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر ربط رسائل SMS بالمشتركين." });

  const subscriberIds = Array.from(new Set(
    (notificationRows ?? []).map((row) => Number(row.subscriber_id)).filter(Number.isInteger)
  ));
  const { data: subscriberRows, error: subscribersError } = subscriberIds.length
    ? await admin.from("subscribers").select("id, phone").eq("tenant_id", scope.tenantId).eq("site_id", input.siteId).in("id", subscriberIds)
    : { data: [], error: null };
  if (subscribersError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من نطاق وأرقام رسائل SMS." });

  const subscriberById = new Map((subscriberRows ?? []).map((row) => [Number(row.id), row]));
  const subscriberIdByNotificationId = new Map((notificationRows ?? []).map((row) => [Number(row.id), Number(row.subscriber_id)]));
  const eligibleIds: number[] = [];
  const skippedIds: number[] = [];
  for (const notificationId of notificationIds) {
    const subscriber = subscriberById.get(subscriberIdByNotificationId.get(notificationId) ?? -1);
    if (!subscriber) { skippedIds.push(notificationId); continue; }
    try {
      normalizeInternationalPhone(String(subscriber.phone ?? ""));
      eligibleIds.push(notificationId);
    } catch {
      skippedIds.push(notificationId);
    }
  }

  const results = [];
  for (let offset = 0; offset < eligibleIds.length; offset += 50) {
    results.push(await processNotificationQueueForTenant(scope.tenantId, actorUserId, eligibleIds.slice(offset, offset + 50)));
  }
  const result = {
    requested: notificationIds.length,
    submitted: results.reduce((sum, item) => sum + item.submitted, 0),
    failed: results.reduce((sum, item) => sum + item.failed, 0),
    skipped: results.reduce((sum, item) => sum + item.skipped, 0) + skippedIds.length,
    needsReview: results.reduce((sum, item) => sum + (item.needsReview ?? 0), 0),
    results: results.flatMap((item) => item.results ?? []).concat(skippedIds.map((notificationId) => ({ notificationId, status: "skipped" as const, error: "رقم الهاتف غير صالح أو المشترك خارج نطاق الفرع." }))),
  };

  await writeSupabaseAudit({
    userId: actorUserId,
    tenantId: scope.tenantId,
    siteId: input.siteId,
    entityType: "notification_batch",
    entityId: notificationIds.join(",") || "none",
    action: "send_invoice_sms_batch",
    metadata: {
      notificationIds,
      requested: result.requested,
      submitted: result.submitted,
      failed: result.failed,
      skipped: result.skipped,
      needsReview: result.needsReview,
      internalBatchSize: 50,
      includeFailed: input.includeFailed,
      dueOnly: Boolean(input.dueOnly),
    },
  });
  return result;
}

async function requireDeltaStocktakeReadAccess(userId: number, siteId: number) {
  const access = await resolveSupabaseSiteAccess(userId, siteId);
  const allowed = access.permissions.includes("viewStocktakes") ||
    access.permissions.includes("manageStocktakes") ||
    access.permissions.includes("approveStocktakes");
  if (!allowed) {
    throw new TRPCError({ code: "FORBIDDEN", message: "ليست لديك صلاحية عرض جلسات الجرد." });
  }
  return access;
}

async function requireDeltaPurchaseHeaderReadAccess(userId: number, siteId: number) {
  const access = await resolveSupabaseSiteAccess(userId, siteId);
  const allowed = access.permissions.includes("viewPurchases") ||
    access.permissions.includes("manageSupplierPayments") ||
    access.permissions.includes("receiveInventory") ||
    access.permissions.includes("adjustInventory");
  if (!allowed) {
    throw new TRPCError({ code: "FORBIDDEN", message: "ليست لديك صلاحية عرض عناوين المشتريات التشغيلية." });
  }
  return access;
}

async function requireDeltaOperationalReadAccess(
  userId: number, siteId: number,
  entityType: "fuel_readings" | "maintenance_preventive_plans",
) {
  if (entityType === "fuel_readings") {
    const access = await resolveSupabaseSiteAccess(userId, siteId);
    if (!access.permissions.includes("manageFuelAndConsumption") &&
        !access.permissions.includes("viewInventoryReports")) {
      throw new TRPCError({ code: "FORBIDDEN", message: "ليست لديك صلاحية عرض سجلات الوقود." });
    }
    return access;
  }
  try {
    return await requireSupabaseSiteRole(userId, siteId, ["owner", "manager", "technician", "accountant", "viewer"], "viewInventory");
  } catch (error) {
    // Match maintenance.listPreventivePlans: some custom permission sets grant
    // manageMaintenance without the general inventory-view capability.
    if (!(error instanceof TRPCError) || error.code !== "FORBIDDEN") throw error;
    return requireSupabaseSiteRole(userId, siteId, ["owner", "manager", "technician"], "manageMaintenance");
  }
}

async function requireDeltaPurchaseDetailRevisionReadAccess(userId: number, siteId: number) {
  // This helper gates opaque revision hashes only, not any Delta snapshot/pull rows.
  // Match the read scope used by getPurchase without exposing row-level access.
  const access = await resolveSupabaseSiteAccess(userId, siteId);
  const allowed = access.permissions.some((permission) =>
    ["viewPurchases", "manageSupplierPayments", "receiveInventory", "adjustInventory"].includes(permission),
  );
  if (!allowed) {
    throw new TRPCError({ code: "FORBIDDEN", message: "ليست لديك صلاحية عرض تفاصيل فاتورة المشتريات." });
  }
  return access;
}

async function requireDeltaSupplierLedgerRevisionReadAccess(userId: number, siteId: number) {
  return requireSupabaseSiteRole(
    userId, siteId, ["owner", "manager", "accountant", "collector", "viewer"], "viewSupplierLedger",
  );
}

async function requireDeltaPurchaseChildHistoryReadAccess(
  userId: number, siteId: number,
  entityType: "inventory_purchase_receipt_headers" | "inventory_supplier_return_headers",
) {
  const access = await resolveSupabaseSiteAccess(userId, siteId);
  const canReadReceipts = access.permissions.includes("viewPurchases") ||
    access.permissions.includes("receiveInventory") || access.permissions.includes("adjustInventory");
  const canReadReturns = access.permissions.includes("viewPurchases") ||
    access.permissions.includes("manageSupplierPayments") || access.permissions.includes("adjustInventory");
  if (!(entityType === "inventory_purchase_receipt_headers" ? canReadReceipts : canReadReturns)) {
    throw new TRPCError({ code: "FORBIDDEN", message: "ليست لديك صلاحية عرض سجل الاستلام والمرتجعات." });
  }
  return access;
}

const deltaEntityTypeSchema = z.union([
  z.enum(["sites", "subscribers", "generators", "readings", "tariffs", "invoices", "payments", "expenses", "company_accounts", "company_accounts_all", "inventory_items", "inventory_item_units", "suppliers", "inventory_warehouses", "inventory_stock_movements", "inventory_stocktakes", "inventory_purchase_headers", "inventory_purchase_receipt_headers", "inventory_supplier_return_headers", "fuel_readings", "maintenance_preventive_plans", "fuel_events", "maintenance_work_orders", "hr_employee_directory", "hr_attendance", "hr_employee_advances", "hr_payroll_runs"]),
  z.string().regex(/^maintenance_work_order_parts:[1-9][0-9]{0,15}$/),
]);

async function requireDeltaHrReadAccess(
  userId: number, siteId: number,
  entityType: "hr_employee_directory" | "hr_attendance" | "hr_employee_advances" | "hr_payroll_runs",
) {
  if (entityType === "hr_employee_directory") {
    return requireSupabaseSiteRole(userId, siteId, ["owner", "accountant"], "managePayroll");
  }
  if (entityType === "hr_attendance") {
    return requireSupabaseSiteRole(userId, siteId, ["owner", "manager", "accountant"], "managePayroll");
  }
  if (entityType === "hr_employee_advances") {
    return requireSupabaseSiteRole(userId, siteId, ["owner", "manager", "accountant"], "manageExpenses");
  }
  return requireSupabaseSiteRole(userId, siteId, ["owner", "accountant"], "managePayroll");
}

async function requireDeltaFuelMaintenanceReadAccess(
  userId: number, siteId: number, entityType: string,
) {
  if (entityType === "fuel_events") {
    const access = await resolveSupabaseSiteAccess(userId, siteId);
    if (!access.permissions.includes("manageFuelAndConsumption") &&
        !access.permissions.includes("viewInventoryReports")) {
      throw new TRPCError({ code: "FORBIDDEN", message: "ليست لديك صلاحية عرض سجل تعبئة الوقود." });
    }
    return access;
  }
  try {
    return await requireSupabaseSiteRole(userId, siteId, ["owner", "manager", "accountant", "collector", "technician", "viewer"], "viewInventory");
  } catch (error) {
    if (!(error instanceof TRPCError) || error.code !== "FORBIDDEN") throw error;
    return requireSupabaseSiteRole(userId, siteId, ["owner", "manager", "technician"], "manageMaintenance");
  }
}

async function financialReportInventoryConsumptionCosts(input: {
  tenantId: number; siteIds: number[]; start: Date; endExclusive: Date;
}): Promise<Map<number, number>> {
  if (!input.siteIds.length) return new Map();
  const { data, error } = await supabaseAdmin().rpc("powerhub_report_inventory_consumption_costs", {
    p_tenant_id: input.tenantId,
    p_site_ids: input.siteIds,
    p_period_start: input.start.toISOString(),
    p_period_end_exclusive: input.endExclusive.toISOString(),
  });
  // No silent fallback to 'expenses' only: doing so misstates the financial KPI.
  if (error) {
    console.error("[PowerHub] financial dashboard inventory expenses failed", {
      code: error.code ?? "UNKNOWN",
    });
    throw new TRPCError({ code: "INTERNAL_SERVER_ERROR",
      message: "تعذر حساب مصروفات المخزون ضمن التقرير المالي؛ تحقّق من ترحيل قاعدة البيانات." });
  }
  const amounts = new Map<number, number>();
  for (const row of data ?? []) {
    const siteId = Number(row.site_id);
    const amount = Number(row.inventory_consumption_cost);
    if (!input.siteIds.includes(siteId) || !Number.isFinite(amount)) {
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR",
        message: "أعادت قاعدة البيانات تكلفة مخزون غير صالحة لنطاق التقرير." });
    }
    amounts.set(siteId, amount);
  }
  return amounts;
}

export const powerhubRouter = router({
  quickSecurityDeposits: quickSecurityDepositsRouter,
  deltaSync: router({
    revisions: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      entityTypes: z.array(z.enum([
        "fuel_events", "fuel_readings", "maintenance_preventive_plans", "maintenance_work_orders",
        "inventory_purchase_headers", "inventory_purchase_receipt_headers", "inventory_supplier_return_headers",
        "supplier_ledger",
      ])).min(1).max(8).refine((values) => new Set(values).size === values.length, {
        message: "يجب أن تكون أنواع Delta المطلوبة فريدة.",
      }),
    })).query(async ({ ctx, input }) => {
      // Expose opaque revisions only. Each feed is authorized before its cursor
      // metadata is read, and every read remains inside the selected tenant/site.
      const accesses = await Promise.all(input.entityTypes.map((entityType) => {
        // Report-only users may observe the maintenance revision, but this does
        // not grant them access to the detailed work-order Delta snapshot/pull.
        if (entityType === "maintenance_work_orders") {
          return requireSupabaseSiteRole(
            ctx.user.id, input.siteId,
            ["owner", "manager", "technician", "accountant", "viewer"],
            "viewInventoryReports",
          );
        }
        if (entityType === "supplier_ledger") {
          return requireDeltaSupplierLedgerRevisionReadAccess(ctx.user.id, input.siteId);
        }
        if (
          entityType === "inventory_purchase_headers" ||
          entityType === "inventory_purchase_receipt_headers" ||
          entityType === "inventory_supplier_return_headers"
        ) {
          return requireDeltaPurchaseDetailRevisionReadAccess(ctx.user.id, input.siteId);
        }
        return entityType === "fuel_events"
          ? requireDeltaFuelMaintenanceReadAccess(ctx.user.id, input.siteId, entityType)
          : requireDeltaOperationalReadAccess(ctx.user.id, input.siteId, entityType);
      }));
      const tenantId = accesses[0]?.tenantId;
      if (!tenantId || accesses.some((access) => access.tenantId !== tenantId)) {
        throw new TRPCError({ code: "FORBIDDEN", message: "نطاق مزامنة المؤشرات غير متطابق." });
      }

      const { data, error } = await supabaseAdmin().from("powerhub_sync_scope_state")
        .select("entity_type,last_cursor,retained_from_cursor")
        .eq("tenant_id", tenantId)
        .eq("site_id", input.siteId)
        .in("entity_type", input.entityTypes);
      if (error) {
        console.error("[PowerHub] deltaSync.revisions failed", { code: error.code, message: error.message });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من تحديث سجلات التشغيل." });
      }

      const rows = data ?? [];
      const revisions: Record<string, string> = {};
      for (const entityType of input.entityTypes) {
        const row = rows.find((candidate) => candidate.entity_type === entityType);
        const cursor = String(row?.last_cursor ?? "0");
        const retained = String(row?.retained_from_cursor ?? "0");
        revisions[entityType] = createHash("sha256")
          .update(entityType + ":" + cursor + ":" + retained)
          .digest("hex");
      }
      return { siteId: input.siteId, revisions, realtimeTopic: `powerhub:tenant:${tenantId}:site:${input.siteId}`, observedAt: new Date().toISOString() };
    }),
    pull: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      entityType: deltaEntityTypeSchema,
      afterCursor: z.string().regex(/^(0|[1-9][0-9]*)$/).nullable(),
      throughCursor: z.string().regex(/^(0|[1-9][0-9]*)$/).nullable().optional(),
      pageSize: z.number().int().min(1).max(500).default(200),
    })).query(async ({ ctx, input }) => {
      // Delta pull is a read path: mirror the matching list endpoint's roles.
      // Do not require write/manage capabilities to refresh an already authorized list.
      const readRolesByEntity = {
        sites: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        subscribers: ["owner", "manager", "accountant", "collector", "viewer"],
        generators: ["owner", "manager", "technician", "viewer"],
        readings: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        tariffs: ["owner", "manager", "accountant", "viewer"],
        invoices: ["owner", "manager", "accountant", "collector", "viewer"],
        payments: ["owner", "manager", "accountant", "collector", "viewer"],
        expenses: ["owner", "manager", "accountant", "viewer"],
        company_accounts: ["owner", "manager", "accountant"],
        company_accounts_all: ["owner", "manager", "accountant"],
        inventory_items: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        inventory_item_units: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        suppliers: ["owner", "manager", "accountant", "collector", "viewer"],
        inventory_warehouses: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        inventory_stock_movements: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        inventory_stocktakes: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        inventory_purchase_headers: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        inventory_purchase_receipt_headers: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        inventory_supplier_return_headers: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        fuel_readings: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        maintenance_preventive_plans: ["owner", "manager", "accountant", "technician", "viewer"],
      } as const;
      const inventoryCapability = input.entityType === "suppliers" ? "viewSuppliers"
        : new Set(["inventory_items", "inventory_item_units", "inventory_warehouses", "inventory_stock_movements"]).has(input.entityType) ? "viewInventory" : undefined;
      const isHrDeltaEntity = input.entityType === "hr_employee_directory" || input.entityType === "hr_attendance" ||
        input.entityType === "hr_employee_advances" || input.entityType === "hr_payroll_runs";
      const isFuelMaintenanceEntity = input.entityType === "fuel_events" ||
        input.entityType === "maintenance_work_orders" || input.entityType.startsWith("maintenance_work_order_parts:");
      const isFinancialDeltaEntity = ["invoices", "payments", "expenses", "company_accounts", "company_accounts_all"].includes(input.entityType);
      const financialDeltaCapabilities: PowerCapability[] = input.entityType === "invoices"
        ? ["issueInvoices", "collectPayments", "viewFinancialReports"]
        : input.entityType === "payments"
          ? ["collectPayments", "viewFinancialReports"]
          : ["manageExpenses", "viewFinancialReports"];
      const access = isFinancialDeltaEntity
        ? input.entityType === "company_accounts_all"
          ? await requireSupabaseAllBranchesRole(ctx.user.id, input.siteId, ["manager", "accountant"], "viewFinancialReports")
          : await requireSupabaseSiteAnyCapability(ctx.user.id, input.siteId, financialDeltaCapabilities)
        : isHrDeltaEntity
          ? await requireDeltaHrReadAccess(ctx.user.id, input.siteId, input.entityType as "hr_employee_directory" | "hr_attendance" | "hr_employee_advances" | "hr_payroll_runs")
        : isFuelMaintenanceEntity
          ? await requireDeltaFuelMaintenanceReadAccess(ctx.user.id, input.siteId, input.entityType)
          : input.entityType === "company_accounts_all"
          ? await requireSupabaseAllBranchesRole(ctx.user.id, input.siteId, ["manager", "accountant"])
          : input.entityType === "fuel_readings" || input.entityType === "maintenance_preventive_plans"
            ? await requireDeltaOperationalReadAccess(ctx.user.id, input.siteId, input.entityType as "fuel_readings" | "maintenance_preventive_plans")
            : input.entityType === "inventory_purchase_receipt_headers" || input.entityType === "inventory_supplier_return_headers"
              ? await requireDeltaPurchaseChildHistoryReadAccess(ctx.user.id, input.siteId, input.entityType)
              : input.entityType === "inventory_purchase_headers"
                ? await requireDeltaPurchaseHeaderReadAccess(ctx.user.id, input.siteId)
                : input.entityType === "inventory_stocktakes"
                  ? await requireDeltaStocktakeReadAccess(ctx.user.id, input.siteId)
                  : await requireSupabaseSiteRole(ctx.user.id, input.siteId, [...readRolesByEntity[input.entityType as keyof typeof readRolesByEntity]], inventoryCapability);
      const canViewPaymentSecurityDeposits = input.entityType === "payments"
        && (await resolveSupabaseSiteCapabilityAccess(ctx.user.id, input.siteId, ["viewFinancialReports"]))
          .allowedCapabilities.includes("viewFinancialReports");
      const afterCursor = input.afterCursor === null ? null : BigInt(input.afterCursor).toString();
      const throughCursor = input.throughCursor == null ? null : BigInt(input.throughCursor).toString();
      const inventoryCatalogEntity = ["inventory_items", "inventory_item_units", "suppliers", "inventory_warehouses", "inventory_stock_movements", "inventory_stocktakes", "inventory_purchase_headers", "inventory_purchase_receipt_headers", "inventory_supplier_return_headers"].includes(input.entityType);
      const operationalDeltaEntity = input.entityType === "fuel_readings" || input.entityType === "maintenance_preventive_plans";
      const fuelMaintenanceDeltaEntity = input.entityType === "fuel_events" ||
        input.entityType === "maintenance_work_orders" || input.entityType.startsWith("maintenance_work_order_parts:");
      const { data, error } = await supabaseAdmin().rpc(
        isHrDeltaEntity ? "powerhub_pull_hr_sync_delta"
          : fuelMaintenanceDeltaEntity ? "powerhub_pull_fuel_maintenance_sync_delta"
            : operationalDeltaEntity ? "powerhub_pull_operational_sync_delta"
              : inventoryCatalogEntity ? "powerhub_pull_inventory_sync_delta" : "powerhub_pull_sync_delta",
        { p_tenant_id: access.tenantId, p_site_id: input.siteId, p_entity_type: input.entityType,
          p_after_cursor: afterCursor, p_through_cursor: throughCursor, p_page_size: input.pageSize },
      );
      if (error) {
        if (error.message.includes("POWERHUB_SYNC_CURSOR_INVALID") || error.message.includes("POWERHUB_SYNC_TARGET_CURSOR_INVALID")) {
          throw new TRPCError({ code: "BAD_REQUEST", message: "مؤشر المزامنة غير صالح؛ أعد تحميل لقطة البيانات." });
        }
        if (error.message.includes("SITE_OUT_OF_SCOPE")) {
          throw new TRPCError({ code: "FORBIDDEN", message: "لا تملك صلاحية الوصول إلى هذا الفرع." });
        }
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل تغييرات المزامنة التفاضلية." });
      }
      if (!data || typeof data !== "object" || Array.isArray(data)) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "استجابة المزامنة التفاضلية غير صالحة." });
      const response = data as { status: "ok" | "reset_required"; entity_type: string; current_cursor: string; retained_from_cursor: string; snapshot_cursor: string | null; through_cursor: string; next_cursor: string | null; has_more: boolean; changes: Array<{ cursor: string; entity_type: string; entity_id: string; operation: "upsert" | "delete"; row_data: Record<string, unknown> | null; changed_at: string }> };
      if (input.entityType === "payments" && !canViewPaymentSecurityDeposits) {
        const ids = Array.from(new Set(response.changes.filter(x => x.operation === "upsert").map(x => Number(x.entity_id)).filter(x => Number.isSafeInteger(x) && x > 0)));
        if (ids.length) {
          const { data: visible, error: visibilityError } = await supabaseAdmin().from("payments").select("id")
            .eq("tenant_id", access.tenantId).eq("site_id", input.siteId).in("id", ids)
            .in("payment_purpose", ["invoice_collection", "invoice_collection_with_credit", "subscriber_credit"]);
          if (visibilityError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من أغراض الدفعات أثناء المزامنة." });
          const visibleIds = new Set((visible ?? []).map(x => Number(x.id)));
          response.changes = response.changes.map(change => {
            if (change.operation !== "upsert") return change;
            const id = Number(change.entity_id);
            return Number.isSafeInteger(id) && visibleIds.has(id) ? change : { ...change, operation: "delete" as const, row_data: null };
          });
        }
      }
      return response;
    }),
    snapshot: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      entityType: deltaEntityTypeSchema,
    })).query(async ({ ctx, input }) => {
      const readRolesByEntity = {
        sites: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        subscribers: ["owner", "manager", "accountant", "collector", "viewer"],
        generators: ["owner", "manager", "technician", "viewer"],
        readings: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        tariffs: ["owner", "manager", "accountant", "viewer"],
        invoices: ["owner", "manager", "accountant", "collector", "viewer"],
        payments: ["owner", "manager", "accountant", "collector", "viewer"],
        expenses: ["owner", "manager", "accountant", "viewer"],
        company_accounts: ["owner", "manager", "accountant"],
        company_accounts_all: ["owner", "manager", "accountant"],
        inventory_items: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        inventory_item_units: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        suppliers: ["owner", "manager", "accountant", "collector", "viewer"],
        inventory_warehouses: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        inventory_stock_movements: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        inventory_stocktakes: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        inventory_purchase_headers: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        inventory_purchase_receipt_headers: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        inventory_supplier_return_headers: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        fuel_readings: ["owner", "manager", "accountant", "collector", "technician", "viewer"],
        maintenance_preventive_plans: ["owner", "manager", "accountant", "technician", "viewer"],
      } as const;
      const inventoryCapability = input.entityType === "suppliers" ? "viewSuppliers"
        : ["inventory_items", "inventory_item_units", "inventory_warehouses", "inventory_stock_movements"].includes(input.entityType) ? "viewInventory" : undefined;
      const isHrDeltaEntity = input.entityType === "hr_employee_directory" || input.entityType === "hr_attendance" ||
        input.entityType === "hr_employee_advances" || input.entityType === "hr_payroll_runs";
      const isFuelMaintenanceEntity = input.entityType === "fuel_events" ||
        input.entityType === "maintenance_work_orders" || input.entityType.startsWith("maintenance_work_order_parts:");
      const isFinancialDeltaEntity = ["invoices", "payments", "expenses", "company_accounts", "company_accounts_all"].includes(input.entityType);
      const financialDeltaCapabilities: PowerCapability[] = input.entityType === "invoices"
        ? ["issueInvoices", "collectPayments", "viewFinancialReports"]
        : input.entityType === "payments"
          ? ["collectPayments", "viewFinancialReports"]
          : ["manageExpenses", "viewFinancialReports"];
      const access = isFinancialDeltaEntity
        ? input.entityType === "company_accounts_all"
          ? await requireSupabaseAllBranchesRole(ctx.user.id, input.siteId, ["manager", "accountant", "viewer"], "viewFinancialReports")
          : await requireSupabaseSiteAnyCapability(ctx.user.id, input.siteId, financialDeltaCapabilities)
        : isHrDeltaEntity
          ? await requireDeltaHrReadAccess(ctx.user.id, input.siteId, input.entityType as "hr_employee_directory" | "hr_attendance" | "hr_employee_advances" | "hr_payroll_runs")
          : isFuelMaintenanceEntity
            ? await requireDeltaFuelMaintenanceReadAccess(ctx.user.id, input.siteId, input.entityType)
            : input.entityType === "company_accounts_all"
              ? await requireSupabaseAllBranchesRole(ctx.user.id, input.siteId, ["manager", "accountant", "viewer"], "viewFinancialReports")
              : input.entityType === "fuel_readings" || input.entityType === "maintenance_preventive_plans"
            ? await requireDeltaOperationalReadAccess(ctx.user.id, input.siteId, input.entityType as "fuel_readings" | "maintenance_preventive_plans")
            : input.entityType === "inventory_purchase_receipt_headers" || input.entityType === "inventory_supplier_return_headers"
              ? await requireDeltaPurchaseChildHistoryReadAccess(ctx.user.id, input.siteId, input.entityType)
              : input.entityType === "inventory_purchase_headers"
                ? await requireDeltaPurchaseHeaderReadAccess(ctx.user.id, input.siteId)
                : input.entityType === "inventory_stocktakes"
                  ? await requireDeltaStocktakeReadAccess(ctx.user.id, input.siteId)
                  : await requireSupabaseSiteRole(ctx.user.id, input.siteId, [...readRolesByEntity[input.entityType as keyof typeof readRolesByEntity]], inventoryCapability);
      const canViewPaymentSecurityDeposits = input.entityType === "payments"
        && (await resolveSupabaseSiteCapabilityAccess(ctx.user.id, input.siteId, ["viewFinancialReports"]))
          .allowedCapabilities.includes("viewFinancialReports");
      const inventoryCatalogEntity = ["inventory_items", "inventory_item_units", "suppliers", "inventory_warehouses", "inventory_stock_movements", "inventory_stocktakes", "inventory_purchase_headers", "inventory_purchase_receipt_headers", "inventory_supplier_return_headers"].includes(input.entityType);
      const operationalDeltaEntity = input.entityType === "fuel_readings" || input.entityType === "maintenance_preventive_plans";
      const fuelMaintenanceDeltaEntity = input.entityType === "fuel_events" ||
        input.entityType === "maintenance_work_orders" || input.entityType.startsWith("maintenance_work_order_parts:");
      const { data, error } = await supabaseAdmin().rpc(
        isHrDeltaEntity ? "powerhub_get_hr_sync_snapshot"
          : fuelMaintenanceDeltaEntity ? "powerhub_get_fuel_maintenance_sync_snapshot"
            : operationalDeltaEntity ? "powerhub_get_operational_sync_snapshot"
              : inventoryCatalogEntity ? "powerhub_get_inventory_sync_snapshot" : "powerhub_get_sync_snapshot",
        { p_tenant_id: access.tenantId, p_site_id: input.siteId, p_entity_type: input.entityType },
      );
      if (error) {
        if (error.message.includes("SITE_OUT_OF_SCOPE")) {
          throw new TRPCError({ code: "FORBIDDEN", message: "لا تملك صلاحية الوصول إلى هذا الفرع." });
        }
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر إنشاء لقطة المزامنة." });
      }
      if (!data || typeof data !== "object" || Array.isArray(data) || !Array.isArray((data as { rows?: unknown }).rows) || typeof (data as { snapshot_cursor?: unknown }).snapshot_cursor !== "string") throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "استجابة لقطة المزامنة غير صالحة." });
      const snapshot = data as { status: "ok"; entity_type: string; snapshot_cursor: string; retained_from_cursor: string; rows: Array<Record<string, unknown>> };
      if (input.entityType === "payments" && !canViewPaymentSecurityDeposits) snapshot.rows = snapshot.rows.filter(row => {
        const payment = row.payment;
        if (!payment || typeof payment !== "object" || Array.isArray(payment)) return false;
        const purpose = (payment as Record<string, unknown>).payment_purpose;
        return purpose === "invoice_collection" || purpose === "invoice_collection_with_credit" || purpose === "subscriber_credit";
      });
      return snapshot;
    }),
  }),
  offlineNumbering: powerhubOfflineNumberingRouter,
  unifiedMessaging: powerhubUnifiedMessagingRouter,
  // Declared on the canonical router so the public AppRouter retains inventory types.
  inventory: powerhubInventoryRouter,
  // Canonical declaration keeps maintenance procedures in the exported AppRouter type.
  maintenance: powerhubMaintenanceRouter,
  siteBillingPolicy: router({
    get: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      // Read-only policy fields are needed to keep message previews consistent for messaging managers;
      // mutation of billing policy remains owner-only below.
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"]);
      const { data, error } = await supabaseAdmin().rpc("powerhub_get_site_billing_policy", { p_tenant_id: scope.tenantId, p_site_id: input.siteId });
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل سياسة الحد الأدنى والتسويات." });
      const row = Array.isArray(data) ? data[0] : data;
      return {
        minimumMode: row?.minimum_mode ?? "disabled",
        minimumConsumptionKwh: row?.minimum_consumption_kwh == null ? "" : String(row.minimum_consumption_kwh),
        minimumInvoiceAmount: row?.minimum_invoice_amount == null ? "" : String(row.minimum_invoice_amount),
        automaticFractionDiscountEnabled: Boolean(row?.automatic_fraction_discount_enabled),
        automaticFractionDiscountMinTenth: Number(row?.automatic_fraction_discount_min_tenth ?? 1),
        automaticFractionDiscountMaxTenth: Number(row?.automatic_fraction_discount_max_tenth ?? 5),
        fractionCarryEnabled: Boolean(row?.fraction_carry_enabled),
        fractionCarryMinTenth: Number(row?.fraction_carry_min_tenth ?? 6),
        fractionCarryMaxTenth: Number(row?.fraction_carry_max_tenth ?? 9),
      };
    }),
    discountSummary: protectedProcedure.input(siteScoped.extend({
      startDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/).optional(),
      endDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/).optional(),
    })).query(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"]);
      if (input.startDate && input.endDate && input.startDate > input.endDate) throw new TRPCError({ code: "BAD_REQUEST", message: "تاريخ البداية يجب ألا يتجاوز تاريخ النهاية." });
      const start = input.startDate ? new Date(input.startDate + "T00:00:00.000Z").toISOString() : null;
      const end = input.endDate ? new Date(new Date(input.endDate + "T00:00:00.000Z").getTime() + 86400000 - 1).toISOString() : null;
      const { data, error } = await supabaseAdmin().rpc("powerhub_billing_discount_summary", {
        p_tenant_id: scope.tenantId, p_site_id: input.siteId, p_from: start, p_to: end,
      });
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل إحصاءات الخصومات." });
      const row = Array.isArray(data) ? data[0] : data;
      return {
        automaticDiscountTotal: Number(row?.automatic_discount_total ?? 0),
        manualDiscountTotal: Number(row?.manual_discount_total ?? 0),
        totalDiscount: Number(row?.total_discount ?? 0),
        automaticDiscountCount: Number(row?.automatic_discount_count ?? 0),
        manualDiscountCount: Number(row?.manual_discount_count ?? 0),
      };
    }),
    save: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      minimumMode: z.enum(["disabled", "kwh", "amount"]),
      minimumConsumptionKwh: z.number().positive().max(1000000).optional(),
      minimumInvoiceAmount: z.number().positive().max(100000000).optional(),
      automaticFractionDiscountEnabled: z.boolean(),
      automaticFractionDiscountMinTenth: z.number().int().min(0).max(9),
      automaticFractionDiscountMaxTenth: z.number().int().min(0).max(9),
      fractionCarryEnabled: z.boolean(),
      fractionCarryMinTenth: z.number().int().min(0).max(9),
      fractionCarryMaxTenth: z.number().int().min(0).max(9),
    })).mutation(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"]);
      const { error } = await supabaseAdmin().rpc("powerhub_save_site_billing_policy", {
        p_user_id: ctx.user.id, p_tenant_id: scope.tenantId, p_site_id: input.siteId,
        p_minimum_mode: input.minimumMode,
        p_minimum_consumption_kwh: input.minimumMode === "kwh" ? input.minimumConsumptionKwh ?? null : null,
        p_minimum_invoice_amount: input.minimumMode === "amount" ? input.minimumInvoiceAmount ?? null : null,
        p_automatic_fraction_discount_enabled: input.automaticFractionDiscountEnabled,
        p_automatic_fraction_discount_min_tenth: input.automaticFractionDiscountMinTenth,
        p_automatic_fraction_discount_max_tenth: input.automaticFractionDiscountMaxTenth,
        p_fraction_carry_enabled: input.fractionCarryEnabled,
        p_fraction_carry_min_tenth: input.fractionCarryMinTenth,
        p_fraction_carry_max_tenth: input.fractionCarryMaxTenth,
      });
      if (error) {
        const message = error.message ?? "";
        if (message.includes("FRACTION_RANGES_OVERLAP")) throw new TRPCError({ code: "BAD_REQUEST", message: "نطاق الخصم ونطاق الترحيل متداخلان؛ اختر نطاقين منفصلين." });
        if (message.includes("BILLING_POLICY_PERMISSION_REQUIRED")) throw new TRPCError({ code: "FORBIDDEN", message: "لا تملك صلاحية تعديل سياسة الفوترة." });
        throw new TRPCError({ code: "BAD_REQUEST", message: "تعذر حفظ سياسة الحد الأدنى والتسويات. تحقق من القيم المدخلة." });
      }
      return { ok: true };
    }),
  }),
  readingCycle: router({
    get: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "collector", "technician", "viewer"]);
      const { data, error } = await supabaseAdmin().rpc("powerhub_get_reading_cycle", {
        p_tenant_id: scope.tenantId,
        p_site_id: input.siteId,
      });
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل دورة القراءات." });
      const row = Array.isArray(data) ? data[0] : data;
      return { cycleType: row?.cycle_type ?? "MONTHLY", weeklyStartDay: Number(row?.weekly_start_day ?? 7), monthlyStartDay: Number(row?.monthly_start_day ?? 1), timezone: row?.timezone ?? "Asia/Gaza" };
    }),
    currentBounds: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "collector", "viewer"]);
      const { data, error } = await supabaseAdmin().rpc("powerhub_cycle_for_reading", {
        p_tenant_id: scope.tenantId,
        p_site_id: input.siteId,
        p_reading_at: new Date().toISOString(),
      });
      const row = Array.isArray(data) ? data[0] : data;
      if (error || !row?.cycle_start_at || !row?.cycle_end_at) {
        throw new TRPCError({ code: "PRECONDITION_FAILED", message: "تعذر تحديد حدود دورة الفوترة الحالية لهذا الفرع." });
      }
      return {
        cycleKey: String(row.cycle_key ?? ""),
        cycleLabel: String(row.cycle_label ?? row.billing_period ?? ""),
        billingPeriod: String(row.billing_period ?? row.cycle_key ?? ""),
        startAt: String(row.cycle_start_at),
        endAt: String(row.cycle_end_at),
      };
    }),

    boundsAt: protectedProcedure.input(siteScoped.extend({
      referenceAt: z.string().datetime({ offset: true }),
    })).query(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "collector", "viewer"]);
      const { data, error } = await supabaseAdmin().rpc("powerhub_cycle_for_reading", {
        p_tenant_id: scope.tenantId,
        p_site_id: input.siteId,
        p_reading_at: input.referenceAt,
      });
      const row = Array.isArray(data) ? data[0] : data;
      if (error || !row?.cycle_start_at || !row?.cycle_end_at) {
        throw new TRPCError({ code: "PRECONDITION_FAILED", message: "تعذر تحديد حدود الدورة السابقة لهذا الفرع." });
      }
      return {
        cycleKey: String(row.cycle_key ?? ""),
        cycleLabel: String(row.cycle_label ?? row.billing_period ?? ""),
        billingPeriod: String(row.billing_period ?? row.cycle_key ?? ""),
        startAt: String(row.cycle_start_at),
        endAt: String(row.cycle_end_at),
      };
    }),
    save: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      cycleType: z.enum(["WEEKLY", "EVERY_10_DAYS", "EVERY_15_DAYS", "MONTHLY"]),
      weeklyStartDay: z.number().int().min(1).max(7).default(7),
      monthlyStartDay: z.union([z.literal(1), z.literal(30)]).default(1),
    })).mutation(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageMessaging");
      const { data, error } = await supabaseAdmin().rpc("powerhub_upsert_reading_cycle", {
        p_user_id: ctx.user.id, p_tenant_id: scope.tenantId, p_site_id: input.siteId,
        p_cycle_type: input.cycleType, p_weekly_start_day: input.weeklyStartDay, p_monthly_start_day: input.monthlyStartDay,
      });
      if (error) {
        if ((error.message ?? "").includes("READING_CYCLE_PERMISSION_REQUIRED")) throw new TRPCError({ code: "FORBIDDEN", message: "لا تملك صلاحية تعديل دورة القراءات." });
        throw new TRPCError({ code: "BAD_REQUEST", message: "تعذر حفظ دورة القراءات." });
      }
      const row = Array.isArray(data) ? data[0] : data;
      return { cycleType: row?.cycle_type ?? input.cycleType, weeklyStartDay: Number(row?.weekly_start_day ?? input.weeklyStartDay), monthlyStartDay: Number(row?.monthly_start_day ?? input.monthlyStartDay), timezone: row?.timezone ?? "Asia/Gaza" };
    }),
  }),
  publicPackageCatalog: publicProcedure.query(async () => {
    const fallback = {
      currency: "ILS",
      version: 1,
      showPlans: true,
      packages: [
        { code: "basic", name: "الناشئة", price: 123, includedSubscribers: 150, subscribersLimitMode: "maximum", platformUsers: 2, fieldUsers: 1, branches: 1, active: true },
        { code: "advanced", name: "النمو", price: 234, includedSubscribers: 300, subscribersLimitMode: "maximum", platformUsers: 2, fieldUsers: 2, branches: 1, active: true },
        { code: "professional", name: "الاحتراف", price: 345, includedSubscribers: 500, subscribersLimitMode: "maximum", platformUsers: 3, fieldUsers: 3, branches: 1, active: true },
        { code: "business", name: "الأعمال", price: 456, includedSubscribers: 750, subscribersLimitMode: "maximum", platformUsers: 3, fieldUsers: 4, branches: 1, active: true },
        { code: "vip", name: "الذهبية / VIP", price: 567, includedSubscribers: 900, subscribersLimitMode: "minimum", platformUsers: 4, fieldUsers: 4, branches: 2, active: true },
      ],
      addons: {},
    };
    const admin = supabaseAdmin();
    const [catalogResult, visibilityResult] = await Promise.all([
      admin.from("platform_settings").select("is_enabled,value,message").eq("setting_key", "subscription_package_catalog").maybeSingle(),
      admin.from("platform_settings").select("is_enabled,value").eq("setting_key", "public_plan_visibility").maybeSingle(),
    ]);
    const visibilityValue = visibilityResult.data?.value && typeof visibilityResult.data.value === "object" && !Array.isArray(visibilityResult.data.value)
      ? visibilityResult.data.value as Record<string, unknown>
      : {};
    const showPlans = visibilityResult.data?.is_enabled === false ? true : visibilityValue.showPlans !== false;
    const catalog = catalogResult.data;
    if (catalogResult.error || !catalog?.is_enabled || !catalog.value || typeof catalog.value !== "object" || Array.isArray(catalog.value)) {
      return { ...fallback, showPlans };
    }
    const value = catalog.value as Record<string, unknown>;
    const packageSource: Array<Record<string, unknown>> = Array.isArray(value.packages)
      ? value.packages.filter((item): item is Record<string, unknown> => Boolean(
          item && typeof item === "object" && !Array.isArray(item)
          && typeof item.code === "string" && typeof item.name === "string"
          && typeof item.price === "number" && Number.isFinite(item.price)
          && item.active !== false
        ))
      : fallback.packages;
    const packageNumber = (item: Record<string, unknown>, key: string): number => {
      const value = item[key];
      return typeof value === "number" && Number.isFinite(value) ? value : 0;
    };
    // This is a public procedure: explicitly allow-list display fields rather
    // than spreading the private catalog (which may contain margin/cost data).
    // A configured, intentionally empty/all-disabled catalog stays empty.
    const packages = packageSource.map((item) => ({
      code: String(item.code),
      name: String(item.name),
      price: packageNumber(item, "price"),
      includedSubscribers: packageNumber(item, "includedSubscribers"),
      subscribersLimitMode: item.subscribersLimitMode === "minimum" ? "minimum" : "maximum",
      platformUsers: packageNumber(item, "platformUsers"),
      fieldUsers: packageNumber(item, "fieldUsers"),
      branches: packageNumber(item, "branches"),
      active: item.active !== false,
      logoPolicy: ["not_included", "addon", "included"].includes(String(item.logoPolicy)) ? String(item.logoPolicy) : "not_included",
      logoAddonPrice: packageNumber(item, "logoAddonPrice"),
      paymentDocumentationPolicy: ["not_included", "addon", "included"].includes(String(item.paymentDocumentationPolicy)) ? String(item.paymentDocumentationPolicy) : "addon",
      paymentDocumentationAddonPrice: packageNumber(item, "paymentDocumentationAddonPrice"),
    }));
    return {
      currency: typeof value.currency === "string" ? value.currency : fallback.currency,
      version: Number(value.version ?? 1),
      showPlans,
      packages,
      addons: {},
    };
  }),
  messaging: router({
    smsQuota: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "collector"], "manageMessaging");
      const monthStart = new Date(); monthStart.setUTCDate(1); monthStart.setUTCHours(0, 0, 0, 0);
      const admin = supabaseAdmin();
      const [accountResult, providerMonthResult, walletResult] = await Promise.all([
        admin.from("tenant_tweetsms_accounts").select("sender_name, monthly_limit, is_active, credential_ciphertext, last_error").eq("tenant_id", scope.tenantId).maybeSingle(),
        admin.from("notification_messages").select("id, created_at, provider_request_started_at, segment_count").eq("tenant_id", scope.tenantId).eq("channel", "sms").or(`created_at.gte.${monthStart.toISOString()},provider_request_started_at.gte.${monthStart.toISOString()}`).in("status", ["processing", "submitted", "delivered", "read", "needs_review"]),
        admin.rpc("powerhub_get_sms_quota", { p_tenant_id: scope.tenantId }),
      ]);
      if (accountResult.error || providerMonthResult.error || walletResult.error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل رصيد الرسائل من Supabase." });
      const account = accountResult.data;
      const wallet = (Array.isArray(walletResult.data) ? walletResult.data[0] : walletResult.data) as Record<string, unknown> | null;
      const total = Number(wallet?.total_messages ?? 0);
      const used = Number(wallet?.used_segments ?? 0);
      const providerMonthlyUsed = (providerMonthResult.data ?? []).reduce((sum, message) => { const effectiveAt = message.provider_request_started_at ?? message.created_at; return new Date(effectiveAt) >= monthStart ? sum + Math.max(1, Number(message.segment_count ?? 1)) : sum; }, 0);
      return {
        plan: "sms-wallet", planName: "رصيد SMS الدائم", senderName: account?.sender_name ?? null,
        isActive: account?.is_active ?? false, configured: Boolean(account?.credential_ciphertext),
        lastError: account?.last_error ?? null, included: 0, additional: total, total, used,
        remaining: Number(wallet?.remaining_messages ?? Math.max(0, total - used)),
        providerMonthlyLimit: Number(account?.monthly_limit ?? 0), providerMonthlyUsed,
        providerMonthlyRemaining: Math.max(0, Number(account?.monthly_limit ?? 0) - providerMonthlyUsed),
      };
    }),
    smsDailyUsage: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "collector"], "manageMessaging");
      const fourteenDaysAgo = new Date(); fourteenDaysAgo.setUTCDate(fourteenDaysAgo.getUTCDate() - 13); fourteenDaysAgo.setUTCHours(0, 0, 0, 0);
      const monthStart = new Date(); monthStart.setUTCDate(1); monthStart.setUTCHours(0, 0, 0, 0);
      const admin = supabaseAdmin();
      const [accountResult, messagesResult, providerMonthResult, walletResult] = await Promise.all([
        admin.from("tenant_tweetsms_accounts").select("monthly_limit").eq("tenant_id", scope.tenantId).maybeSingle(),
        admin.from("notification_messages").select("created_at, provider_request_started_at, status, segment_count").eq("tenant_id", scope.tenantId).eq("channel", "sms").or(`created_at.gte.${fourteenDaysAgo.toISOString()},provider_request_started_at.gte.${fourteenDaysAgo.toISOString()}`),
        admin.from("notification_messages").select("id, created_at, provider_request_started_at, segment_count").eq("tenant_id", scope.tenantId).eq("channel", "sms").or(`created_at.gte.${monthStart.toISOString()},provider_request_started_at.gte.${monthStart.toISOString()}`).in("status", ["processing", "submitted", "delivered", "read", "needs_review"]),
        admin.rpc("powerhub_get_sms_quota", { p_tenant_id: scope.tenantId }),
      ]);
      if (accountResult.error || messagesResult.error || providerMonthResult.error || walletResult.error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل استخدام الرسائل من Supabase." });
      const messages = messagesResult.data ?? [];
      const eligibleStatuses = ["processing", "submitted", "delivered", "read", "needs_review"];
      const daily = new Map<string, number>();
      for (const message of messages) {
        if (!eligibleStatuses.includes(message.status)) continue;
        const effectiveAt = message.provider_request_started_at ?? message.created_at;
        if (new Date(effectiveAt) < fourteenDaysAgo) continue;
        const key = new Date(effectiveAt).toISOString().slice(0, 10);
        daily.set(key, (daily.get(key) ?? 0) + Math.max(1, Number(message.segment_count ?? 1)));
      }
      const today = new Date();
      const points = Array.from({ length: 14 }, (_, index) => {
        const date = new Date(today); date.setDate(today.getDate() - (13 - index));
        const key = date.toISOString().slice(0, 10);
        return { date: key, count: daily.get(key) ?? 0 };
      });
      const wallet = (Array.isArray(walletResult.data) ? walletResult.data[0] : walletResult.data) as Record<string, unknown> | null;
      const total = Number(wallet?.total_messages ?? 0);
      const used = Number(wallet?.used_segments ?? 0);
      const providerMonthlyUsed = (providerMonthResult.data ?? []).reduce((sum, message) => { const effectiveAt = message.provider_request_started_at ?? message.created_at; return new Date(effectiveAt) >= monthStart ? sum + Math.max(1, Number(message.segment_count ?? 1)) : sum; }, 0);
      const providerMonthlyLimit = Number(accountResult.data?.monthly_limit ?? 0);
      return { points, included: 0, additional: total, total, used, remaining: Number(wallet?.remaining_messages ?? Math.max(0, total - used)), providerMonthlyLimit, providerMonthlyUsed, providerMonthlyRemaining: Math.max(0, providerMonthlyLimit - providerMonthlyUsed) };
    }),
    smsCreditPackages: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageMessaging");
      const { data, error } = await supabaseAdmin().from("platform_sms_plans")
        .select("id, code, name, description, included_messages, price_amount, currency, is_active")
        .eq("is_active", true).gt("included_messages", 0).order("included_messages", { ascending: true });
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل باقات رصيد SMS." });
      return (data ?? []).map((plan) => ({ id: Number(plan.id), code: plan.code, name: plan.name, description: plan.description, messages: Number(plan.included_messages), price: Number(plan.price_amount ?? 0), currency: plan.currency ?? "ILS" }));
    }),
    currentSmsPackageRequest: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageMessaging");
      const { data, error } = await supabaseAdmin().from("sms_package_requests")
        .select("id, sms_plan_id, status, requested_messages, requested_price, currency, approved_messages, note, created_at, reviewed_at")
        .eq("tenant_id", scope.tenantId).order("created_at", { ascending: false }).limit(1).maybeSingle();
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل طلب حزمة الرسائل من Supabase." });
      if (!data) return null;
      const [{ data: plan }, { data: ledger }] = await Promise.all([
        data.sms_plan_id ? supabaseAdmin().from("platform_sms_plans").select("name").eq("id", data.sms_plan_id).maybeSingle() : Promise.resolve({ data: null }),
        supabaseAdmin().from("tenant_sms_recharge_ledger").select("status, credited_messages, confirmed_at").eq("request_id", data.id).maybeSingle(),
      ]);
      return {
        id: Number(data.id), packageId: data.sms_plan_id ? Number(data.sms_plan_id) : null, packageName: plan?.name ?? null,
        status: data.status, ledgerStatus: ledger?.status ?? null, requestedMessages: Number(data.requested_messages),
        approvedMessages: Number(data.approved_messages ?? ledger?.credited_messages ?? 0), requestedPrice: Number(data.requested_price ?? 0),
        currency: data.currency ?? "ILS", note: data.note, createdAt: new Date(data.created_at), reviewedAt: data.reviewed_at ? new Date(data.reviewed_at) : null,
      };
    }),
    requestSmsPackage: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), packageId: z.number().int().positive(), note: z.string().max(1000).optional() })).mutation(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageMessaging");
      const { data, error } = await supabaseAdmin().rpc("powerhub_request_sms_package_plan", {
        p_tenant_id: scope.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_sms_plan_id: input.packageId, p_note: input.note ?? null,
      });
      if (error) {
        if (error.message.includes("SMS_PACKAGE_REQUEST_PENDING")) throw new TRPCError({ code: "CONFLICT", message: "لديك طلب شحن قيد المراجعة بالفعل." });
        if (error.message.includes("SMS_SUBSCRIPTION_REQUIRED")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "يلزم وجود اشتراك نشط قبل طلب رصيد رسائل." });
        if (error.message.includes("SMS_PLAN_NOT_AVAILABLE")) throw new TRPCError({ code: "NOT_FOUND", message: "باقة الرصيد غير متاحة حاليًا." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر إنشاء طلب رصيد SMS في Supabase." });
      }
      const request = data?.[0];
      if (!request) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "لم تُعد دالة طلب رصيد الرسائل نتيجة صالحة." });
      return { id: Number(request.request_id), status: "pending" as const };
    }),
    listConfigurations: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageMessaging");
      const { data, error } = await supabaseAdmin().from("tenant_messaging_configurations")
        .select("id, channel, provider, sender_id, phone_number_id, template_name, receipt_template_name, subscriber_reference_template_name, is_active, auto_send_after_approval, invoice_sms_schedule_mode, invoice_sms_schedule_anchor_at, updated_at")
        .eq("tenant_id", scope.tenantId).order("channel", { ascending: true });
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل إعدادات الرسائل من Supabase." });
      return (data ?? []).map((config) => ({ id: Number(config.id), channel: config.channel, provider: config.provider, senderId: config.sender_id, phoneNumberId: config.phone_number_id, templateName: config.template_name, receiptTemplateName: config.receipt_template_name, subscriberReferenceTemplateName: config.subscriber_reference_template_name, isActive: config.is_active, autoSendAfterApproval: config.auto_send_after_approval, scheduleMode: config.invoice_sms_schedule_mode ?? "immediate", scheduleAnchorAt: config.invoice_sms_schedule_anchor_at ? new Date(config.invoice_sms_schedule_anchor_at) : null, autoSendCron: null, scheduleCronTaskUid: null, updatedAt: new Date(config.updated_at) }));
    }),
    listScheduleRuns: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), limit: z.number().int().min(1).max(50).default(20) })).query(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "manageMessaging");
      const admin = supabaseAdmin();
      const { data: config, error: configError } = await admin.from("tenant_messaging_configurations").select("id")
        .eq("tenant_id", scope.tenantId).eq("channel", "sms").maybeSingle();
      if (configError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل إعداد SMS الآلي من Supabase." });
      if (!config) return [];
      const { data, error } = await admin.from("messaging_schedule_runs")
        .select("id, status, scanned, submitted, failed, skipped, error, task_uid, started_at, finished_at")
        .eq("tenant_id", scope.tenantId).eq("configuration_id", config.id).order("started_at", { ascending: false }).limit(input.limit);
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل سجل معالجة SMS الآلي من Supabase." });
      return (data ?? []).map((run) => ({ id: Number(run.id), status: run.status, scanned: run.scanned, submitted: run.submitted, failed: run.failed, skipped: run.skipped, error: run.error, taskUid: run.task_uid, startedAt: new Date(run.started_at), finishedAt: run.finished_at ? new Date(run.finished_at) : null }));
    }),
    deliveryPolicy: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageMessaging");
      const { data, error } = await supabaseAdmin().from("platform_settings").select("is_enabled, value, message")
        .eq("setting_key", "invoice_delivery_channels").maybeSingle();
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل سياسة قنوات الفواتير من Supabase." });
      const setting = data ? { isEnabled: data.is_enabled, value: data.value, message: data.message } : null;
      return { ...invoiceDeliveryPolicyFromSetting(setting), configured: Boolean(setting), message: setting?.message ?? null };
    }),
    listInvoiceTemplates: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageMessaging");
      const { data, error } = await supabaseAdmin().from("tenant_invoice_message_templates")
        .select("id, tenant_id, channel, event_type, body, is_active, created_at, updated_at")
        .eq("tenant_id", scope.tenantId).eq("event_type", "invoice_issued").order("channel", { ascending: true });
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل قوالب رسائل الفواتير من Supabase." });
      return (data ?? []).map((template) => ({ id: Number(template.id), tenantId: Number(template.tenant_id), channel: template.channel, eventType: template.event_type, body: template.body, isActive: template.is_active, createdAt: new Date(template.created_at), updatedAt: new Date(template.updated_at) }));
    }),
    listPaymentReceiptTemplates: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageMessaging");
      const { data, error } = await supabaseAdmin().from("tenant_payment_receipt_message_templates")
        .select("id, tenant_id, channel, body, is_active, created_at, updated_at")
        .eq("tenant_id", scope.tenantId).order("channel", { ascending: true });
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل قوالب إيصالات الرسائل من Supabase." });
      return (data ?? []).map((template) => ({ id: Number(template.id), tenantId: Number(template.tenant_id), channel: template.channel, body: template.body, isActive: template.is_active, createdAt: new Date(template.created_at), updatedAt: new Date(template.updated_at) }));
    }),
    saveConfiguration: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(), channel: z.enum(["whatsapp", "sms"]), provider: z.string().min(2).max(80),
      senderId: z.string().max(120).optional(), phoneNumberId: z.string().max(120).optional(), templateName: z.string().max(120).optional(), receiptTemplateName: z.string().max(120).optional(), subscriberReferenceTemplateName: z.string().max(120).optional(),
      credential: z.string().min(8).max(4096), webhookVerifyToken: z.string().min(16).max(256).optional(), webhookAppSecret: z.string().min(16).max(512).optional(), isActive: z.boolean().default(true),
    })).mutation(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageMessaging");
      if (input.channel === "whatsapp" && input.provider !== "meta_whatsapp_cloud") {
        throw new TRPCError({ code: "BAD_REQUEST", message: "مزود WhatsApp المدعوم حاليًا هو Meta WhatsApp Cloud." });
      }
      if (input.channel === "sms" && !["tweetsms", "twilio"].includes(input.provider)) {
        throw new TRPCError({ code: "BAD_REQUEST", message: "مزود SMS غير مدعوم في إعدادات القناة الحالية." });
      }
      const credentialPayload = input.channel === "whatsapp"
        ? JSON.stringify({ accessToken: input.credential.trim(), ...(input.webhookAppSecret?.trim() ? { appSecret: input.webhookAppSecret.trim() } : {}) })
        : JSON.stringify({ apiKey: input.credential.trim() });
      const encrypted = encryptTenantCredential(credentialPayload);
      const webhookHash = input.webhookVerifyToken?.trim() ? hashWebhookVerifyToken(input.webhookVerifyToken.trim()) : null;
      const admin = supabaseAdmin();
      const { data, error } = await admin.from("tenant_messaging_configurations").upsert({
        tenant_id: scope.tenantId, channel: input.channel, provider: input.provider.trim(),
        sender_id: input.senderId?.trim() || null, phone_number_id: input.phoneNumberId?.trim() || null,
        template_name: input.templateName?.trim() || null, receipt_template_name: input.receiptTemplateName?.trim() || null,
        subscriber_reference_template_name: input.subscriberReferenceTemplateName?.trim() || null,
        credential_ciphertext: encrypted.ciphertext, credential_iv: encrypted.iv, credential_key_version: 1,
        webhook_verify_token_hash: webhookHash, is_active: input.isActive, updated_at: new Date().toISOString(),
      }, { onConflict: "tenant_id,channel" }).select("id, channel, provider, is_active").single();
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر حفظ إعداد مزود الرسائل في Supabase." });
      await writeSupabaseAudit({ userId: ctx.user.id, tenantId: scope.tenantId, siteId: input.siteId, entityType: "tenant_messaging_configuration", entityId: String(data.id), action: "upsert", afterData: { channel: data.channel, provider: data.provider, isActive: data.is_active, credentialUpdated: true } });
      return { success: true, id: Number(data.id), channel: data.channel, provider: data.provider, isActive: data.is_active };
    }),
    testConnection: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(), channel: z.enum(["whatsapp", "sms"]), provider: z.string().min(2).max(80),
      phoneNumberId: z.string().max(120).optional(), credential: z.string().min(8).max(4096),
    })).mutation(async ({ ctx, input }) => {
      await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageMessaging");
      return probeMessagingConnection({ channel: input.channel, provider: input.provider.trim(), credential: input.credential.trim(), phoneNumberId: input.phoneNumberId?.trim() || undefined });
    }),
    configureInvoiceAutoSend: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      enabled: z.boolean().default(true),
      scheduleMode: z.enum(["immediate", "weekly", "every_10_days", "every_15_days", "monthly"]).default("immediate"),
      scheduleAnchorAt: z.string().datetime().optional(),
    })).mutation(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageMessaging");
      const admin = supabaseAdmin();
      const { data: config, error: configError } = await admin.from("tenant_messaging_configurations")
        .select("id, is_active")
        .eq("tenant_id", scope.tenantId).eq("channel", "sms").maybeSingle();
      if (configError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل إعداد SMS." });
      if (!config) throw new TRPCError({ code: "NOT_FOUND", message: "يجب إعداد قناة SMS أولاً." });

      const scheduleMode = input.enabled ? input.scheduleMode : "immediate";
      if (input.enabled && scheduleMode !== "immediate" && (!input.scheduleAnchorAt || Number.isNaN(new Date(input.scheduleAnchorAt).getTime()))) {
        throw new TRPCError({ code: "BAD_REQUEST", message: "يجب تحديد تاريخ ووقت صحيحين لبداية دورة الإرسال." });
      }
      const anchor = input.enabled && scheduleMode !== "immediate" ? new Date(input.scheduleAnchorAt as string).toISOString() : null;

      const { data, error } = await admin.from("tenant_messaging_configurations")
        .update({
          auto_send_after_approval: input.enabled,
          auto_send_cron: null,
          invoice_sms_schedule_mode: scheduleMode,
          invoice_sms_schedule_anchor_at: anchor,
          updated_at: new Date().toISOString(),
        })
        .eq("tenant_id", scope.tenantId).eq("id", config.id)
        .select("auto_send_after_approval, invoice_sms_schedule_mode, invoice_sms_schedule_anchor_at").single();
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر حفظ إعداد دورة إرسال الفواتير." });

      const { error: rescheduleError } = await admin.rpc("powerhub_reschedule_pending_invoice_sms", {
        p_tenant_id: scope.tenantId,
        p_mode: scheduleMode,
        p_anchor_at: anchor,
      });
      if (rescheduleError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تم حفظ الإعداد لكن تعذر تحديث طابور الرسائل المعلّقة." });

      await writeSupabaseAudit({
        userId: ctx.user.id, tenantId: scope.tenantId, siteId: input.siteId,
        entityType: "tenant_messaging_configuration", entityId: String(config.id),
        action: input.enabled ? "configure_invoice_sms_batch_schedule" : "disable_invoice_auto_send",
        metadata: { automation: "invoice_issued_only", scheduleMode: data.invoice_sms_schedule_mode, scheduleAnchorAt: data.invoice_sms_schedule_anchor_at },
      });
      return { enabled: data.auto_send_after_approval, scheduleMode: data.invoice_sms_schedule_mode, scheduleAnchorAt: data.invoice_sms_schedule_anchor_at, cron: null };
    }),
    saveInvoiceTemplate: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), channel: z.enum(["whatsapp", "sms"]), body: z.string().min(12).max(1600), isActive: z.boolean().default(true) })).mutation(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageMessaging");
      const admin = supabaseAdmin();
      const { data: setting, error: settingError } = await admin.from("platform_settings").select("is_enabled, value")
        .eq("setting_key", "invoice_delivery_channels").maybeSingle();
      if (settingError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من سياسة قنوات الفواتير في Supabase." });
      if (!setting || !isInvoiceDeliveryChannelEnabled(input.channel, invoiceDeliveryPolicyFromSetting({ isEnabled: setting.is_enabled, value: setting.value }))) throw new TRPCError({ code: "FORBIDDEN", message: "لا يمكن حفظ قالب لقناة معطلة من آدمن المنصة." });
      if (input.channel === "sms") {
        const { data: config, error: configError } = await admin.from("tenant_messaging_configurations")
          .select("invoice_message_style").eq("tenant_id", scope.tenantId).eq("channel", "sms").maybeSingle();
        if (configError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل طريقة رسالة الفاتورة." });
        const { error } = await admin.rpc("powerhub_sync_invoice_sms_template", {
          p_tenant_id: scope.tenantId, p_body: input.body, p_is_active: input.isActive,
          p_actor_user_id: ctx.user.id, p_invoice_style: config?.invoice_message_style ?? "details",
        });
        if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر حفظ قالب الفاتورة الموحد بشكل ذري." });
      } else {
        const { error } = await admin.from("tenant_invoice_message_templates").upsert({ tenant_id: scope.tenantId, channel: input.channel, event_type: "invoice_issued", body: input.body, is_active: input.isActive }, { onConflict: "tenant_id,channel,event_type" });
        if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر حفظ قالب رسالة الفاتورة في Supabase." });
      }

      await writeSupabaseAudit({ userId: ctx.user.id, tenantId: scope.tenantId, siteId: input.siteId, entityType: "tenant_invoice_message_template", entityId: `${scope.tenantId}:${input.channel}`, action: "upsert", afterData: { channel: input.channel, isActive: input.isActive }, metadata: { bodyLength: input.body.length } });
      return { success: true };
    }),
    savePaymentReceiptTemplate: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), body: z.string().min(12).max(1600), isActive: z.boolean().default(true) })).mutation(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageMessaging");
      const admin = supabaseAdmin();
      const { data: setting, error: settingError } = await admin.from("platform_settings").select("is_enabled, value")
        .eq("setting_key", "invoice_delivery_channels").maybeSingle();
      if (settingError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من سياسة قنوات الفواتير في Supabase." });
      if (!setting || !isInvoiceDeliveryChannelEnabled("sms", invoiceDeliveryPolicyFromSetting({ isEnabled: setting.is_enabled, value: setting.value }))) throw new TRPCError({ code: "FORBIDDEN", message: "لا يمكن حفظ قالب إيصال SMS لقناة معطلة من آدمن المنصة." });
      const { error } = await admin.from("tenant_payment_receipt_message_templates").upsert({ tenant_id: scope.tenantId, channel: "sms", body: input.body, is_active: input.isActive }, { onConflict: "tenant_id,channel" });
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر حفظ قالب إيصال SMS في Supabase." });
      await writeSupabaseAudit({ userId: ctx.user.id, tenantId: scope.tenantId, siteId: input.siteId, entityType: "tenant_payment_receipt_message_template", entityId: `${scope.tenantId}:sms`, action: "upsert", afterData: { channel: "sms", isActive: input.isActive }, metadata: { bodyLength: input.body.length } });
      return { success: true };
    }),
  }),
  quickActions: router({
    preferences: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      await resolveSupabaseSiteAccess(ctx.user.id, input.siteId);
      const { data: preference, error } = await supabaseAdmin().from("user_quick_action_preferences")
        .select("action_ids, updated_at").eq("user_id", ctx.user.id).eq("site_id", input.siteId).maybeSingle();
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل تفضيلات الإجراءات السريعة من Supabase." });
      const actionIds = Array.isArray(preference?.action_ids) ? preference.action_ids.filter((actionId): actionId is keyof typeof quickActionCapabilityById => typeof actionId === "string" && actionId in quickActionCapabilityById) : [];
      return { actionIds, updatedAt: preference?.updated_at ? new Date(preference.updated_at) : null };
    }),
    savePreferences: protectedProcedure.input(siteScoped.extend({ actionIds: z.array(quickActionIdSchema).min(1).max(8).refine((actionIds) => new Set(actionIds).size === actionIds.length, "لا يمكن تكرار الإجراء المختار.") })).mutation(async ({ ctx, input }) => {
      const access = await resolveSupabaseSiteAccess(ctx.user.id, input.siteId);
      const unavailable = input.actionIds.find((actionId) => access.role !== "owner" && !access.permissions.includes(quickActionCapabilityById[actionId]));
      if (unavailable) throw new TRPCError({ code: "FORBIDDEN", message: "لا يمكنك حفظ إجراء لا تملك صلاحيته في هذا الفرع." });
      const { error } = await supabaseAdmin().from("user_quick_action_preferences").upsert({ user_id: ctx.user.id, site_id: input.siteId, action_ids: input.actionIds }, { onConflict: "user_id,site_id" });
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر حفظ تفضيلات الإجراءات السريعة في Supabase." });
      await writeSupabaseAudit({ userId: ctx.user.id, tenantId: access.tenantId, siteId: input.siteId, entityType: "user_quick_action_preferences", entityId: `${ctx.user.id}:${input.siteId}`, action: "upsert", afterData: { actionIds: input.actionIds } });
      return { success: true, actionIds: input.actionIds };
    }),
  }),
  staff: router({
    myAccess: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => resolveSupabaseSiteAccess(ctx.user.id, input.siteId)),
    readingDistribution: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      const admin = supabaseAdmin();
      const [settingsResult, assignmentsResult, unassignedResult] = await Promise.all([
        admin.from("field_reading_distribution_settings").select("is_enabled, reader_user_ids, updated_at")
          .eq("tenant_id", access.tenantId).eq("site_id", input.siteId).maybeSingle(),
        admin.from("subscribers").select("id", { count: "exact", head: true })
          .eq("tenant_id", access.tenantId).eq("site_id", input.siteId).is("archived_at", null)
          .eq("service_status", "active").not("assigned_reader_user_id", "is", null),
        admin.rpc("powerhub_list_field_reading_assignments", {
          p_tenant_id: access.tenantId, p_site_id: input.siteId,
          p_search: null, p_only_unassigned: true, p_limit: 1, p_offset: 0,
        }),
      ]);
      if (settingsResult.error || assignmentsResult.error || unassignedResult.error) throw new TRPCError({
        code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل إعداد توزيع المشتركين على مدخلي القراءة.",
      });
      const unassignedRows = Array.isArray(unassignedResult.data) ? unassignedResult.data : [];
      return {
        isEnabled: settingsResult.data?.is_enabled === true,
        readerUserIds: Array.isArray(settingsResult.data?.reader_user_ids)
          ? settingsResult.data.reader_user_ids.map(Number).filter((id) => Number.isInteger(id) && id > 0) : [],
        assignedSubscriberCount: assignmentsResult.count ?? 0,
        unassignedSubscriberCount: Number(unassignedRows[0]?.total_count ?? 0),
        updatedAt: settingsResult.data?.updated_at ? new Date(settingsResult.data.updated_at) : null,
      };
    }),
    fieldReaderAssignments: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(), search: z.string().trim().max(120).optional(),
      onlyUnassigned: z.boolean().default(true), limit: z.number().int().min(1).max(100).default(50),
      offset: z.number().int().min(0).max(100000).default(0),
    })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      const { data, error } = await supabaseAdmin().rpc("powerhub_list_field_reading_assignments", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_search: input.search?.trim() || null,
        p_only_unassigned: input.onlyUnassigned, p_limit: input.limit, p_offset: input.offset,
      });
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل قائمة توزيع المشتركين على مدخلي القراءة." });
      const rows = Array.isArray(data) ? data : [];
      return {
        items: rows.map((row: any) => ({
          subscriberId: Number(row.subscriber_id), subscriberNo: String(row.subscriber_no ?? ""),
          fullName: String(row.full_name ?? ""), phone: row.phone ? String(row.phone) : null,
          address: row.address ? String(row.address) : null, createdAt: row.created_at ? new Date(row.created_at) : null,
          assignedReaderUserId: row.assigned_reader_user_id == null ? null : Number(row.assigned_reader_user_id),
          assignedReaderName: row.assigned_reader_name ? String(row.assigned_reader_name) : null,
          assignedReaderEmail: row.assigned_reader_email ? String(row.assigned_reader_email) : null,
          isUnassigned: row.is_unassigned === true, unassignedReason: row.unassigned_reason ? String(row.unassigned_reason) : null,
        })),
        totalCount: Number(rows[0]?.total_count ?? 0),
      };
    }),
    moveFieldReaderSubscriber: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(), subscriberId: z.number().int().positive(),
      targetReaderUserId: z.number().int().positive(),
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      const { data, error } = await supabaseAdmin().rpc("powerhub_move_subscriber_field_reader", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_actor_user_id: ctx.user.id,
        p_subscriber_id: input.subscriberId, p_target_reader_user_id: input.targetReaderUserId,
      });
      if (error) {
        const message = String(error.message ?? "");
        if (message.includes("FIELD_READING_DISTRIBUTION_FORBIDDEN")) throw new TRPCError({ code: "FORBIDDEN", message: "لا تملك صلاحية نقل المشتركين بين مدخلي القراءة." });
        if (message.includes("FIELD_READING_DISTRIBUTION_SITE_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "الفرع المحدد لا يتبع مساحة المالك." });
        if (message.includes("FIELD_READING_DISTRIBUTION_NOT_ENABLED")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "فعّل التقسيم أولاً من إدارة الحسابات." });
        if (message.includes("FIELD_READING_DISTRIBUTION_INVALID_READER")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "مدخل القراءة المستهدف غير نشط أو ليس ضمن الحسابات المشاركة." });
        if (message.includes("FIELD_READING_DISTRIBUTION_FIELD_USER_LIMIT_REACHED")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "عدد الحسابات المشاركة يتجاوز حصة مستخدمي التطبيق الميداني في الاشتراك." });
        if (message.includes("FIELD_READING_DISTRIBUTION_SUBSCRIBER_NOT_FOUND")) throw new TRPCError({ code: "NOT_FOUND", message: "المشترك غير موجود أو لم تعد خدمته نشطة في هذا الفرع." });
        if (message.includes("FIELD_READING_DISTRIBUTION_ALREADY_ASSIGNED")) throw new TRPCError({ code: "BAD_REQUEST", message: "المشترك مسند بالفعل إلى مدخل القراءة المحدد." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر نقل المشترك إلى مدخل القراءة المحدد." });
      }
      const result = Array.isArray(data) ? data[0] : data;
      return { success: true, subscriberId: input.subscriberId,
        previousReaderUserId: result?.previous_reader_user_id == null ? null : Number(result.previous_reader_user_id),
        targetReaderUserId: Number(result?.assigned_reader_user_id ?? input.targetReaderUserId) };
    }),
    configureReadingDistribution: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(), isEnabled: z.boolean(),
      readerUserIds: z.array(z.number().int().positive()).max(1000).default([]),
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      if (input.isEnabled && input.readerUserIds.length < 2) throw new TRPCError({
        code: "BAD_REQUEST", message: "اختر مدخلي قراءة اثنين على الأقل لتفعيل التقسيم، أو أوقفه لإتاحة جميع المشتركين للجميع.",
      });
      const quotaResult = await supabaseAdmin().rpc("powerhub_effective_tenant_quota", {
        p_tenant_id: access.tenantId, p_resource: "fieldUser",
      });
      if (quotaResult.error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من حصة مستخدمي التطبيق الميداني." });
      const fieldUserLimit = Math.max(0, Number(Array.isArray(quotaResult.data) ? quotaResult.data[0] : quotaResult.data) || 0);
      if (input.isEnabled && input.readerUserIds.length > fieldUserLimit) throw new TRPCError({
        code: "PRECONDITION_FAILED", message: `لا يمكن اختيار أكثر من ${fieldUserLimit} حسابًا وفق حصة التطبيق الميداني في اشتراكك.`,
      });
      const { data, error } = await supabaseAdmin().rpc("powerhub_configure_field_reading_distribution", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_actor_user_id: ctx.user.id,
        p_enabled: input.isEnabled, p_reader_user_ids: input.isEnabled ? input.readerUserIds : [],
      });
      if (error) {
        const message = String(error.message ?? "");
        if (message.includes("FIELD_READING_DISTRIBUTION_FORBIDDEN")) throw new TRPCError({ code: "FORBIDDEN", message: "لا تملك صلاحية تعديل توزيع مدخلي القراءة." });
        if (message.includes("FIELD_READING_DISTRIBUTION_SITE_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "الفرع المحدد لا يتبع مساحة المالك." });
        if (message.includes("FIELD_READING_DISTRIBUTION_REQUIRES_TWO_READERS")) throw new TRPCError({ code: "BAD_REQUEST", message: "يلزم اختيار مدخلي قراءة اثنين على الأقل دون تكرار." });
        if (message.includes("FIELD_READING_DISTRIBUTION_INVALID_READER")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "أحد الحسابات المختارة غير نشط أو لا يملك صلاحيات التطبيق الميداني ضمن هذا الفرع." });
        if (message.includes("FIELD_READING_DISTRIBUTION_FIELD_USER_LIMIT_REACHED")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "عدد الحسابات المشاركة يتجاوز حصة مستخدمي التطبيق الميداني في الاشتراك." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر حفظ توزيع المشتركين على مدخلي القراءة." });
      }
      const result = Array.isArray(data) ? data[0] : data;
      return {
        success: true, isEnabled: result?.is_enabled === true,
        readerCount: Number(result?.reader_count ?? 0),
        assignedSubscriberCount: Number(result?.assigned_subscriber_count ?? 0),
      };
    }),
    myFeatureAccess: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await resolveSupabaseSiteAccess(ctx.user.id, input.siteId);
      const admin = supabaseAdmin();
      const [supportChat, aiAssistant] = await Promise.all([
        admin.rpc("powerhub_resolve_tenant_feature_policy", {
          p_tenant_id: access.tenantId,
          p_feature_key: "support_chat",
        }),
        admin.rpc("powerhub_resolve_tenant_feature_policy", {
          p_tenant_id: access.tenantId,
          p_feature_key: "powerhub_ai_assistant",
        }),
      ]);
      if (supportChat.error || aiAssistant.error) {
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من إتاحة ميزات التواصل." });
      }
      return {
        support_chat: supportChat.data?.[0]?.enabled === true,
        powerhub_ai_assistant: aiAssistant.data?.[0]?.enabled === true,
      };
    }),
    allBranchAccess: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await resolveSupabaseSiteAccess(ctx.user.id, input.siteId);
      if (access.role === "owner") return { isGlobal: true };
      const { data: globalProfile, error } = await supabaseAdmin().from("staff_profiles").select("id")
        .eq("tenant_id", access.tenantId).eq("user_id", ctx.user.id).is("site_id", null).eq("is_active", true).maybeSingle();
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من امتداد صلاحية المستخدم لكل الفروع في Supabase." });
      return { isGlobal: Boolean(globalProfile) };
    }),
    permissionChanges: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), userId: z.number().int().positive().optional() })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "viewAudit");
      let query = supabaseAdmin().from("audit_logs").select("id, user_id, action, created_at, after_data, metadata")
        .eq("tenant_id", access.tenantId).eq("site_id", input.siteId).eq("entity_type", "staff_profile").eq("action", "update_permissions")
        .order("created_at", { ascending: false }).limit(100);
      if (input.userId) query = query.eq("after_data->>targetUserId", String(input.userId));
      const { data, error } = await query;
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل سجل تغييرات الصلاحيات من Supabase." });
      return (data ?? []).map((row) => ({ id: Number(row.id), userId: row.user_id === null ? null : Number(row.user_id), action: row.action, createdAt: new Date(row.created_at), afterData: row.after_data, metadata: row.metadata }));
    }),
    list: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager"], "manageTeam");
      const { data: profiles, error: profilesError } = await supabaseAdmin().from("staff_profiles")
        .select("id, user_id, tenant_id, site_id, role, custom_role_id, permissions, suspension_started_at, suspension_ends_at, is_active, archived_at, created_at, updated_at")
        .eq("tenant_id", access.tenantId).is("archived_at", null).or(`site_id.eq.${input.siteId},site_id.is.null`);
      if (profilesError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل الحسابات الفرعية من Supabase." });
      const userIds = Array.from(new Set((profiles ?? []).map((profile) => Number(profile.user_id))));
      const { data: userRows, error: usersError } = userIds.length
        ? await supabaseAdmin().from("users").select("id, auth_user_id, name, email, login_method, role, platform_role, account_status, must_change_password, temporary_password_issued_at, created_at, updated_at, last_signed_in").in("id", userIds)
        : { data: [], error: null };
      if (usersError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل بيانات الحسابات الفرعية من Supabase." });
      const usersById = new Map((userRows ?? []).map((user) => [Number(user.id), {
        id: Number(user.id), openId: user.auth_user_id, name: user.name, email: user.email, loginMethod: user.login_method, role: user.role,
        platformRole: user.platform_role, accountStatus: user.account_status, mustChangePassword: user.must_change_password,
        temporaryPasswordIssuedAt: user.temporary_password_issued_at ? new Date(user.temporary_password_issued_at) : null,
        createdAt: new Date(user.created_at), updatedAt: new Date(user.updated_at), lastSignedIn: new Date(user.last_signed_in),
      }]));
      return (profiles ?? []).flatMap((profile) => {
        const user = usersById.get(Number(profile.user_id));
        if (!user) return [];
        return [{ profile: {
          id: Number(profile.id), userId: Number(profile.user_id), tenantId: profile.tenant_id === null ? null : Number(profile.tenant_id), siteId: profile.site_id === null ? null : Number(profile.site_id),
          role: profile.role, customRoleId: profile.custom_role_id === null ? null : Number(profile.custom_role_id), permissions: profile.permissions,
          suspensionStartedAt: profile.suspension_started_at ? new Date(profile.suspension_started_at) : null, suspensionEndsAt: profile.suspension_ends_at ? new Date(profile.suspension_ends_at) : null,
          isActive: profile.is_active, archivedAt: profile.archived_at ? new Date(profile.archived_at) : null, createdAt: new Date(profile.created_at), updatedAt: new Date(profile.updated_at),
        }, user }];
      });
    }),
    archived: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      const { data: profiles, error: profilesError } = await supabaseAdmin().from("staff_profiles")
        .select("id, user_id, tenant_id, site_id, role, custom_role_id, permissions, suspension_started_at, suspension_ends_at, is_active, archived_at, created_at, updated_at")
        .eq("tenant_id", access.tenantId).not("archived_at", "is", null).or(`site_id.eq.${input.siteId},site_id.is.null`);
      if (profilesError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل الحسابات الفرعية المؤرشفة من Supabase." });
      const userIds = Array.from(new Set((profiles ?? []).map((profile) => Number(profile.user_id))));
      const { data: userRows, error: usersError } = userIds.length
        ? await supabaseAdmin().from("users").select("id, auth_user_id, name, email, login_method, role, platform_role, account_status, must_change_password, temporary_password_issued_at, created_at, updated_at, last_signed_in").in("id", userIds)
        : { data: [], error: null };
      if (usersError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل بيانات الحسابات المؤرشفة من Supabase." });
      const usersById = new Map((userRows ?? []).map((user) => [Number(user.id), {
        id: Number(user.id), openId: user.auth_user_id, name: user.name, email: user.email, loginMethod: user.login_method, role: user.role,
        platformRole: user.platform_role, accountStatus: user.account_status, mustChangePassword: user.must_change_password,
        temporaryPasswordIssuedAt: user.temporary_password_issued_at ? new Date(user.temporary_password_issued_at) : null,
        createdAt: new Date(user.created_at), updatedAt: new Date(user.updated_at), lastSignedIn: new Date(user.last_signed_in),
      }]));
      return (profiles ?? []).flatMap((profile) => {
        const user = usersById.get(Number(profile.user_id));
        if (!user) return [];
        return [{
          profile: {
            id: Number(profile.id), userId: Number(profile.user_id), tenantId: profile.tenant_id === null ? null : Number(profile.tenant_id), siteId: profile.site_id === null ? null : Number(profile.site_id),
            role: profile.role, customRoleId: profile.custom_role_id === null ? null : Number(profile.custom_role_id), permissions: profile.permissions,
            suspensionStartedAt: profile.suspension_started_at ? new Date(profile.suspension_started_at) : null, suspensionEndsAt: profile.suspension_ends_at ? new Date(profile.suspension_ends_at) : null,
            isActive: profile.is_active, archivedAt: profile.archived_at ? new Date(profile.archived_at) : null,
            createdAt: new Date(profile.created_at), updatedAt: new Date(profile.updated_at),
          }, user,
        }];
      });
    }),
    directory: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      const { data: members, error: membersError } = await supabaseAdmin().from("tenant_members").select("user_id")
        .eq("tenant_id", access.tenantId).eq("is_active", true).eq("membership_status", "active");
      if (membersError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل أعضاء مساحة صاحب المولد من Supabase." });
      const userIds = Array.from(new Set((members ?? []).map((member) => Number(member.user_id))));
      if (!userIds.length) return [];
      const { data: userRows, error: usersError } = await supabaseAdmin().from("users").select("id, name, email, role").in("id", userIds).order("last_signed_in", { ascending: false });
      if (usersError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل دليل الحسابات للمساحة من Supabase." });
      return (userRows ?? []).map((user) => ({ id: Number(user.id), name: user.name, email: user.email, role: user.role }));
    }),
    allowedSubaccountRoles: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      const admin = supabaseAdmin();
      const [subscriptionResult, rolesPolicyResult, limitsPolicyResult, overridesResult, membersResult, activeStaffResult, platformQuotaResult, fieldQuotaResult] = await Promise.all([
        admin.from("tenant_subscriptions").select("package_code").eq("tenant_id", access.tenantId).maybeSingle(),
        admin.from("platform_settings").select("is_enabled, value").eq("setting_key", "owner_subaccount_roles").maybeSingle(),
        admin.from("platform_settings").select("value").eq("setting_key", "owner_subaccount_limits").maybeSingle(),
        admin.from("platform_settings").select("value").eq("setting_key", "owner_limit_overrides").maybeSingle(),
        admin.from("tenant_members").select("user_id").eq("tenant_id", access.tenantId).eq("role", "member").eq("is_active", true).eq("membership_status", "active"),
        admin.from("staff_profiles").select("user_id, role").eq("tenant_id", access.tenantId).eq("is_active", true).is("archived_at", null),
        admin.rpc("powerhub_effective_tenant_quota", { p_tenant_id: access.tenantId, p_resource: "platformUser" }),
        admin.rpc("powerhub_effective_tenant_quota", { p_tenant_id: access.tenantId, p_resource: "fieldUser" }),
      ]);
      if (subscriptionResult.error || rolesPolicyResult.error || limitsPolicyResult.error || overridesResult.error || membersResult.error || activeStaffResult.error || platformQuotaResult.error || fieldQuotaResult.error) {
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل سياسة الحسابات الفرعية من Supabase." });
      }
      const plan = subscriptionResult.data?.package_code;
      if (!plan || !["basic","advanced","professional","business","vip"].includes(plan)) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "لا توجد باقة صالحة لمساحة صاحب المولد." });
      const policyOverrides = overridesResult.data?.value && typeof overridesResult.data.value === "object" && !Array.isArray(overridesResult.data.value)
        ? (overridesResult.data.value as Record<string, unknown>).overrides : undefined;
      const override = policyOverrides && typeof policyOverrides === "object" && !Array.isArray(policyOverrides)
        ? (policyOverrides as Record<string, unknown>)[String(access.tenantId)] : undefined;
      const overrideRecord = override && typeof override === "object" && !Array.isArray(override) ? override as Record<string, unknown> : {};
      const globalRoles = allowedOwnerSubaccountRoles(rolesPolicyResult.data ? { isEnabled: rolesPolicyResult.data.is_enabled, value: rolesPolicyResult.data.value } : null);
      const overrideRoles = Array.isArray(overrideRecord.allowedRoles) ? overrideRecord.allowedRoles.filter((role): role is string => typeof role === "string") : undefined;
      const roles = overrideRoles ? globalRoles.filter((role) => overrideRoles.includes(role)) : globalRoles;
      const overrideLimit = typeof overrideRecord.subaccountLimit === "number" && Number.isInteger(overrideRecord.subaccountLimit) && overrideRecord.subaccountLimit >= 0 ? overrideRecord.subaccountLimit : undefined;
      const limit = overrideLimit ?? ownerSubaccountLimitForPlan(plan, limitsPolicyResult.data ? { value: limitsPolicyResult.data.value } : null);
      const activeMemberIds = new Set((membersResult.data ?? []).map((member) => Number(member.user_id)));
      const activeStaffRows = activeStaffResult.data ?? [];
      const currentCount = new Set(activeStaffRows.filter((row) => ["manager", "accountant", "collector", "viewer"].includes(String(row.role)) && activeMemberIds.has(Number(row.user_id))).map((row) => Number(row.user_id))).size;
      const fieldUserCount = new Set(activeStaffRows.filter((row) => row.role === "technician" && activeMemberIds.has(Number(row.user_id))).map((row) => Number(row.user_id))).size;
      const platformUserLimit = Math.max(0, Number(Array.isArray(platformQuotaResult.data) ? platformQuotaResult.data[0] : platformQuotaResult.data) || limit);
      const fieldUserLimit = Math.max(0, Number(Array.isArray(fieldQuotaResult.data) ? fieldQuotaResult.data[0] : fieldQuotaResult.data) || 0);
      return {
        roles,
        limit: platformUserLimit,
        currentCount,
        remaining: Math.max(0, platformUserLimit - currentCount),
        fieldUserLimit,
        fieldUserCount,
        fieldUserRemaining: Math.max(0, fieldUserLimit - fieldUserCount),
      };
    }),
    permissionCatalog: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      const { data: denied, error } = await supabaseAdmin().from("platform_role_policies")
        .select("capability").eq("role", "owner").eq("is_allowed", false);
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل قائمة الصلاحيات المتاحة للمالك." });
      const blocked = new Set((denied ?? []).map((row) => row.capability));
      return delegableCapabilitiesForOwner(access.permissions).filter((capability) => !blocked.has(capability));
    }),
    customRoles: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      const { data, error } = await supabaseAdmin().from("custom_permission_roles").select("id, name, description, permissions, is_active")
        .eq("tenant_id", access.tenantId).eq("is_active", true).order("name", { ascending: true });
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل الأدوار المخصصة من Supabase." });
      return (data ?? []).map((role) => ({ id: Number(role.id), name: role.name, description: role.description, permissions: role.permissions, isActive: role.is_active }));
    }),
    saveCustomRole: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), id: z.number().int().positive().optional(), clientOperationId: z.string().uuid().optional(), name: z.string().trim().min(2).max(120), description: z.string().trim().max(255).optional(), permissions: z.array(z.enum(["manageSubscribers", "manageGenerators", "recordReadings", "accessFieldApp", "approveReadings", "manageTariffs", "issueInvoices", "collectPayments", "approvePaymentDocumentation", "manageExpenses", "managePayroll", "manageTeam", "manageMessaging", "viewAudit"])).min(1) }).refine((value) => value.id !== undefined || Boolean(value.clientOperationId), { message: "يلزم معرف عملية ثابت لإنشاء دور مخصص.", path: ["clientOperationId"] })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      const { data, error } = await supabaseAdmin().rpc("powerhub_save_custom_permission_role", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_role_id: input.id ?? null,
        p_name: input.name, p_description: input.description ?? null, p_permissions: input.permissions,
        p_client_operation_id: input.clientOperationId ?? null,
        p_request_fingerprint: createHash("sha256").update(JSON.stringify({
          tenantId: access.tenantId, siteId: input.siteId, userId: ctx.user.id,
          roleId: input.id ?? null, name: input.name, description: input.description ?? null,
          permissions: input.permissions,
        })).digest("hex"),
      });
      if (error) {
        if (error.message.includes("CUSTOM_ROLE_NOT_FOUND")) throw new TRPCError({ code: "NOT_FOUND", message: "الدور المخصص غير موجود ضمن مساحة المستأجر." });
        if (error.message.includes("ROLE_MANAGEMENT_FORBIDDEN")) throw new TRPCError({ code: "FORBIDDEN", message: "لا تملك صلاحية إدارة الأدوار المخصصة." });
        if (error.message.includes("OPERATION_CONFLICT")) throw new TRPCError({ code: "CONFLICT", message: "تعارضت إعادة محاولة حفظ الدور مع طلب سابق؛ حدّث القائمة قبل المحاولة مجددًا." });
        if (error.message.includes("INVALID_OPERATION_ID")) throw new TRPCError({ code: "BAD_REQUEST", message: "يلزم معرف عملية ثابت لإنشاء دور مخصص." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر حفظ الدور المخصص في Supabase." });
      }
      return { success: true, id: Number(data?.[0]?.role_id ?? input.id ?? 0) };
    }),
    deleteCustomRole: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), roleId: z.number().int().positive() })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      const { error } = await supabaseAdmin().rpc("powerhub_delete_custom_permission_role", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_role_id: input.roleId,
      });
      if (error) {
        if (error.message.includes("CUSTOM_ROLE_LINKED")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "لا يمكن حذف دور مرتبط بحساب فعال. أعد تعيين الحساب أولاً." });
        if (error.message.includes("CUSTOM_ROLE_NOT_FOUND")) throw new TRPCError({ code: "NOT_FOUND", message: "الدور المخصص غير موجود ضمن مساحة المستأجر." });
        if (error.message.includes("ROLE_MANAGEMENT_FORBIDDEN")) throw new TRPCError({ code: "FORBIDDEN", message: "لا تملك صلاحية إدارة الأدوار المخصصة." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر حذف الدور المخصص في Supabase." });
      }
      return { success: true };
    }),
    updatePermissions: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), profileId: z.number().int().positive(), customRoleId: z.number().int().positive().nullable().optional(), permissions: z.array(z.enum(["manageSubscribers", "manageGenerators", "recordReadings", "accessFieldApp", "approveReadings", "manageTariffs", "issueInvoices", "collectPayments", "approvePaymentDocumentation", "manageExpenses", "managePayroll", "manageTeam", "manageMessaging", "viewAudit"])).min(0) })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      const { error } = await supabaseAdmin().rpc("powerhub_update_staff_profile_permissions", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_actor_user_id: ctx.user.id, p_profile_id: input.profileId,
        p_custom_role_id: input.customRoleId ?? null, p_permissions: input.permissions,
      });
      if (error) {
        if (error.message.includes("CUSTOM_ROLE_NOT_FOUND")) throw new TRPCError({ code: "NOT_FOUND", message: "الدور المخصص غير موجود ضمن مساحة المستأجر." });
        if (error.message.includes("STAFF_PROFILE_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "الحساب الفرعي غير موجود ضمن نطاقك." });
        if (error.message.includes("STAFF_PERMISSION_MANAGEMENT_FORBIDDEN")) throw new TRPCError({ code: "FORBIDDEN", message: "لا تملك صلاحية تعديل صلاحيات الحسابات الفرعية." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تعديل صلاحيات الحساب الفرعي في Supabase." });
      }
      return { success: true };
    }),
    // E50: E47-complete individual permissions, independently version-guarded.
    // Legacy updatePermissions remains untouched for existing older clients.
    updateExpandedPermissions: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      profileId: z.number().int().positive(),
      customRoleId: z.number().int().positive().nullable().optional(),
      expectedUpdatedAt: z.string().datetime(),
      permissions: z.array(z.string()).max(41),
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      if (!permissionsAreDelegable(input.permissions as PowerCapability[], access.permissions)) {
        throw new TRPCError({ code: "FORBIDDEN", message: "تتضمن الصلاحيات المطلوبة حقاً غير متاح للمالك أو مكرراً." });
      }
      const { data, error } = await supabaseAdmin().rpc("powerhub_update_staff_profile_permissions_e50", {
        p_tenant_id: access.tenantId,
        p_site_id: input.siteId,
        p_actor_user_id: ctx.user.id,
        p_profile_id: input.profileId,
        p_custom_role_id: input.customRoleId ?? null,
        p_permissions: input.permissions,
        p_expected_updated_at: input.expectedUpdatedAt,
      });
      if (error) {
        const message = String(error.message ?? "");
        if (message.includes("STAFF_PERMISSION_VERSION_CONFLICT")) throw new TRPCError({
          code: "CONFLICT", message: "عُدلت صلاحيات هذا الحساب من جلسة أخرى؛ حدّث البيانات ثم حاول مجدداً.",
        });
        if (message.includes("STAFF_PROFILE_OUT_OF_SCOPE") || message.includes("SITE_OUT_OF_SCOPE")) throw new TRPCError({
          code: "NOT_FOUND", message: "الحساب الفرعي أو الفرع المحدد خارج نطاقك.",
        });
        if (message.includes("STAFF_PERMISSION_OUTSIDE_OWNER_SCOPE") ||
            message.includes("STAFF_PERMISSION_MANAGEMENT_FORBIDDEN") ||
            message.includes("INVALID_STAFF_PERMISSION_CAPABILITY")) throw new TRPCError({
          code: "FORBIDDEN", message: "لا تملك صلاحية منح هذه الحقوق أو تعديل هذا الحساب.",
        });
        if (message.includes("CUSTOM_ROLE_NOT_FOUND")) throw new TRPCError({
          code: "NOT_FOUND", message: "الدور المخصص غير موجود أو لم يعد نشطاً.",
        });
        if (message.includes("INVALID_STAFF_PERMISSIONS")) throw new TRPCError({
          code: "BAD_REQUEST", message: "قائمة الصلاحيات أو نسخة الحساب غير صالحة.",
        });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحديث الصلاحيات الموسعة في Supabase." });
      }
      return { success: true, replayed: Boolean(data?.[0]?.replayed) };
    }),
    assign: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), userId: z.number().int().positive(), role: z.enum(["owner", "manager", "accountant", "collector", "technician", "viewer"]), allBranches: z.boolean().default(false) }))
      .mutation(async ({ ctx, input }) => {
        const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
        if(input.allBranches) await requireTenantMultiBranchEntitlement(access.tenantId);
        const { error } = await supabaseAdmin().rpc("powerhub_assign_existing_staff", {
          p_tenant_id: access.tenantId, p_site_id: input.siteId, p_actor_user_id: ctx.user.id, p_target_user_id: input.userId,
          p_role: input.role, p_all_branches: input.allBranches,
        });
        if (error) {
          if (error.message.includes("TARGET_USER_NOT_FOUND")) throw new TRPCError({ code: "NOT_FOUND", message: "الحساب المطلوب غير موجود في Supabase." });
          if (error.message.includes("SUBACCOUNT_ROLE_NOT_ALLOWED")) throw new TRPCError({ code: "FORBIDDEN", message: "هذا الدور غير مسموح للحسابات الفرعية وفق سياسة آدمن المنصة." });
          if (error.message.includes("SUBACCOUNT_LIMIT_REACHED")) { try { await recordSupabaseQuotaAlert({ tenantId: access.tenantId, siteId: input.siteId, userId: ctx.user.id, resource: "platformUser", alertType: "blocked_attempt" }); } catch (alertError) { console.error("[PowerHub] platform user quota alert failed", alertError); } throw new TRPCError({ code: "PRECONDITION_FAILED", message: "وصلت إلى الحد الأقصى للحسابات الفرعية في اشتراكك." }); }
          if (error.message.includes("FIELD_USER_LIMIT_REACHED")) { try { await recordSupabaseQuotaAlert({ tenantId: access.tenantId, siteId: input.siteId, userId: ctx.user.id, resource: "fieldUser", alertType: "blocked_attempt" }); } catch (alertError) { console.error("[PowerHub] field user quota alert failed", alertError); } throw new TRPCError({ code: "PRECONDITION_FAILED", message: "وصلت إلى الحد الأقصى لمستخدمي تطبيق إدخال قراءة العداد في باقتك." }); }
          if (error.message.includes("STAFF_ASSIGNMENT_FORBIDDEN")) throw new TRPCError({ code: "FORBIDDEN", message: "لا تملك صلاحية تعيين الحسابات الفرعية." });
          if (error.message.includes("TENANT_PLAN_NOT_FOUND")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "لا توجد باقة صالحة لمساحة صاحب المولد." });
          if (error.message.includes("SITE_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "الفرع غير موجود ضمن مساحة صاحب المولد." });
          throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تعيين الحساب الفرعي في Supabase." });
        }
        return { success: true };
      }),
    create: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(), email: z.string().email(),
      name: z.string().trim().min(2).max(160),
      temporaryPassword: z.string().min(8).max(128),
      role: z.enum(["manager", "accountant", "collector", "technician", "viewer"]),
      allBranches: z.boolean().default(false),
      permissions: z.array(z.enum(Object.keys(powerCapabilityLabels) as [PowerCapability, ...PowerCapability[]])).optional(),
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      if(input.allBranches) await requireTenantMultiBranchEntitlement(access.tenantId);
      const admin = supabaseAdmin();
      if (input.permissions !== undefined) {
        const { data: denied, error: policyError } = await admin.from("platform_role_policies")
          .select("capability").eq("role", "owner").eq("is_allowed", false);
        if (policyError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من سياسة صلاحيات المالك." });
        const allowed = access.permissions.filter((capability) =>
          !(denied ?? []).some((row) => row.capability === capability));
        if (!permissionsAreDelegable(input.permissions, allowed)) {
          throw new TRPCError({ code: "FORBIDDEN", message: "تتضمن الصلاحيات المختارة صلاحية غير متاحة للمالك أو مخصصة لإدارة الحساب." });
        }
      }
      const email = input.email.trim().toLowerCase();
      const { data: existingUser } = await admin.from("users").select("id, auth_user_id, email").eq("email", email).maybeSingle();
      if (existingUser) throw new TRPCError({ code: "CONFLICT", message: "البريد الإلكتروني مستخدم بالفعل. استخدم حسابًا موجودًا للتعيين بدل إنشاء حساب جديد." });

      // Do not create an Auth identity if the staff assignment RPC is
      // undiscoverable in PostgREST. This negative-ID probe does not write.
      try {
        await assertStaffAssignmentRpcAvailable(admin, {
          tenantId: access.tenantId, siteId: input.siteId, actorUserId: ctx.user.id,
          role: input.role, allBranches: input.allBranches,
          permissions: input.permissions,
        });
      } catch {
        throw new TRPCError({
          code: "PRECONDITION_FAILED",
          message: "خدمة تعيين الحسابات الفرعية غير جاهزة في قاعدة البيانات؛ لم يُنشأ أي حساب. حاول لاحقًا أو راجع الإدارة.",
        });
      }

      const { data: authData, error: authError } = await admin.auth.admin.createUser({
        email,
        password: input.temporaryPassword,
        email_confirm: true,
        user_metadata: { name: input.name.trim(), must_change_password: true },
      });
      if (authError || !authData.user) {
        throw new TRPCError({ code: authError?.status === 422 ? "CONFLICT" : "BAD_REQUEST", message: authError?.message || "تعذر إنشاء حساب Supabase Auth." });
      }

      let assignmentMayHaveCommitted = false;
      try {
        // Staff creation uses the same explicit Auth-to-public.users bootstrap model
        // as auth.me and generator-owner provisioning; no auth.users trigger exists.
        const profileUserId = await createNewStaffProfile(admin, {
          authUserId: authData.user.id,
          email,
          name: input.name,
        });
        // A network failure or malformed success response does not prove rollback.
        assignmentMayHaveCommitted = true;
        const { data, error } = await admin.rpc(
          input.permissions === undefined ? "powerhub_assign_existing_staff" : "powerhub_assign_existing_staff_with_permissions",
          {
            p_tenant_id: access.tenantId,
            p_site_id: input.siteId,
            p_actor_user_id: ctx.user.id,
            p_target_user_id: profileUserId,
            p_role: input.role,
            p_all_branches: input.allBranches,
            ...(input.permissions === undefined ? {} : { p_permissions: input.permissions }),
          },
        );
        if (error || !data?.[0]) {
          // Only a definitive server-side SQL rejection proves this
          // assignment transaction rolled back and makes deletion eligible.
          if (error && isDefinitivePostgresRpcFailure(error)) {
            assignmentMayHaveCommitted = false;
          }
          const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
          if (errorText.includes("SUBACCOUNT_ROLE_NOT_ALLOWED")) throw new TRPCError({ code: "FORBIDDEN", message: "هذا الدور غير مسموح للحسابات الفرعية وفق سياسة آدمن المنصة." });
          if (errorText.includes("SUBACCOUNT_LIMIT_REACHED")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "وصلت إلى الحد الأقصى للحسابات الفرعية في اشتراكك." });
          if (errorText.includes("FIELD_USER_LIMIT_REACHED")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "وصلت إلى الحد الأقصى لمستخدمي تطبيق إدخال قراءة العداد في باقتك." });
          if (errorText.includes("SITE_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "الفرع غير موجود ضمن مساحة صاحب المولد." });
          throw new Error(error?.message || "تعذر تعيين الحساب الفرعي في Supabase.");
        }
        return { success: true, userId: profileUserId, profileId: Number(data[0].profile_id) };
      } catch (error) {
        // A transport failure may arrive while the SQL call is still running:
        // checking for a membership *now* cannot rule out a later commit.
        // Keep Auth and its application profile for audited reconciliation.
        if (assignmentMayHaveCommitted) {
          throw new TRPCError({
            code: "PRECONDITION_FAILED",
            message: "نتيجة تعيين الحساب غير مؤكدة؛ احتُفظ بالحساب للمراجعة، ولا تُعِد إنشاءه قبل التحقق من سجل التدقيق.",
          });
        }
        // A definite PostgreSQL rejection or pre-assignment failure is safe
        // to compensate only after checking that no links were committed.
        try {
          await compensateUnassignedStaffAuth(admin, {
            authUserId: authData.user.id,
            tenantId: access.tenantId,
          });
        } catch (recoveryError) {
          console.error("[PowerHub] staff Auth compensation requires reconciliation", {
            reason: recoveryError instanceof StaffAuthRecoveryRequired
              ? recoveryError.reason : "UNVERIFIED_DATABASE_STATE",
          });
          throw new TRPCError({
            code: "PRECONDITION_FAILED",
            message: "تعذر تأكيد نتيجة إنشاء الحساب الفرعي أو التراجع عنها؛ راجع الحسابات وسجل التدقيق قبل إعادة المحاولة.",
          });
        }
        if (error instanceof TRPCError) throw error;
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر إكمال إنشاء الحساب الفرعي؛ تم التراجع عن حساب Auth غير المعيّن." });
      }
    }),
    activity: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), userId: z.number().int().positive() })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      const { data, error } = await supabaseAdmin().from("audit_logs").select("id, action, entity_type, created_at, metadata, after_data")
        .eq("tenant_id", access.tenantId).eq("site_id", input.siteId).eq("user_id", input.userId).order("created_at", { ascending: false }).limit(15);
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل سجل نشاط الحساب الفرعي من Supabase." });
      return (data ?? []).map((entry) => ({ id: Number(entry.id), action: entry.action, entityType: entry.entity_type, createdAt: new Date(entry.created_at), metadata: entry.metadata, afterData: entry.after_data }));
    }),
    resetPassword: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), profileId: z.number().int().positive() })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      const admin = supabaseAdmin();
      const { data: intent, error: beginError } = await admin.rpc("powerhub_staff_reset_password_begin", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_actor_user_id: ctx.user.id, p_profile_id: input.profileId,
      });
      if (beginError || !intent?.[0]) {
        const text = `${beginError?.code ?? ""} ${beginError?.message ?? ""}`;
        if (text.includes("RESET_ALREADY_PENDING")) throw new TRPCError({ code: "CONFLICT", message: "يوجد طلب إعادة تعيين جارٍ لهذا الحساب." });
        if (text.includes("STAFF_PROFILE_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "الحساب الفرعي غير موجود ضمن نطاقك." });
        if (text.includes("STAFF_PASSWORD_RESET_FORBIDDEN")) throw new TRPCError({ code: "FORBIDDEN", message: "لا تملك صلاحية إعادة تعيين كلمة مرور هذا الحساب." });
        if (text.includes("STAFF_AUTH_USER_MISSING")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "هذا الحساب غير مرتبط بـSupabase Auth." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر إنشاء طلب إعادة تعيين كلمة المرور." });
      }

      const row = intent[0] as { intent_id: number; auth_user_id: string; target_user_id: number; expires_at: string };
      const temporaryPassword = `Ph!${crypto.randomBytes(10).toString("base64url")}`;
      let authSucceeded = false;
      try {
        const { error: authError } = await admin.auth.admin.updateUserById(row.auth_user_id, { password: temporaryPassword, user_metadata: { must_change_password: true } });
        if (authError) throw authError;
        authSucceeded = true;
        const { data: completed, error: completeError } = await admin.rpc("powerhub_staff_reset_password_complete", {
          p_tenant_id: access.tenantId, p_site_id: input.siteId, p_actor_user_id: ctx.user.id, p_intent_id: row.intent_id, p_success: true,
        });
        if (completeError || !completed?.[0] || completed[0].status !== "completed") {
          throw new Error(completeError?.message || "تعذر إتمام إعادة تعيين كلمة المرور.");
        }
        return { success: true, temporaryPassword, expiresAt: row.expires_at, userId: Number(row.target_user_id) };
      } catch (error) {
        try {
          await admin.rpc("powerhub_staff_reset_password_complete", {
            p_tenant_id: access.tenantId, p_site_id: input.siteId, p_actor_user_id: ctx.user.id, p_intent_id: row.intent_id, p_success: false,
          });
        } catch {
          // Preserve the original Auth result while keeping the intent best-effort reconciled.
        }
        if (!authSucceeded) {
          throw new TRPCError({ code: "BAD_REQUEST", message: error instanceof Error ? error.message : "تعذر تحديث كلمة مرور Supabase Auth." });
        }
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تم تحديث Auth لكن تعذر إتمام سجل العملية؛ راجع سجل التدقيق قبل إعادة المحاولة." });
      }
    }),
    suspend: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), profileId: z.number().int().positive(), startsAt: z.string().datetime(), endsAt: z.string().datetime() })).mutation(async ({ ctx, input }) => {
      const startsAt = new Date(input.startsAt); const endsAt = new Date(input.endsAt);
      if (endsAt <= startsAt) throw new TRPCError({ code: "BAD_REQUEST", message: "يجب أن يكون تاريخ نهاية التوقيف بعد تاريخ البداية." });
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      const { data, error } = await supabaseAdmin().rpc("powerhub_update_staff_profile_status", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_actor_user_id: ctx.user.id, p_profile_id: input.profileId,
        p_operation: "suspend", p_suspension_started_at: startsAt.toISOString(), p_suspension_ends_at: endsAt.toISOString(), p_is_active: null,
      });
      if (error) {
        if (error.message.includes("STAFF_PROFILE_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "الحساب الفرعي غير موجود ضمن نطاقك." });
        if (error.message.includes("INVALID_SUSPENSION_WINDOW")) throw new TRPCError({ code: "BAD_REQUEST", message: "يجب أن يكون تاريخ نهاية التوقيف بعد تاريخ البداية." });
        if (error.message.includes("STAFF_STATUS_MANAGEMENT_FORBIDDEN")) throw new TRPCError({ code: "FORBIDDEN", message: "لا تملك صلاحية توقيف الحسابات الفرعية." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر توقيف الحساب الفرعي في Supabase." });
      }
      return { success: true, suspensionEndsAt: data?.[0]?.suspension_ends_at ? new Date(data[0].suspension_ends_at) : endsAt };
    }),
    clearSuspension: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), profileId: z.number().int().positive() })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      const { error } = await supabaseAdmin().rpc("powerhub_update_staff_profile_status", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_actor_user_id: ctx.user.id, p_profile_id: input.profileId,
        p_operation: "clear_suspension", p_suspension_started_at: null, p_suspension_ends_at: null, p_is_active: null,
      });
      if (error) {
        if (error.message.includes("STAFF_PROFILE_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "الحساب الفرعي غير موجود ضمن نطاقك." });
        if (error.message.includes("STAFF_STATUS_MANAGEMENT_FORBIDDEN")) throw new TRPCError({ code: "FORBIDDEN", message: "لا تملك صلاحية إدارة توقيف الحسابات الفرعية." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر رفع توقيف الحساب الفرعي في Supabase." });
      }
      return { success: true };
    }),
    archive: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), profileId: z.number().int().positive() })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      const { data, error } = await supabaseAdmin().rpc("powerhub_update_staff_profile_status", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_actor_user_id: ctx.user.id, p_profile_id: input.profileId,
        p_operation: "archive", p_suspension_started_at: null, p_suspension_ends_at: null, p_is_active: false,
      });
      if (error) {
        const text = error.message ?? "";
        if (text.includes("STAFF_PROFILE_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "الحساب الفرعي غير موجود ضمن نطاقك." });
        if (text.includes("OWNER_PROFILE_PROTECTED")) throw new TRPCError({ code: "FORBIDDEN", message: "لا يمكن أرشفة حساب المالك." });
        if (text.includes("STAFF_STATUS_MANAGEMENT_FORBIDDEN")) throw new TRPCError({ code: "FORBIDDEN", message: "لا تملك صلاحية أرشفة الحسابات الفرعية." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر أرشفة الحساب الفرعي في Supabase." });
      }
      return { success: true, archivedAt: data?.[0]?.archived_at ? new Date(data[0].archived_at) : new Date() };
    }),
    restore: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), profileId: z.number().int().positive() })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      const { data, error } = await supabaseAdmin().rpc("powerhub_update_staff_profile_status", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_actor_user_id: ctx.user.id, p_profile_id: input.profileId,
        p_operation: "restore", p_suspension_started_at: null, p_suspension_ends_at: null, p_is_active: true,
      });
      if (error) {
        const text = error.message ?? "";
        if (text.includes("STAFF_PROFILE_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "الحساب المؤرشف غير موجود ضمن نطاقك." });
        if (text.includes("FIELD_USER_LIMIT_REACHED") || text.includes("SUBACCOUNT_LIMIT_REACHED")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "لا يمكن استعادة الحساب لأن الحصة المسموح بها لنوع الحساب ممتلئة. حرّر حصة أولاً ثم أعد المحاولة." });
        if (text.includes("FIELD_USERS_FEATURE_DISABLED") || text.includes("PLATFORM_USERS_FEATURE_DISABLED")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "ميزة نوع الحساب غير مفعلة حالياً من إدارة PowerHub." });
        if (text.includes("STAFF_STATUS_MANAGEMENT_FORBIDDEN")) throw new TRPCError({ code: "FORBIDDEN", message: "لا تملك صلاحية استعادة الحسابات الفرعية." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر استعادة الحساب الفرعي من Supabase." });
      }
      return { success: true, isActive: Boolean(data?.[0]?.is_active), archivedAt: data?.[0]?.archived_at ? new Date(data[0].archived_at) : null };
    }),
    setActive: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), profileId: z.number().int().positive(), isActive: z.boolean() })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      const { error } = await supabaseAdmin().rpc("powerhub_update_staff_profile_status", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_actor_user_id: ctx.user.id, p_profile_id: input.profileId,
        p_operation: "set_active", p_suspension_started_at: null, p_suspension_ends_at: null, p_is_active: input.isActive,
      });
      if (error) {
        if (error.message.includes("STAFF_PROFILE_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "الحساب الفرعي غير موجود ضمن نطاقك." });
        if (error.message.includes("STAFF_STATUS_MANAGEMENT_FORBIDDEN")) throw new TRPCError({ code: "FORBIDDEN", message: "لا تملك صلاحية تفعيل أو تعطيل الحسابات الفرعية." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحديث حالة الحساب الفرعي في Supabase." });
      }
      return { success: true, isActive: input.isActive };
    }),
  }),
  subscription: router({
    ownerRenewalStatus: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const admin = supabaseAdmin();
      // Resolve the requested site and owner membership directly so this read-only
      // status remains visible even when an expired subscription gates normal workspace APIs.
      const { data: site, error: siteError } = await admin.from("sites")
        .select("id, tenant_id").eq("id", input.siteId).maybeSingle();
      if (siteError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحديد مساحة الاشتراك." });
      if (!site) throw new TRPCError({ code: "NOT_FOUND", message: "الفرع غير موجود." });
      const { data: membership, error: membershipError } = await admin.from("tenant_members")
        .select("role").eq("tenant_id", Number(site.tenant_id)).eq("user_id", ctx.user.id)
        .eq("is_active", true).eq("membership_status", "active")
        .or(activeTenantMembershipOrFilter()).maybeSingle();
      if (membershipError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من عضوية مساحة الاشتراك." });
      if (membership?.role !== "owner") return { isOwner: false as const, subscription: null };
      const { data: row, error } = await admin.from("tenant_subscriptions")
        .select("package_code, status, billing_cycle, started_at, ends_at, auto_renew, read_only_until, renewal_count")
        .eq("tenant_id", Number(site.tenant_id))
        .order("created_at", { ascending: false }).order("id", { ascending: false }).limit(1).maybeSingle();
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل تاريخ انتهاء الاشتراك." });
      if (!row) return { isOwner: true as const, subscription: null };
      return {
        isOwner: true as const,
        subscription: {
          packageCode: String(row.package_code ?? ""),
          status: String(row.status ?? "unknown"),
          billingCycle: row.billing_cycle ? String(row.billing_cycle) : null,
          startedAt: row.started_at ? new Date(row.started_at) : null,
          endsAt: row.ends_at ? new Date(row.ends_at) : null,
          autoRenew: Boolean(row.auto_renew),
          readOnlyUntil: row.read_only_until ? new Date(row.read_only_until) : null,
          renewalCount: Number(row.renewal_count ?? 0),
        },
      };
    }),
    currentUpgradeRequest: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"]);
      const { data, error } = await supabaseAdmin().from("subscription_upgrade_requests")
        .select("id, current_package_code, requested_package_code, status, note, created_at, reviewed_at")
        .eq("tenant_id", access.tenantId)
        .order("created_at", { ascending: false })
        .limit(1)
        .maybeSingle();
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل طلب ترقية الباقة من Supabase." });
      if (!data) return null;
      return {
        id: Number(data.id),
        currentPackageCode: data.current_package_code,
        requestedPackageCode: data.requested_package_code,
        status: data.status,
        note: data.note,
        createdAt: new Date(data.created_at),
        reviewedAt: data.reviewed_at ? new Date(data.reviewed_at) : null,
      };
    }),
    currentAddonRequests: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"]);
      const { data, error } = await supabaseAdmin().from("tenant_addon_requests")
        .select("id, addon_code, quantity, status, duration_days, starts_at, ends_at, created_at, reviewed_at")
        .eq("tenant_id", access.tenantId)
        .in("status", ["pending", "reviewing", "approved"])
        .order("created_at", { ascending: false })
        .limit(100);
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل طلبات الإضافات من Supabase." });
      return (data ?? []).map((row:any) => ({
        id: Number(row.id),
        addonCode: row.addon_code,
        quantity: Number(row.quantity),
        status: row.status,
        durationDays: Number(row.duration_days ?? 30),
        startsAt: row.starts_at ? new Date(row.starts_at) : null,
        endsAt: row.ends_at ? new Date(row.ends_at) : null,
        createdAt: new Date(row.created_at),
        reviewedAt: row.reviewed_at ? new Date(row.reviewed_at) : null,
      }));
    }),
    requestUpgrade: protectedProcedure.input(siteScoped.extend({ requestedPackageCode: z.string().trim().min(2).max(80).regex(/^[a-z0-9][a-z0-9_-]*$/) })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageSubscribers");
      const { data, error } = await supabaseAdmin().rpc("powerhub_request_subscription_upgrade", { p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_requested_package_code: input.requestedPackageCode });
      const result = (data as Array<{ request_id: number | string; requested_package_code: string; already_requested: boolean }> | null)?.[0];
      if (!error && result?.request_id) return { id: Number(result.request_id), requestedPackageCode: result.requested_package_code, alreadyRequested: result.already_requested };
      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (errorText.includes("NO_QUOTA_LIMIT_REACHED")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "لم يصل أي مورد إلى حد الباقة بعد." });
      if (errorText.includes("REQUESTED_PACKAGE_NOT_HIGHER")) throw new TRPCError({ code: "BAD_REQUEST", message: "اختر باقة أعلى من باقتك الحالية." });
      if (errorText.includes("TENANT_PACKAGE_NOT_FOUND")) throw new TRPCError({ code: "NOT_FOUND", message: "تعذر تحديد باقة مساحة صاحب المولد." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر إنشاء طلب ترقية الباقة في Supabase." });
    }),
    requestAddon: protectedProcedure.input(siteScoped.extend({
      addonCode: z.enum(["fieldUser", "platformUser", "subscribers50", "branch", "sms"]),
      quantity: z.number().int().positive().max(10000000).default(1),
      note: z.string().trim().max(500).optional(),
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageSubscribers");
      const { data, error } = await supabaseAdmin().rpc("powerhub_request_tenant_addon", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id,
        p_addon_code: input.addonCode, p_quantity: input.quantity, p_note: input.note ?? null,
      });
      if (!error && data?.[0]?.request_id) return { id: Number(data[0].request_id), addonCode: data[0].addon_code, quantity: Number(data[0].quantity), alreadyRequested: Boolean(data[0].already_requested) };
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر إرسال طلب الإضافة إلى إدارة المنصة." });
    }),
  }),
  subscriberPortal: router({
    list: publicProcedure.query(async () => {
      const { data, error } = await supabaseAdmin().rpc("powerhub_subscriber_portal_list");
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل بوابات المشتركين من Supabase." });
      return Promise.all(((data ?? []) as Array<{ portal_code: string; display_name: string | null; primary_color: string; accent_color: string; site_name: string; city: string | null; logo_key: string | null }>).map(async (portal) => ({
        portalCode: portal.portal_code,
        displayName: portal.display_name,
        primaryColor: portal.primary_color,
        accentColor: portal.accent_color,
        siteName: portal.site_name,
        city: portal.city,
        logoUrl: portal.logo_key ? await storageGetSignedUrl(portal.logo_key) : null,
      })));
    }),
    theme: publicProcedure.input(z.object({ portalCode: portalCodeInput })).query(async ({ input }) => {
      const portal = await getEnabledPortal(input.portalCode);
      return {
        portalCode: portal.portalCode,
        displayName: portal.displayName || portal.siteName,
        primaryColor: portal.primaryColor,
        accentColor: portal.accentColor,
        city: portal.city,
        logoUrl: portal.logoUrl,
      };
    }),
    lookup: publicProcedure.input(subscriberPortalLookupInput).query(async ({ input }) => {
      const { portal, subscriber, invoices: subscriberInvoices, payments: completedPayments } = await getVerifiedPortalSubscriber(input);
      const portalTenant = await supabaseAdmin().from("site_portal_settings").select("tenant_id").eq("portal_code", input.portalCode).eq("is_enabled", true).maybeSingle();
      if (portalTenant.error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من إعدادات بوابة الاستعلام." });
      let paymentDocumentationAvailable = false;
      if (portalTenant.data?.tenant_id) {
        const feature = await supabaseAdmin().rpc("powerhub_payment_documentation_access", { p_tenant_id: Number(portalTenant.data.tenant_id) });
        if (feature.error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من إتاحة توثيق الدفع." });
        paymentDocumentationAvailable = Boolean(feature.data?.[0]?.allowed);
      }
      const currentPeriod = new Date().toISOString().slice(0, 7);
      const currentInvoice = subscriberInvoices.find((invoice) => invoice.billingPeriod === currentPeriod);
      const outstandingBalance = subscriberInvoices.reduce((total, invoice) => total + Number(invoice.balanceDue || 0), 0);
      return {
        portal: {
          portalCode: portal.portalCode,
          displayName: portal.displayName,
          primaryColor: portal.primaryColor,
          accentColor: portal.accentColor,
          city: portal.city,
          logoUrl: portal.logoKey ? await storageGetSignedUrl(portal.logoKey) : null,
        },
        subscriber: {
          subscriberNo: subscriber.subscriberNo,
          fullName: subscriber.fullName,
          phone: subscriber.phone,
          address: subscriber.address,
          subscriptionType: subscriber.subscriptionType,
          serviceStatus: subscriber.serviceStatus,
          joinedAt: subscriber.joinedAt,
        },
        summary: {
          outstandingBalance,
          currentConsumptionKwh: Number(currentInvoice?.consumptionKwh || 0),
          currentInvoiceStatus: currentInvoice?.status || null,
          lastPayment: completedPayments[0] || null,
        },
        invoices: subscriberInvoices.map((invoice) => ({
          invoiceNo: invoice.invoiceNo,
          billingPeriod: invoice.billingPeriod,
          issueDate: invoice.issueDate,
          dueDate: invoice.dueDate,
          consumptionKwh: Number(invoice.consumptionKwh),
          totalAmount: Number(invoice.totalAmount),
          paidAmount: Number(invoice.paidAmount),
          balanceDue: Number(invoice.balanceDue),
          status: invoice.status,
        })),
        consumptionHistory: subscriberInvoices.slice(0, 6).reverse().map((invoice) => ({ period: invoice.billingPeriod, consumptionKwh: Number(invoice.consumptionKwh) })),
        payments: completedPayments.map((payment) => ({ ...payment, amount: Number(payment.amount) })),
        paymentDocumentationAvailable,
      };
    }),
    shareInvoice: publicProcedure.input(subscriberPortalLookupInput.extend({ invoiceNo: z.string().trim().min(1).max(60) })).mutation(async ({ input }) => {
      // The service-only database function revalidates the portal, normalized
      // subscriber phone, invoice scope, effective feature entitlement and
      // current outstanding balance before creating a public payment link.
      const token = generateInvoiceShareToken();
      const { data, error } = await supabaseAdmin().rpc("powerhub_create_portal_invoice_share_link", {
        p_portal_code: input.portalCode,
        p_subscriber_no: input.subscriberNo,
        p_phone: input.phone,
        p_invoice_no: input.invoiceNo,
        p_token_hash: hashInvoiceShareToken(token),
        p_token_preview: token.slice(0, 8),
      });
      if (!error && data?.[0]?.share_link_id) return { path: `/invoice/${token}` };
      const text = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (text.includes("PAYMENT_DOCUMENTATION_NOT_AVAILABLE")) {
        throw new TRPCError({ code: "FORBIDDEN", message: "ميزة توثيق الدفع الإلكتروني غير مفعلة لهذا الاشتراك." });
      }
      if (text.includes("INVOICE_ALREADY_PAID")) {
        throw new TRPCError({ code: "BAD_REQUEST", message: "هذه الفاتورة مسددة بالكامل." });
      }
      if (text.includes("PORTAL_INVOICE_NOT_FOUND") || text.includes("PORTAL_NOT_AVAILABLE")) {
        throw new TRPCError({ code: "NOT_FOUND", message: "تعذر التحقق من الفاتورة أو بيانات المشترك." });
      }
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تجهيز رابط آمن لتوثيق الدفع." });
    }),
    invoice: publicProcedure.input(subscriberPortalLookupInput.extend({ invoiceNo: z.string().trim().min(1).max(60) })).query(async ({ input }) => {
      const { portal, subscriber, invoice, lines } = await getVerifiedPortalInvoice(input);
      return {
        portal,
        subscriber,
        invoice: {
          invoiceNo: invoice.invoiceNo,
          billingPeriod: invoice.billingPeriod,
          issueDate: invoice.issueDate,
          dueDate: invoice.dueDate,
          previousReading: Number(invoice.previousReading || 0),
          currentReading: Number(invoice.currentReading || 0),
          consumptionKwh: Number(invoice.consumptionKwh),
          pricePerKwh: Number(invoice.pricePerKwh),
          fixedFee: Number(invoice.fixedFee),
          taxAmount: Number(invoice.taxAmount),
          discountAmount: Number(invoice.discountAmount),
          totalAmount: Number(invoice.totalAmount),
          paidAmount: Number(invoice.paidAmount),
          balanceDue: Number(invoice.balanceDue),
          status: invoice.status,
        },
        lines: lines.map((line) => ({ ...line, quantity: Number(line.quantity), unitPrice: Number(line.unitPrice), amount: Number(line.amount) })),
      };
    }),
    settings: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"]);
      const admin = supabaseAdmin();
      const [site, settingResult, logoAccessResult] = await Promise.all([
        getSupabaseSite(input.siteId),
        admin.from("site_portal_settings").select("site_id, tenant_id, portal_code, display_name, primary_color, accent_color, is_enabled, logo_key").eq("site_id", input.siteId).eq("tenant_id", access.tenantId).maybeSingle(),
        admin.rpc("powerhub_subscriber_portal_logo_access", { p_tenant_id: access.tenantId }),
      ]);
      if (settingResult.error || logoAccessResult.error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل إعدادات بوابة المشتركين من Supabase." });
      const logoAccess = (logoAccessResult.data as Array<{ allowed: boolean; policy: string; package_code: string | null; entitlement_enabled: boolean }> | null)?.[0];
      const setting = settingResult.data;
      const logoUrl = setting?.logo_key && logoAccess?.allowed ? await storageGetSignedUrl(setting.logo_key) : null;
      return setting ? {
        siteId: Number(setting.site_id), tenantId: Number(setting.tenant_id), portalCode: setting.portal_code,
        displayName: setting.display_name, primaryColor: setting.primary_color, accentColor: setting.accent_color, isEnabled: setting.is_enabled,
        logoUrl, logoConfigured: Boolean(setting.logo_key), logoFeatureAllowed: Boolean(logoAccess?.allowed), logoPolicy: logoAccess?.policy ?? "not_included",
        packageCode: logoAccess?.package_code ?? null, logoEntitlementEnabled: Boolean(logoAccess?.entitlement_enabled),
      } : {
        siteId: site.id, tenantId: site.tenantId, portalCode: site.code.toLowerCase(), displayName: site.name,
        primaryColor: "#0D1117", accentColor: "#F5B800", isEnabled: true,
        logoUrl: null, logoConfigured: false, logoFeatureAllowed: Boolean(logoAccess?.allowed), logoPolicy: logoAccess?.policy ?? "not_included",
        packageCode: logoAccess?.package_code ?? null, logoEntitlementEnabled: Boolean(logoAccess?.entitlement_enabled),
      };
    }),
    uploadLogo: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      logoData: z.string().min(100).max(4_500_000),
      logoMime: z.enum(["image/png", "image/jpeg", "image/webp"]),
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"]);
      const admin = supabaseAdmin();
      const { data: featureData, error: featureError } = await admin.rpc("powerhub_subscriber_portal_logo_access", { p_tenant_id: access.tenantId });
      if (featureError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من إتاحة ميزة شعار بوابة الاستعلام." });
      const feature = (featureData as Array<{ allowed: boolean; policy: string }> | null)?.[0];
      if (!feature?.allowed) throw new TRPCError({ code: "FORBIDDEN", message: feature?.policy === "addon" ? "ميزة الشعار إضافة غير مفعلة لهذا الاشتراك من إدارة المنصة." : "ميزة شعار بوابة الاستعلام غير متاحة ضمن اشتراكك الحالي." });
      const bytes = Buffer.from(input.logoData, "base64");
      if (!bytes.length || bytes.length > 3 * 1024 * 1024) throw new TRPCError({ code: "BAD_REQUEST", message: "يجب ألا يتجاوز حجم الشعار 3 ميغابايت." });
      const extension = input.logoMime === "image/png" ? "png" : input.logoMime === "image/jpeg" ? "jpg" : "webp";
      const uploaded = await storagePut(`tenant-portal-branding/${access.tenantId}/logo-${Date.now()}.${extension}`, bytes, input.logoMime);
      try {
        const { data, error } = await admin.rpc("powerhub_update_site_portal_logo", { p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_logo_key: uploaded.key });
        if (error) throw error;
        const row = (data as Array<{ logo_key: string | null; previous_logo_key: string | null }> | null)?.[0];
        if (!row) throw new Error("EMPTY_LOGO_RESULT");
        if (row.previous_logo_key && row.previous_logo_key !== uploaded.key) await storageRemove(row.previous_logo_key).catch(() => undefined);
        return { success: true, logoUrl: await storageGetSignedUrl(uploaded.key) };
      } catch (error) {
        await storageRemove(uploaded.key).catch(() => undefined);
        const message = error instanceof Error ? error.message : "";
        if (message.includes("PORTAL_LOGO_FEATURE_NOT_ALLOWED")) throw new TRPCError({ code: "FORBIDDEN", message: "ميزة شعار بوابة الاستعلام غير متاحة ضمن اشتراكك الحالي." });
        if (message.includes("OWNER_ACCESS_REQUIRED")) throw new TRPCError({ code: "FORBIDDEN", message: "هذه العملية متاحة لمالك مساحة المولد فقط." });
        if (message.includes("SITE_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "المحطة غير موجودة ضمن نطاقك." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر حفظ شعار بوابة الاستعلام." });
      }
    }),
    removeLogo: protectedProcedure.input(siteScoped).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"]);
      const admin = supabaseAdmin();
      const { data, error } = await admin.rpc("powerhub_update_site_portal_logo", { p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_logo_key: null });
      if (error) {
        if (error.message.includes("OWNER_ACCESS_REQUIRED")) throw new TRPCError({ code: "FORBIDDEN", message: "هذه العملية متاحة لمالك مساحة المولد فقط." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر إزالة شعار بوابة الاستعلام." });
      }
      const row = (data as Array<{ previous_logo_key: string | null }> | null)?.[0];
      if (row?.previous_logo_key) await storageRemove(row.previous_logo_key).catch(() => undefined);
      return { success: true };
    }),
    saveSettings: protectedProcedure.input(siteScoped.extend({
      portalCode: z.string().trim().min(2).max(50).regex(/^[a-z0-9]+(?:-[a-z0-9]+)*$/),
      displayName: z.string().trim().min(2).max(160),
      primaryColor: z.string().regex(/^#[0-9a-fA-F]{6}$/),
      accentColor: z.string().regex(/^#[0-9a-fA-F]{6}$/),
      isEnabled: z.boolean(),
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"]);
      const { data, error } = await supabaseAdmin().rpc("powerhub_save_site_portal_settings", {
        p_tenant_id: access.tenantId,
        p_site_id: input.siteId,
        p_user_id: ctx.user.id,
        p_portal_code: input.portalCode,
        p_display_name: input.displayName,
        p_primary_color: input.primaryColor,
        p_accent_color: input.accentColor,
        p_is_enabled: input.isEnabled,
      });
      if (error) {
        if (error.message.includes("PORTAL_CODE_CONFLICT")) throw new TRPCError({ code: "CONFLICT", message: "رمز الرابط مستخدم لمولد آخر. اختر رمزاً مختلفاً." });
        if (error.message.includes("SITE_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "المحطة غير موجودة ضمن نطاقك." });
        if (error.message.includes("INVALID_PORTAL_SETTINGS")) throw new TRPCError({ code: "BAD_REQUEST", message: "إعدادات بوابة المشتركين غير صالحة." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر حفظ إعدادات بوابة المشتركين في Supabase." });
      }
      const portalCode = (data as Array<{ portal_code: string }> | null)?.[0]?.portal_code;
      if (!portalCode) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "لم تُعد دالة البوابة رمز الرابط المحفوظ." });
      return { success: true, portalCode };
    }),
  }),
  sites: router({
    list: protectedProcedure.query(async ({ ctx }) => {
      return listSupabaseAccessibleSites(ctx.user.id, isActivePlatformAdmin(ctx.user));
    }),
    // Entitlement for every authorized tenant role, not just owners. A site
    // count is not evidence that an unlicensed tenant may use multi-site UX.
    multiBranchAccess: protectedProcedure.input(siteScoped).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","collector","technician","viewer"]);
      const admin=supabaseAdmin();
      const [subscription,platformSetting,tenantSetting,activeSites]=await Promise.all([
        admin.from("tenant_subscriptions").select("package_code")
          .eq("tenant_id",access.tenantId).maybeSingle(),
        admin.from("platform_settings").select("is_enabled,value")
          .eq("setting_key","branch_feature").maybeSingle(),
        admin.from("tenant_branch_settings")
          .select("is_enabled_override,max_branches_override,disabled_behavior")
          .eq("tenant_id",access.tenantId).maybeSingle(),
        admin.from("sites").select("id",{count:"exact",head:true})
          .eq("tenant_id",access.tenantId).eq("status","active"),
      ]);
      if(subscription.error || platformSetting.error || tenantSetting.error ||
         activeSites.error || typeof activeSites.count!=="number" ||
         !Number.isSafeInteger(activeSites.count) || activeSites.count<1)
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر التحقق من سياسة الاشتراك؛ تم حجب أدوات تعدد المواقع."});
      const policy=resolveBranchPolicy({
        plan:(subscription.data?.package_code??"basic") as SubscriptionPlan,
        platformSetting:platformSetting.data?
          {isEnabled:platformSetting.data.is_enabled,value:platformSetting.data.value}:null,
        tenantSetting:tenantSetting.data?{
          isEnabledOverride:tenantSetting.data.is_enabled_override,
          maxBranchesOverride:tenantSetting.data.max_branches_override,
          disabledBehavior:tenantSetting.data.disabled_behavior as "read_only"|"suspended",
        }:null,
        currentCount:activeSites.count,
      });
      return {siteId:input.siteId,
        enabled:policy.isEnabled===true && policy.maxBranches>1,
        activeSiteCount:activeSites.count};
    }),
    branchPolicy: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,["owner"]);
      const admin=supabaseAdmin();
      const [subscription,platformSetting,tenantSetting,branchRows]=await Promise.all([
        admin.from("tenant_subscriptions").select("package_code").eq("tenant_id",access.tenantId).maybeSingle(),
        admin.from("platform_settings").select("is_enabled, value").eq("setting_key","branch_feature").maybeSingle(),
        admin.from("tenant_branch_settings").select("is_enabled_override, max_branches_override, disabled_behavior").eq("tenant_id",access.tenantId).maybeSingle(),
        admin.from("sites").select("id").eq("tenant_id",access.tenantId).neq("status","archived"),
      ]);
      if(subscription.error||platformSetting.error||tenantSetting.error||branchRows.error) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر تحميل سياسة الفروع من Supabase."});
      return resolveBranchPolicy({plan:(subscription.data?.package_code??"basic") as SubscriptionPlan,platformSetting:platformSetting.data?{isEnabled:platformSetting.data.is_enabled,value:platformSetting.data.value}:null,tenantSetting:tenantSetting.data?{isEnabledOverride:tenantSetting.data.is_enabled_override,maxBranchesOverride:tenantSetting.data.max_branches_override,disabledBehavior:tenantSetting.data.disabled_behavior as "read_only"|"suspended"}:null,currentCount:(branchRows.data??[]).length});
    }),
    create: protectedProcedure.input(siteInput).mutation(async ({ ctx, input }) => {
      const admin=supabaseAdmin();
      const {data:membership,error:membershipError}=await admin.from("tenant_members").select("tenant_id, role").eq("user_id",ctx.user.id).eq("is_active",true).eq("membership_status","active").eq("role","owner").maybeSingle();
      if(membershipError) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر التحقق من عضوية مالك المولد في Supabase."});
      if(!membership) throw new TRPCError({code:"FORBIDDEN",message:"إنشاء فرع جديد متاح لصاحب مولد لديه مساحة نشطة فقط."});
      const {data,error}=await admin.rpc("powerhub_create_site",{p_tenant_id:Number(membership.tenant_id),p_user_id:ctx.user.id,p_name:input.name,p_code:input.code,p_city:input.city??null,p_address:input.address??null});
      if(error) throw new TRPCError({code:error.message.includes("FEATURE_DISABLED")?"FORBIDDEN":error.message.includes("LIMIT_REACHED")?"PRECONDITION_FAILED":"BAD_REQUEST",message:error.message.includes("FEATURE_DISABLED")?"ميزة تعدد الأفرع غير مفعّلة لحسابك من إدارة المنصة.":error.message.includes("LIMIT_REACHED")?"وصلت إلى الحد الأقصى للأفرع في اشتراكك.":"تعذر إنشاء الفرع في Supabase."});
      const id=Number((data as Array<{site_id:number}>|null)?.[0]?.site_id); if(!id) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"لم تُعد دالة الفروع استجابة صالحة."}); return {id};
    }),
    anomalyAlert: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "collector", "viewer"]);
      const { data, error } = await supabaseAdmin().from("sites")
        .select("anomaly_alert_percent")
        .eq("id", input.siteId)
        .eq("tenant_id", access.tenantId)
        .maybeSingle();
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل إعداد تنبيه الاستهلاك الشاذ من Supabase." });
      if (!data) throw new TRPCError({ code: "NOT_FOUND", message: "الفرع غير موجود." });
      return { anomalyAlertPercent: Number(data.anomaly_alert_percent) };
    }),
    updateAnomalyAlert: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), anomalyAlertPercent: z.number().int().min(10).max(500) })).mutation(async ({ ctx, input }) => {
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,["owner"]);
      const {data,error}=await supabaseAdmin().rpc("powerhub_update_site_anomaly",{p_tenant_id:access.tenantId,p_site_id:input.siteId,p_user_id:ctx.user.id,p_anomaly_alert_percent:input.anomalyAlertPercent});
      if(error || !Number((data as Array<{site_id:number}>|null)?.[0]?.site_id)) throw new TRPCError({code:error?.message.includes("OUT_OF_SCOPE")?"NOT_FOUND":"BAD_REQUEST",message:"تعذر تحديث نسبة تنبيه الاستهلاك الشاذ."});
      return { success: true, anomalyAlertPercent: input.anomalyAlertPercent };
    }),
    invoiceDuePolicy: router({
      get: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
        const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"]);
        const { data, error } = await supabaseAdmin().from("sites")
          .select("invoice_due_hours, invoice_due_days")
          .eq("tenant_id", access.tenantId).eq("id", input.siteId).maybeSingle();
        if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل مدة استحقاق الفاتورة." });
        if (!data) throw new TRPCError({ code: "NOT_FOUND", message: "الفرع غير موجود ضمن مساحة الحساب." });
        const dueHours = Number(data.invoice_due_hours ?? Math.max(1, Math.min(2160, Number(data.invoice_due_days ?? 14) * 24)));
        return { invoiceDueHours: dueHours, invoiceDueDays: Number(data.invoice_due_days ?? Math.ceil(dueHours / 24)) };
      }),
      save: protectedProcedure.input(siteScoped.extend({ invoiceDueHours: z.number().int().min(1).max(2160) })).mutation(async ({ ctx, input }) => {
        const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"]);
        const { data, error } = await supabaseAdmin().rpc("powerhub_save_site_invoice_due_hours", {
          p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_invoice_due_hours: input.invoiceDueHours,
        });
        const row = Array.isArray(data) ? data[0] : data;
        if (error || !Number(row?.invoice_due_hours)) {
          const message = String(error?.message ?? "");
          if (message.includes("SITE_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "الفرع غير موجود ضمن مساحة الحساب." });
          if (message.includes("INVALID_INVOICE_DUE_HOURS")) throw new TRPCError({ code: "BAD_REQUEST", message: "مدة الاستحقاق يجب أن تكون بين ساعة و90 يومًا." });
          if (message.includes("INVOICE_DUE_POLICY_PERMISSION_REQUIRED")) throw new TRPCError({ code: "FORBIDDEN", message: "لا تملك صلاحية تعديل مدة استحقاق الفاتورة." });
          throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر حفظ مدة استحقاق الفاتورة." });
        }
        const savedHours = Number(row.invoice_due_hours);
        return { success: true, invoiceDueHours: savedHours, invoiceDueDays: Math.ceil(savedHours / 24) };
      }),
    }),
    updateBranch: protectedProcedure.input(siteInput.pick({ name: true, city: true, address: true }).extend({ siteId: z.number().int().positive(), status: z.enum(["active", "inactive", "archived"]), invoiceDueDays: z.number().int().min(1).max(90).optional() })).mutation(async ({ ctx, input }) => {
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,["owner"]);
      let invoiceDueDays = input.invoiceDueDays;
      if (invoiceDueDays == null) {
        const { data: current, error: currentError } = await supabaseAdmin().from("sites").select("invoice_due_days").eq("tenant_id", access.tenantId).eq("id", input.siteId).maybeSingle();
        if (currentError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل إعدادات الفرع قبل التحديث." });
        if (!current) throw new TRPCError({ code: "NOT_FOUND", message: "الفرع غير موجود ضمن مساحة الحساب." });
        invoiceDueDays = Number(current.invoice_due_days ?? 14);
      }
      const {data,error}=await supabaseAdmin().rpc("powerhub_update_site",{p_tenant_id:access.tenantId,p_site_id:input.siteId,p_user_id:ctx.user.id,p_name:input.name,p_city:input.city??"",p_address:input.address??"",p_status:input.status,p_invoice_due_days:invoiceDueDays});
      if(error || !Number((data as Array<{site_id:number}>|null)?.[0]?.site_id)) throw new TRPCError({code:error?.message.includes("OUT_OF_SCOPE")?"NOT_FOUND":"BAD_REQUEST",message:"تعذر تحديث بيانات الفرع."});
      return { success: true };
    }),
  }),

  subscribers: router({
    list: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "collector", "viewer"]);
      return listSupabaseSubscribers(input.siteId);
    }),
    directoryPage: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      page: z.number().int().min(1).default(1),
      pageSize: z.number().int().min(1).max(25).default(20),
      search: z.string().trim().max(160).optional(),
      subscriptionType: z.enum(["residential", "commercial", "institution", "mosque"]).optional(),
    })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "collector", "viewer"]);
      return listSupabaseSubscriberDirectoryPage({ ...input, tenantId: access.tenantId });
    }),
    archived: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "collector", "viewer"]);
      const { data, error } = await supabaseAdmin().from("subscribers")
        .select("id, tenant_id, site_id, subscriber_no, full_name, phone, whatsapp_number, address, subscription_type, service_status, archived_at, purge_after_at, created_at, updated_at")
        .eq("tenant_id", access.tenantId).eq("site_id", input.siteId).not("archived_at", "is", null)
        .order("archived_at", { ascending: false });
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل المشتركين المؤرشفين." });
      return (data ?? []).map((row) => ({
        id: Number(row.id), tenantId: Number(row.tenant_id), siteId: Number(row.site_id), subscriberNo: row.subscriber_no,
        fullName: row.full_name, phone: row.phone, whatsappNumber: row.whatsapp_number, address: row.address,
        subscriptionType: row.subscription_type, serviceStatus: row.service_status, archivedAt: new Date(row.archived_at as string),
        purgeAfterAt: row.purge_after_at ? new Date(row.purge_after_at) : null, createdAt: new Date(row.created_at), updatedAt: new Date(row.updated_at),
      }));
    }),
    lifecycle: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      subscriberId: z.number().int().positive(),
      action: z.enum(["suspend","activate","archive","restore"]),
      clientOperationId: z.string().uuid().optional(),
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner","manager","accountant"], "manageSubscribers");
      const { data, error } = await supabaseAdmin().rpc("powerhub_change_subscriber_lifecycle", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id,
        p_subscriber_id: input.subscriberId, p_action: input.action, p_client_operation_id: input.clientOperationId ?? null,
      });
      if (!error) {
        const row = Array.isArray(data) && data.length === 1 ? data[0] : null;
        const subscriberId = row && (typeof row.subscriber_id === "number" || (typeof row.subscriber_id === "string" && /^\d+$/.test(row.subscriber_id))) ? Number(row.subscriber_id) : NaN;
        if (!row || !Number.isSafeInteger(subscriberId) || subscriberId !== input.subscriberId ||
            row.action !== input.action || typeof row.replayed !== "boolean" ||
            !["active", "suspended", "disconnected"].includes(row.service_status)) {
          throw new TRPCError({ code:"INTERNAL_SERVER_ERROR", message:"تعذر تأكيد نتيجة تغيير دورة حياة المشترك. تحقق من حالة العملية قبل إعادة المحاولة." });
        }
        return {
          subscriberId, action: row.action, serviceStatus: row.service_status,
          archivedAt: row.archived_at ? new Date(row.archived_at) : null,
          purgeAfterAt: row.purge_after_at ? new Date(row.purge_after_at) : null,
          replayed: row.replayed,
        };
      }
      const message = String(error?.message ?? "");
      if (message.includes("SUBSCRIBER_FEATURE_DISABLED")) throw new TRPCError({ code:"PRECONDITION_FAILED", message:"استعادة المشترك غير متاحة وفق سياسة الاشتراك الحالية." });
      if (message.includes("SUBSCRIBER_QUOTA_REACHED")) throw new TRPCError({ code:"PRECONDITION_FAILED", message:"لا توجد سعة متاحة في الحصة لاستعادة المشترك." });
      if (message.includes("SUBSCRIBER_ALREADY_ARCHIVED")) throw new TRPCError({ code:"CONFLICT", message:"المشترك مؤرشف بالفعل." });
      if (message.includes("SUBSCRIBER_NOT_ARCHIVED")) throw new TRPCError({ code:"CONFLICT", message:"المشترك ليس مؤرشفة." });
      if (message.includes("SUBSCRIBER_ARCHIVED")) throw new TRPCError({ code:"PRECONDITION_FAILED", message:"المشترك مؤرشف ولا يقبل هذه العملية." });
      if (message.includes("SUBSCRIBER_PURGE_IN_PROGRESS")) throw new TRPCError({ code:"CONFLICT", message:"بدأت عملية الحذف النهائي لهذا المشترك؛ لا يمكن تغيير حالته الآن." });
      if (message.includes("SUBSCRIBER_OUT_OF_SCOPE")) throw new TRPCError({ code:"NOT_FOUND", message:"المشترك غير موجود ضمن الفرع المحدد." });
      throw new TRPCError({ code:"INTERNAL_SERVER_ERROR", message:"تعذر تغيير دورة حياة المشترك." });
    }),
    securityDepositOverview: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"], "viewFinancialReports");
      return getSupabaseSecurityDepositOverview(access.tenantId, input.siteId);
    }),
    securityDepositReceiptAccounts: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "collectPayments");
      return listSecurityDepositReceiveAccounts(access.tenantId, input.siteId, false);
    }),
    securityDepositAccounts: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "collectPayments");
      return listSupabaseCompanyAccounts({ tenantId: access.tenantId, branchId: input.siteId });
    }),
    balanceSnapshot: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      subscriberId: z.number().int().positive(),
    })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteAnyCapability(ctx.user.id, input.siteId, ["collectPayments", "viewFinancialReports"]);
      const { data, error } = await supabaseAdmin().rpc("powerhub_subscriber_balance_snapshot", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_subscriber_id: input.subscriberId,
      });
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل رصيد المشترك الدائن والتأمين." });
      const canViewFinancialReports = access.allowedCapabilities.includes("viewFinancialReports");
      return {
        availableCredit: String(data?.[0]?.available_credit ?? 0),
        securityDeposit: canViewFinancialReports ? String(data?.[0]?.security_deposit ?? 0) : null,
      };
    }),
    accountStatement: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      subscriberId: z.number().int().positive(),
    })).query(async ({ ctx, input }) => {
      await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"], "viewFinancialReports");
      return getSupabaseSubscriberAccountStatement(input.siteId, input.subscriberId);
    }),
    accountStatementHistoryPage: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      subscriberId: z.number().int().positive(),
      section: z.enum(["invoices", "payments", "readings"]),
      cursor: z.string().trim().min(1).max(512).optional(),
      limit: z.number().int().min(1).max(100).default(20),
    })).query(async ({ ctx, input }) => {
      await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"], "viewFinancialReports");
      return listSupabaseSubscriberAccountStatementHistoryPage(input.siteId, input.subscriberId, input.section, input);
    }),
    quota: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "collector", "viewer"]);
      // Use one quota-summary RPC rather than three serial-independent PostgREST queries.
      // The helper retains a narrow compatibility fallback if the new RPC migration
      // is not yet installed; the create RPC remains the atomic enforcement point.
      return getSupabaseOwnerSubscriberQuota(access.tenantId);
    }),
    create: protectedProcedure.input(siteInput.pick({ code: true }).extend({
      siteId: z.number().int().positive(),
      fullName: z.string().min(2).max(180),
      phone: z.string().min(5).max(30),
      whatsappNumber: z.string().min(5).max(30).optional(),
      address: z.string().max(1000).optional(),
      subscriptionType: z.enum(["residential", "commercial", "institution", "mosque"]).default("residential"),
      clientOperationId: z.string().uuid().optional(),
      offlineNumberClaim: z.object({
        grantId: z.string().uuid(),
        deviceId: z.string().uuid(),
        numberValue: z.string().regex(/^[1-9][0-9]{0,5}$/),
        partitionKey: z.literal("global"),
        formattedNumber: z.string().regex(/^SUB-\d{6}$/),
      }).optional(),
      openingReading: z.string().regex(/^\d+(\.\d{1,2})?$/).optional(),
      openingReadingAt: z.string().trim().optional().refine((value) => !value || !Number.isNaN(Date.parse(value)), "تاريخ القراءة الافتتاحية غير صالح."),
      openingReadingApproved: z.boolean().default(false),
      openingReadingImageData: z.string().optional(),
      openingReadingImageMime: z.enum(["image/jpeg", "image/png", "image/webp"]).optional(),
      securityDepositAmount: z.number().positive().max(100000000).refine(hasExactCentPrecision, "مبلغ التأمين يجب ألا يتجاوز منزلتين عشريتين.").optional(),
      securityDepositCompanyAccountId: z.number().int().positive().optional(),
      securityDepositPaymentMethod: z.enum(["cash", "jawwal_pay", "palpay", "bank_of_palestine", "wallet", "bank_transfer", "card"]).optional(),
      securityDepositPaymentNo: z.string().trim().min(3).max(60).optional(),
      securityDepositReferenceNo: z.string().trim().max(120).optional(),
      securityDepositOperationId: z.string().uuid().optional(),
    }).omit({ code: true }).superRefine((input, ctx) => {
      const hasDeposit = input.securityDepositAmount !== undefined;
      const depositFields = [input.securityDepositCompanyAccountId, input.securityDepositPaymentMethod, input.securityDepositPaymentNo, input.securityDepositOperationId];
      if (hasDeposit) {
        if (!input.clientOperationId) ctx.addIssue({ code: z.ZodIssueCode.custom, path: ["clientOperationId"], message: "يتطلب تسجيل التأمين مفتاح عملية ثابتاً." });
        if (depositFields.some((value) => value === undefined)) ctx.addIssue({ code: z.ZodIssueCode.custom, path: ["securityDepositCompanyAccountId"], message: "حدد حساب الإيداع وطريقة الدفع ورقم إيصال التأمين." });
        if (input.securityDepositOperationId === input.clientOperationId) ctx.addIssue({ code: z.ZodIssueCode.custom, path: ["securityDepositOperationId"], message: "يجب أن يختلف مفتاح التأمين عن مفتاح إنشاء المشترك." });
      } else if (depositFields.some((value) => value !== undefined) || input.securityDepositReferenceNo !== undefined) {
        ctx.addIssue({ code: z.ZodIssueCode.custom, path: ["securityDepositAmount"], message: "أدخل مبلغ التأمين قبل تحديد بيانات الإيداع." });
      }
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, createRoles, "manageSubscribers");
      if (input.securityDepositAmount !== undefined) {
        await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "collectPayments");
      }
      const hasSecurityDeposit = input.securityDepositAmount !== undefined;
      const admin = supabaseAdmin();
      // Opening readings establish a baseline and are approved immediately; they do not issue consumption invoices.
      if (input.clientOperationId && !input.offlineNumberClaim) {
        const { data: applied, error: appliedError } = await admin.from("offline_sync_operations")
          .select("tenant_id, site_id, entity_type, operation_type, response, request_fingerprint")
          .eq("user_id", ctx.user.id).eq("client_operation_id", input.clientOperationId).maybeSingle();
        if (appliedError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من مفتاح المزامنة في Supabase." });
        if (applied) {
          if (Number(applied.tenant_id) !== access.tenantId ||
              Number(applied.site_id) !== input.siteId ||
              applied.entity_type !== "subscriber") {
            throw new TRPCError({ code: "CONFLICT", message: "معرّف عملية المزامنة مستخدم ضمن مستأجر أو فرع مختلف." });
          }
          if (applied.operation_type !== "subscriber_create") throw new TRPCError({ code: "CONFLICT", message: "مفتاح عملية المزامنة مستخدم لنوع عملية مختلف." });
          // The composed writer must verify the immutable opening/deposit
          // intent. A journal row proves identity/scope, not payload equality.
          // Retain the legacy plain-create response contract separately.
          if (!hasSecurityDeposit && !input.openingReading && !input.openingReadingAt && !input.openingReadingApproved && !input.openingReadingImageData && !input.openingReadingImageMime) {
            const previous = applied.response as { id: number; subscriberNo: string; referenceNotifications: Array<{ notificationId: number; status: string; error?: string }>; openingReadingId?: number | string | null; securityDepositPaymentId?: number | string | null } | null;
            const fingerprint = applied.request_fingerprint;
            const composed = typeof fingerprint === "string" &&
              (fingerprint.startsWith("subscriber-opening-v1:") || fingerprint.startsWith("subscriber-deposit-v1:"));
            if (composed || previous?.openingReadingId != null || previous?.securityDepositPaymentId != null) {
              throw new TRPCError({ code: "CONFLICT", message: "تختلف بيانات العملية عن العملية الأصلية؛ أعد إرسال بيانات الإنشاء المركبة الأصلية." });
            }
            if (!previous || !Number.isSafeInteger(Number(previous.id)) || Number(previous.id) <= 0 || typeof previous.subscriberNo !== "string" || !previous.subscriberNo.trim()) {
              throw new TRPCError({ code: "CONFLICT", message: "تعذر التحقق من نتيجة العملية السابقة." });
            }
            return { ...previous, replayed: true };
          }
        }
      }
      const quota = await getSupabaseOwnerSubscriberQuota(access.tenantId);
      // The authoritative writer checks capacity after verified replay. Do not reject a replay using an advisory quota snapshot.
      const phone = normalizeInternationalPhone(input.phone);
      const whatsappNumber = input.whatsappNumber ? normalizeInternationalPhone(input.whatsappNumber) : undefined;
      if (Boolean(input.openingReadingImageData) !== Boolean(input.openingReadingImageMime)) throw new TRPCError({ code: "BAD_REQUEST", message: "يجب إرفاق صورة القراءة الافتتاحية ونوعها معًا." });
      if (!input.openingReading && (input.openingReadingImageData || input.openingReadingApproved || input.openingReadingAt)) throw new TRPCError({ code: "BAD_REQUEST", message: "أدخل قيمة القراءة الافتتاحية قبل إضافة صورتها أو اعتمادها." });
      if (input.offlineNumberClaim) {
        const claim = input.offlineNumberClaim;
        if (!input.clientOperationId || input.openingReading || input.openingReadingAt || input.openingReadingApproved || input.openingReadingImageData || input.openingReadingImageMime) {
          throw new TRPCError({ code: "BAD_REQUEST", message: "لا يمكن الجمع بين رقم محجوز دون اتصال وقراءة افتتاحية أو صورة؛ أنشئ المشترك متصلاً لتسجيل القراءة." });
        }
        const rawDeviceId = ctx.req?.headers?.["x-powerhub-device-id"];
        const headerDeviceId = Array.isArray(rawDeviceId) ? rawDeviceId[0] : rawDeviceId;
        if (typeof headerDeviceId !== "string" || !/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(headerDeviceId) || headerDeviceId.toLowerCase() !== claim.deviceId.toLowerCase()) {
          throw new TRPCError({ code: "FORBIDDEN", message: "مطالبة الرقم المحجوز لا تخص جهاز PowerHub الحالي." });
        }
        const expectedNumber = `SUB-${claim.numberValue.padStart(6, "0")}`;
        if (claim.formattedNumber !== expectedNumber) throw new TRPCError({ code: "BAD_REQUEST", message: "صيغة الرقم المحلي المحجوز غير مطابقة." });
        const offlineCreateArgs = {
          p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id,
          p_device_id: headerDeviceId, p_grant_id: claim.grantId, p_number_value: claim.numberValue,
          p_full_name: input.fullName.trim(), p_phone: phone, p_whatsapp_number: whatsappNumber ?? "",
          p_address: input.address?.trim() ?? "", p_subscription_type: input.subscriptionType,
          p_client_operation_id: input.clientOperationId,
        };
        const { data, error } = hasSecurityDeposit
          ? await admin.rpc("powerhub_create_subscriber_with_security_deposit", {
              p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id,
              p_full_name: input.fullName.trim(), p_phone: phone, p_whatsapp_number: whatsappNumber ?? "",
              p_address: input.address?.trim() ?? "", p_subscription_type: input.subscriptionType,
              p_client_operation_id: input.clientOperationId, p_quota_limit: quota.limit,
              p_opening_reading: null, p_opening_reading_at: null, p_opening_image_key: null,
              p_opening_image_hash: null, p_opening_reading_approved: false,
              p_offline_device_id: headerDeviceId, p_offline_grant_id: claim.grantId,
              p_offline_number_value: claim.numberValue,
              p_security_deposit_amount: input.securityDepositAmount,
              p_security_deposit_company_account_id: input.securityDepositCompanyAccountId,
              p_security_deposit_payment_method: input.securityDepositPaymentMethod,
              p_security_deposit_payment_no: input.securityDepositPaymentNo,
              p_security_deposit_reference_no: input.securityDepositReferenceNo ?? null,
              p_security_deposit_operation_id: input.securityDepositOperationId,
            })
          : await admin.rpc("powerhub_create_subscriber_with_offline_number", offlineCreateArgs);
        if (!error) {
          const row = confirmedSubscriberResult(data, {deposit:hasSecurityDeposit,expectedNumber});
          if (!row) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"لم يتأكد إنشاء المشترك؛ احتفظ بالمسودة وأعد المحاولة بنفس معرف العملية."});
          const response = {
            id: Number(row.subscriber_id), subscriberNo: row.subscriber_no,
            referenceNotifications: [] as Array<{ notificationId: number; status: string; error?: string }>,
            replayed: Boolean(row.replayed),
            ...(row.security_deposit_payment_id ? { securityDepositPaymentId: Number(row.security_deposit_payment_id) } : {}),
          };
          if (!row.replayed) {
            try { await recordSupabaseSubscriberQuotaAlert({ tenantId: access.tenantId, siteId: input.siteId, userId: ctx.user.id, quota: { ...quota, currentCount: quota.currentCount + 1, remaining: quota.remaining === null ? null : Math.max(0, quota.remaining - 1) } }); }
            catch (alertError) { console.error("[PowerHub] subscriber quota alert failed after offline creation", alertError); }
          }
          return response;
        }
        const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
        if (errorText.includes("SUBSCRIBER_QUOTA_REACHED")) {
          try { await recordSupabaseSubscriberQuotaAlert({ tenantId: access.tenantId, siteId: input.siteId, userId: ctx.user.id, quota, blockedAttempt: true }); }
          catch (alertError) { console.error("[PowerHub] offline quota blocked-attempt alert failed", alertError); }
          throw new TRPCError({ code: "PRECONDITION_FAILED", message: `وصلت إلى الحد الأقصى للمشتركين في باقتك (${quota.limit}). لا يمكن اعتماد المسودة قبل إضافة سعة أو ترقية الباقة.` });
        }
        if (errorText.includes("SITE_OUT_OF_SCOPE")) throw new TRPCError({ code: "FORBIDDEN", message: "المحطة لا تتبع لمساحة صاحب المولد الحالية." });
        if (errorText.includes("OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH") || errorText.includes("OFFLINE_NUMBER_ALREADY_CLAIMED") || errorText.includes("OFFLINE_NUMBER_CLAIM_MISSING")) {
          throw new TRPCError({ code: "CONFLICT", message: "تعارض الرقم المحجوز مع عملية أخرى؛ أوقفنا المزامنة لمنع تكرار الرقم أو أثره." });
        }
        if (errorText.includes("OFFLINE_NUMBER_") || errorText.includes("OFFLINE_SUBSCRIBER_INPUT_INVALID")) {
          throw new TRPCError({ code: "CONFLICT", message: "لم تعد مطالبة الرقم المحلي صالحة. احتفظنا بالمسودة للمراجعة ولم نعتمدها." });
        }
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر اعتماد مسودة المشترك ذات الرقم المحجوز في Supabase." });
      }
      let openingImageKey: string | undefined;
      let openingImageHash: string | undefined;
      if (input.openingReadingImageData && input.openingReadingImageMime) {
        const imageBytes = Buffer.from(input.openingReadingImageData, "base64");
        if (!imageBytes.length || imageBytes.byteLength > 7 * 1024 * 1024) throw new TRPCError({ code: "PAYLOAD_TOO_LARGE", message: "يجب ألا تتجاوز صورة القراءة الافتتاحية 7 ميغابايت." });
        openingImageHash = createHash("sha256").update(imageBytes).digest("hex");
        const extension = input.openingReadingImageMime === "image/png" ? "png" : input.openingReadingImageMime === "image/webp" ? "webp" : "jpg";
        openingImageKey = (await storagePut(`subscriber-readings/${access.tenantId}/${input.siteId}/${ctx.user.id}/${randomUUID()}.${extension}`, imageBytes, input.openingReadingImageMime)).key;
      }
      const hasOpeningReading = Boolean(input.openingReading || openingImageKey);
      const rpcName = hasOpeningReading ? "powerhub_create_subscriber_with_opening_reading" : "powerhub_create_subscriber";
      const rpcArgs = hasOpeningReading ? {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id,
        p_full_name: input.fullName.trim(), p_phone: phone, p_whatsapp_number: whatsappNumber ?? "", p_address: input.address?.trim() ?? "",
        p_subscription_type: input.subscriptionType, p_client_operation_id: input.clientOperationId ?? null, p_quota_limit: quota.limit,
        p_opening_reading: input.openingReading ? Number(input.openingReading) : null, p_opening_reading_at: input.openingReadingAt ? new Date(input.openingReadingAt).toISOString() : null,
        p_opening_image_key: openingImageKey ?? null, p_opening_image_hash: openingImageHash ?? null, p_opening_reading_approved: Boolean(input.openingReading),
      } : {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id,
        p_full_name: input.fullName.trim(), p_phone: phone, p_whatsapp_number: whatsappNumber ?? "", p_address: input.address?.trim() ?? "",
        p_subscription_type: input.subscriptionType, p_client_operation_id: input.clientOperationId ?? null, p_quota_limit: quota.limit,
      };
      const depositRpcArgs = {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id,
        p_full_name: input.fullName.trim(), p_phone: phone, p_whatsapp_number: whatsappNumber ?? "",
        p_address: input.address?.trim() ?? "", p_subscription_type: input.subscriptionType,
        p_client_operation_id: input.clientOperationId ?? null, p_quota_limit: quota.limit,
        p_opening_reading: input.openingReading ? Number(input.openingReading) : null,
        p_opening_reading_at: input.openingReadingAt ? new Date(input.openingReadingAt).toISOString() : null,
        p_opening_image_key: openingImageKey ?? null, p_opening_image_hash: openingImageHash ?? null,
        p_opening_reading_approved: Boolean(input.openingReading),
        p_offline_device_id: null, p_offline_grant_id: null, p_offline_number_value: null,
        p_security_deposit_amount: input.securityDepositAmount,
        p_security_deposit_company_account_id: input.securityDepositCompanyAccountId,
        p_security_deposit_payment_method: input.securityDepositPaymentMethod,
        p_security_deposit_payment_no: input.securityDepositPaymentNo,
        p_security_deposit_reference_no: input.securityDepositReferenceNo ?? null,
        p_security_deposit_operation_id: input.securityDepositOperationId,
      };
      const { data, error } = hasSecurityDeposit
        ? await admin.rpc("powerhub_create_subscriber_with_security_deposit", depositRpcArgs)
        : await admin.rpc(rpcName, rpcArgs);
      // An ambiguous RPC result cannot prove rollback. Keep the opening image
      // available for reconciliation if the subscriber transaction may have committed.
      if (openingImageKey && (error || !data?.[0])) {
        if (error && isDefinitivePostgresRpcFailure(error)) {
          await storageRemove(openingImageKey).catch(() => undefined);
        } else {
          console.warn("[PowerHub] subscriber creation outcome is indeterminate; retaining opening reading image for reconciliation", {
            errorCode: error?.code ?? "unknown",
          });
        }
      }
      if (!error) {
        const row = confirmedSubscriberResult(data,{deposit:hasSecurityDeposit,opening:hasOpeningReading});
        if (!row) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"لم يتأكد إنشاء المشترك؛ احتفظ بالمسودة وأعد المحاولة بنفس معرف العملية."});
        if (row.replayed && openingImageKey) await storageRemove(openingImageKey).catch(() => undefined);
        let openingReadingId = row.opening_reading_id ? Number(row.opening_reading_id) : undefined;
        let openingReadingStatus = row.opening_reading_status ?? undefined;
        if (row.replayed && !openingReadingId) {
          const { data: replayReading } = await admin
            .from("meter_readings")
            .select("id,status")
            .eq("tenant_id", access.tenantId)
            .eq("subscriber_id", Number(row.subscriber_id))
            .eq("is_opening_baseline", true)
            .order("reading_at", { ascending: true })
            .limit(1)
            .maybeSingle();
          openingReadingId = replayReading?.id ? Number(replayReading.id) : undefined;
          openingReadingStatus = replayReading?.status ?? openingReadingStatus;
        }
        const response = { id: Number(row.subscriber_id), subscriberNo: row.subscriber_no, referenceNotifications: [] as Array<{ notificationId: number; status: string; error?: string }>, replayed: Boolean(row.replayed) };
        if (!row.replayed) {
          try { await recordSupabaseSubscriberQuotaAlert({ tenantId: access.tenantId, siteId: input.siteId, userId: ctx.user.id, quota: { ...quota, currentCount: quota.currentCount + 1, remaining: quota.remaining === null ? null : Math.max(0, quota.remaining - 1) } }); } catch (alertError) { console.error("[PowerHub] subscriber quota alert failed after successful creation", alertError); }
        }
        const withDeposit = row.security_deposit_payment_id ? { ...response, securityDepositPaymentId: Number(row.security_deposit_payment_id) } : response;
        return openingReadingId ? { ...withDeposit, openingReadingId, openingReadingStatus } : withDeposit;
      }
      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (errorText.includes("SUBSCRIBER_QUOTA_REACHED")) {
        try {
          await recordSupabaseSubscriberQuotaAlert({ tenantId: access.tenantId, siteId: input.siteId, userId: ctx.user.id, quota, blockedAttempt: true });
        } catch (alertError) {
          console.error("[PowerHub] subscriber quota blocked-attempt alert failed", alertError);
        }
        throw new TRPCError({ code: "PRECONDITION_FAILED", message: `وصلت إلى الحد الأقصى للمشتركين في باقتك (${quota.limit}). لا يمكن إضافة مشترك جديد قبل إضافة سعة أو ترقية الباقة.` });
      }
      if (errorText.includes("SITE_OUT_OF_SCOPE")) throw new TRPCError({ code: "FORBIDDEN", message: "المحطة لا تتبع لمساحة صاحب المولد الحالية." });
      if (errorText.includes("INVALID_SUBSCRIBER_PHONE")) throw new TRPCError({ code: "BAD_REQUEST", message: "رقم الهاتف مطلوب وصالح." });
      if (errorText.includes("OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH")) throw new TRPCError({ code: "CONFLICT", message: "تختلف بيانات العملية عن العملية الأصلية؛ لم يتم اعتماد التعديل." });
      if (errorText.includes("SUBSCRIBER_COMPOSITION_INPUT_INVALID") || errorText.includes("OPENING_IMAGE_BINDING_INVALID")) throw new TRPCError({ code: "BAD_REQUEST", message: "بيانات إنشاء المشترك المركبة غير متطابقة." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر إنشاء المشترك في Supabase." });
    }),
    bulkImport: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      clientOperationId: z.string().uuid().optional(),
      updateExisting: z.boolean().default(false),
      rows: z.array(z.object({
        sourceRow: z.number().int().min(2),
        subscriberNo: z.string().trim().max(80).optional(),
        fullName: z.string().trim().max(300),
        phone: z.string().trim().max(60),
        whatsappNumber: z.string().trim().max(60).optional(),
        address: z.string().trim().max(1500).optional(),
        subscriptionType: z.enum(["residential", "commercial", "institution", "mosque"]),
        openingReading: z.string().regex(/^\d+(\.\d{1,2})?$/).optional(),
        openingReadingAt: z.string().datetime().optional(),
        importedDepositStatistic: z.string().regex(/^[0-9]{1,12}(?:\.[0-9]{1,2})?(?![\s\S])/).optional(),
      })).min(1).max(300),
      approveOpeningReadings: z.boolean().default(false),
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, createRoles, "manageSubscribers");
      const quota = await getSupabaseOwnerSubscriberQuota(access.tenantId);
      // Reject ambiguous spreadsheet row identities before any import mutation.
      if (new Set(input.rows.map(row => row.sourceRow)).size !== input.rows.length) {
        throw new TRPCError({ code: "BAD_REQUEST", message: "أرقام الصفوف مكررة في ملف الاستيراد. صحح الملف وأعد المحاولة." });
      }
      // Opening readings are baseline values, so approve them for every authorized subscriber import.
      const failureRows: Array<{ sourceRow: number; fullName: string; reason: string }> = [];
      const seenPhones = new Set<string>();
      const seenReferences = new Set<string>();
      const accepted: Array<{ sourceRow: number; subscriberNo?: string; fullName: string; phone: string; whatsappNumber?: string; address?: string; subscriptionType: "residential" | "commercial" | "institution" | "mosque"; openingReading?: string; openingReadingAt?: string; openingReadingApproved?: boolean; importedDepositStatistic?: string }> = [];
      for (const row of input.rows) {
        if (!row.openingReading && row.openingReadingAt) { failureRows.push({ sourceRow: row.sourceRow, fullName: row.fullName, reason: "أدخل قيمة القراءة الافتتاحية قبل تحديد تاريخها." }); continue; }
        if (row.fullName.trim().length < 2) { failureRows.push({ sourceRow: row.sourceRow, fullName: row.fullName, reason: "الاسم الكامل قصير جداً." }); continue; }
        let phone: string;
        try { phone = normalizeInternationalPhone(row.phone); } catch { failureRows.push({ sourceRow: row.sourceRow, fullName: row.fullName, reason: "رقم الجوال غير صالح؛ استخدم رمز الدولة مثل +970." }); continue; }
        let whatsappNumber: string | undefined;
        try { whatsappNumber = row.whatsappNumber ? normalizeInternationalPhone(row.whatsappNumber) : undefined; } catch { failureRows.push({ sourceRow: row.sourceRow, fullName: row.fullName, reason: "رقم واتساب غير صالح؛ اتركه فارغاً أو استخدم رمز الدولة مثل +970." }); continue; }
        if (seenPhones.has(phone)) { failureRows.push({ sourceRow: row.sourceRow, fullName: row.fullName, reason: "رقم الجوال مكرر داخل ملف الاستيراد." }); continue; }
        const subscriberNo = input.updateExisting ? row.subscriberNo?.replace(/\s+/g, "").toUpperCase() : undefined;
        if (subscriberNo) {
          if (!/^[A-Z0-9][A-Z0-9_-]{1,79}$/.test(subscriberNo)) { failureRows.push({ sourceRow: row.sourceRow, fullName: row.fullName, reason: "الرقم المرجعي غير صالح." }); continue; }
          if (seenReferences.has(subscriberNo)) { failureRows.push({ sourceRow: row.sourceRow, fullName: row.fullName, reason: "الرقم المرجعي مكرر داخل ملف الاستيراد." }); continue; }
          seenReferences.add(subscriberNo);
        }
        // Only accepted rows reserve a phone for in-file duplicate detection.
        seenPhones.add(phone);
        accepted.push({ sourceRow: row.sourceRow, subscriberNo, fullName: row.fullName.trim(), phone, whatsappNumber, address: row.address?.trim() || undefined, subscriptionType: row.subscriptionType, openingReading: row.openingReading, openingReadingAt: row.openingReadingAt, openingReadingApproved: Boolean(row.openingReading), ...(row.importedDepositStatistic!==undefined ? {importedDepositStatistic:row.importedDepositStatistic} : {}) });
      }
      if (!accepted.length) return { created: [], updated: [], failed: failureRows.sort((a, b) => a.sourceRow - b.sourceRow), notificationsQueued: 0, message: "لا توجد صفوف صالحة للحفظ." };
      const clientOperationId = input.clientOperationId ?? randomUUID();
      const requestFingerprint = createHash("sha256").update(JSON.stringify({ siteId: input.siteId, updateExisting: input.updateExisting, openingReadingsAutoApproved: true, rows: input.rows })).digest("hex");
      const { data, error } = await supabaseAdmin().rpc("powerhub_bulk_upsert_subscribers", {
        p_tenant_id: access.tenantId,
        p_site_id: input.siteId,
        p_user_id: ctx.user.id,
        p_rows: accepted,
        p_update_existing: input.updateExisting,
        p_quota_limit: quota.limit,
        p_client_operation_id: clientOperationId,
        p_request_fingerprint: requestFingerprint,
      });
      if (error) {
        const errorText = String(error?.code ?? "") + " " + String(error?.message ?? "");
        if (errorText.includes("SITE_OUT_OF_SCOPE")) throw new TRPCError({ code: "FORBIDDEN", message: "المحطة لا تتبع لمساحة صاحب المولد الحالية." });
        if (errorText.includes("INVALID_BULK_ROWS") || errorText.includes("INVALID_OPERATION_ID") || errorText.includes("INVALID_REQUEST_FINGERPRINT")) throw new TRPCError({ code: "BAD_REQUEST", message: "بيانات عملية الاستيراد الجماعي غير صالحة؛ أعد المحاولة." });
        if (errorText.includes("OPERATION_CONFLICT")) throw new TRPCError({ code: "CONFLICT", message: "مفتاح عملية الاستيراد مستخدم لطلب مختلف." });
        if (error?.code === "23505") throw new TRPCError({ code: "CONFLICT", message: "يوجد رقم مرجعي مكرر في الملف أو قاعدة البيانات. عدّل الملف وأعد المحاولة." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر حفظ الاستيراد الجماعي في Supabase." });
      }
      const row = (data as Array<{ created?: unknown; updated?: unknown; failed?: unknown; replayed?: boolean }> | null)?.[0];
      // A successful transport response is not proof of a complete import result.
      // Do not claim rollback or retry the write on an unconfirmed outcome.
      const unconfirmed = () => new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تأكيد نتيجة الاستيراد الجماعي. تحقق من حالة العملية قبل إعادة المحاولة." });
      if (!Array.isArray(data) || data.length !== 1 || !row ||
          !Array.isArray(row.created) || !Array.isArray(row.updated) || !Array.isArray(row.failed) ||
          typeof row.replayed !== "boolean") throw unconfirmed();
      const pendingRows = new Set(accepted.map(item => item.sourceRow));
      for (const item of [...row.created, ...row.updated, ...row.failed]) {
        if (!item || typeof item !== "object" || !Number.isSafeInteger(item.sourceRow) ||
            !pendingRows.delete(item.sourceRow)) throw unconfirmed();
      }
      if (pendingRows.size !== 0 || (!input.updateExisting && row.updated.length !== 0)) throw unconfirmed();
      const statisticByRow=new Map(accepted.filter(item=>item.importedDepositStatistic!==undefined).map(item=>[item.sourceRow,item.importedDepositStatistic]));
      for(const item of [...row.created,...row.updated]) {
        const expected=statisticByRow.get(item.sourceRow);
        if(expected!==undefined && (item.importedDepositStatistic!==expected || item.depositTreatment!=="statistics_only")) throw unconfirmed();
      }
      const created = row.created;
      const updated = row.updated;
      const failed = [...failureRows, ...row.failed].sort((a, b) => Number(a.sourceRow) - Number(b.sourceRow));
      if (created.length && !row?.replayed) {
        try { await recordSupabaseSubscriberQuotaAlert({ tenantId: access.tenantId, siteId: input.siteId, userId: ctx.user.id, quota: { ...quota, currentCount: quota.currentCount + created.length, remaining: quota.remaining === null ? null : Math.max(0, quota.remaining - created.length) } }); } catch (alertError) { console.error("[PowerHub] subscriber bulk quota alert failed after successful import", alertError); }
      }
      return { created, updated, failed, notificationsQueued: 0, message: row?.replayed ? "تمت إعادة نتيجة استيراد جماعي سابقة بأمان دون إعادة إنشاء المشتركين." : "تم حفظ الاستيراد الجماعي ذرياً في Supabase دون إرسال رسائل تلقائية." };
    }),
    update: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(), id: z.number().int().positive(), fullName: z.string().min(2).max(180), phone: z.string().min(5).max(30),
      address: z.string().max(1000).optional(), subscriptionType: z.enum(["residential", "commercial", "institution", "mosque"]), serviceStatus: z.enum(["active", "suspended", "disconnected"]),
      clientOperationId: z.string().uuid().optional(), expectedUpdatedAt: z.date().optional(),
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "manageSubscribers");
      const admin = supabaseAdmin();
      if (input.clientOperationId) {
        const { data: applied, error: appliedError } = await admin.from("offline_sync_operations")
          .select("tenant_id, site_id, entity_type, operation_type, response")
          .eq("user_id", ctx.user.id).eq("client_operation_id", input.clientOperationId).maybeSingle();
        if (appliedError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من مفتاح المزامنة في Supabase." });
        if (applied) {
          if (Number(applied.tenant_id) !== access.tenantId ||
              Number(applied.site_id) !== input.siteId ||
              applied.entity_type !== "subscriber") {
            throw new TRPCError({ code: "CONFLICT", message: "معرّف عملية المزامنة مستخدم ضمن مستأجر أو فرع مختلف." });
          }
          if (applied.operation_type !== "subscriber_update") throw new TRPCError({ code: "CONFLICT", message: "مفتاح عملية المزامنة مستخدم لنوع عملية مختلف." });
          const response = applied.response as { success: true; updatedAt: string | Date };
          return { success: true as const, updatedAt: new Date(response.updatedAt), replayed: true };
        }
      }
      const phone = normalizeInternationalPhone(input.phone);
      const { data, error } = await admin.rpc("powerhub_update_subscriber", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_subscriber_id: input.id,
        p_full_name: input.fullName.trim(), p_phone: phone, p_address: input.address?.trim() ?? "", p_subscription_type: input.subscriptionType,
        p_service_status: input.serviceStatus, p_expected_updated_at: input.expectedUpdatedAt?.toISOString() ?? null,
        p_client_operation_id: input.clientOperationId ?? null,
      });
      if (!error && data?.[0]) {
        const row = data[0] as { updated_at: string; replayed: boolean };
        return { success: true as const, updatedAt: new Date(row.updated_at), replayed: Boolean(row.replayed) };
      }
      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (errorText.includes("SUBSCRIBER_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "المشترك غير موجود ضمن المحطة المحددة." });
      if (errorText.includes("SUBSCRIBER_VERSION_CONFLICT")) throw new TRPCError({ code: "CONFLICT", message: "تغيرت بيانات المشترك على الخادم منذ حفظ هذه المسودة. راجع التعارض ثم أعد المحاولة." });
      if (errorText.includes("SUBSCRIBER_HAS_OUTSTANDING_INVOICES")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "لا يمكن فصل المشترك قبل تسديد جميع الفواتير المستحقة أو تسويتها من التأمين." });
      if (errorText.includes("SUBSCRIBER_SECURITY_DEPOSIT_NOT_SETTLED")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "لا يمكن فصل المشترك قبل تسوية التأمين أو رد الرصيد المتبقي." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحديث المشترك في Supabase." });
    }),
    phoneReview: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageSubscribers");
      const { data, error } = await supabaseAdmin().from("subscribers").select("id, subscriber_no, full_name, phone").eq("tenant_id", access.tenantId).eq("site_id", input.siteId).is("archived_at", null).order("full_name");
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر مراجعة أرقام المشتركين من Supabase." });
      return (data ?? []).map((row) => {
        const mapped = { id: Number(row.id), subscriberNo: row.subscriber_no, fullName: row.full_name, phone: row.phone };
        try {
          const normalizedPhone = normalizeInternationalPhone(mapped.phone);
          return normalizedPhone === mapped.phone ? null : { ...mapped, status: "ready" as const, normalizedPhone, reason: "يمكن توحيد الصيغة تلقائياً." };
        } catch {
          return { ...mapped, status: "manual" as const, normalizedPhone: null, reason: "يتطلب رمز دولة صريحاً؛ عدّل الرقم يدوياً من إدارة المشتركين." };
        }
      }).filter(Boolean);
    }),
    applyPhoneNormalization: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), subscriberIds: z.array(z.number().int().positive()).min(1).max(500) })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageSubscribers");
      const { data, error } = await supabaseAdmin().rpc("powerhub_normalize_subscriber_phones", { p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_subscriber_ids: input.subscriberIds });
      const result = (data as Array<{ updated_count: number; skipped_count: number }> | null)?.[0];
      if (!error && result) return { updated: Number(result.updated_count), skipped: Number(result.skipped_count) };
      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (errorText.includes("SITE_OUT_OF_SCOPE")) throw new TRPCError({ code: "FORBIDDEN", message: "الفرع غير تابع لمساحة الشركة." });
      if (errorText.includes("INVALID_SUBSCRIBER_SELECTION")) throw new TRPCError({ code: "BAD_REQUEST", message: "اختر من 1 إلى 500 مشترك لتوحيد الأرقام." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر توحيد أرقام المشتركين في Supabase." });
    }),
  }),

  tariffs: router({
    list: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"]);
      return listSupabaseTariffs(input.siteId);
    }),
    history: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      from: z.string().regex(/^\d{4}-\d{2}-\d{2}$/).optional(),
      to: z.string().regex(/^\d{4}-\d{2}-\d{2}$/).optional(),
      limit: z.number().int().min(1).max(100).default(50),
      offset: z.number().int().min(0).max(50000).default(0),
    }).refine((value) => !value.from || !value.to || value.from <= value.to, {
      message: "تاريخ بداية الفترة يجب ألا يأتي بعد تاريخ نهايتها.",
    })).query(async ({ ctx, input }) => {
      await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"]);
      return listSupabaseTariffPriceHistory(input.siteId, input);
    }),
    create: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      pricePerKwh: z.number().min(0),
      fixedFee: z.number().min(0).default(0),
      taxRate: z.number().min(0).max(100).default(0),
      clientOperationId: z.string().uuid(),
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, createRoles, "manageTariffs");
      const internalCode = "KWH-" + input.clientOperationId.replace(/-/g, "").slice(0, 12).toUpperCase();
      const { data, error } = await supabaseAdmin().rpc("powerhub_create_tariff_idempotent", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id,
        p_name: "سعر الكيلوواط", p_code: internalCode,
        p_price_per_kwh: input.pricePerKwh, p_fixed_fee: input.fixedFee, p_tax_rate: input.taxRate,
        p_client_operation_id: input.clientOperationId,
      });
      const row = Array.isArray(data) ? data[0] : data;
      if (error || !row?.tariff_id) {
        const message = String(error?.message ?? "");
        if (message.includes("TARIFF_CODE_EXISTS")) throw new TRPCError({ code: "CONFLICT", message: "تعارض في تسجيل سعر الكيلوواط؛ أعد تحميل الصفحة ثم حاول مجددًا." });
        if (message.includes("TARIFF_OPERATION_CONFLICT")) throw new TRPCError({ code: "CONFLICT", message: "بيانات محاولة الحفظ السابقة مختلفة؛ أعد تحميل الصفحة ثم أعد المحاولة." });
        if (message.includes("TARIFF_MANAGEMENT_FORBIDDEN")) throw new TRPCError({ code: "FORBIDDEN", message: "لا تملك صلاحية إدارة سعر الكيلوواط." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر حفظ سعر الكيلوواط في قاعدة البيانات." });
      }
      return { id: Number(row.tariff_id), replayed: Boolean(row.replayed) };
    }),
    update: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(), tariffId: z.number().int().positive(),
      pricePerKwh: z.number().min(0),
      fixedFee: z.number().min(0).default(0), taxRate: z.number().min(0).max(100).default(0),
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, createRoles, "manageTariffs");
      const { data, error } = await supabaseAdmin().rpc("powerhub_update_tariff_price", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id,
        p_tariff_id: input.tariffId, p_price_per_kwh: input.pricePerKwh,
        p_fixed_fee: input.fixedFee, p_tax_rate: input.taxRate,
      });
      const row = Array.isArray(data) ? data[0] : data;
      if (error || !row?.tariff_id) {
        const message = String(error?.message ?? "");
        if (message.includes("TARIFF_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "سعر الكيلوواط غير موجود ضمن الفرع المحدد." });
        if (message.includes("TARIFF_MANAGEMENT_FORBIDDEN")) throw new TRPCError({ code: "FORBIDDEN", message: "لا تملك صلاحية تعديل سعر الكيلوواط." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحديث سعر الكيلوواط في قاعدة البيانات." });
      }
      return { id: Number(row.tariff_id), changed: Boolean(row.changed) };
    }),
  }),

  generators: router({
    list: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "technician", "viewer"]);
      return listSupabaseGenerators(input.siteId);
    }),
    create: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(), code: z.string().min(2).max(50), name: z.string().min(2).max(160),
      serialNumber: z.string().max(100).optional(), ratedCapacityKw: z.string().trim().regex(/^\d+(\.\d{1,3})?$/).optional(),
      fuelType: z.enum(["diesel", "gasoline", "gas", "other"]).default("diesel"),
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "technician"], "manageGenerators");
      const { data, error } = await supabaseAdmin().from("generators").insert({
        tenant_id: access.tenantId, site_id: input.siteId, code: input.code.trim().toUpperCase(), name: input.name.trim(),
        serial_number: input.serialNumber?.trim() || null, rated_capacity_kw: input.ratedCapacityKw?.trim() || null, fuel_type: input.fuelType,
      }).select("id").single();
      if (error || !data) throw new TRPCError({ code: error?.code === "23505" ? "CONFLICT" : "INTERNAL_SERVER_ERROR", message: error?.code === "23505" ? "رمز أو اسم المولد مستخدم بالفعل." : "تعذر إنشاء المولد في Supabase." });
      const id = Number(data.id);
      await writeSupabaseAudit({ userId: ctx.user.id, tenantId: access.tenantId, siteId: input.siteId, entityType: "generator", entityId: String(id), action: "create", afterData: input });
      return { id };
    }),
    update: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(), id: z.number().int().positive(), name: z.string().min(2).max(160), ratedCapacityKw: z.string().trim().regex(/^\d+(\.\d{1,3})?$/).optional(),
      fuelLevelLiters: z.string().regex(/^\d+(\.\d{1,2})?$/), operatingHours: z.string().regex(/^\d+(\.\d{1,2})?$/), status: z.enum(["active", "maintenance", "stopped", "offline"]),
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "technician"], "manageGenerators");
      const admin = supabaseAdmin();
      const { data: existing, error: existingError } = await admin.from("generators")
        .select("id, tenant_id, site_id, name, rated_capacity_kw, fuel_level_liters, operating_hours, status")
        .eq("id", input.id).eq("site_id", input.siteId).maybeSingle();
      if (existingError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل المولد من Supabase." });
      if (!existing) throw new TRPCError({ code: "NOT_FOUND", message: "المولد غير موجود ضمن المحطة المحددة." });
      const { error: updateError } = await admin.from("generators").update({
        name: input.name.trim(), rated_capacity_kw: input.ratedCapacityKw?.trim() || null, fuel_level_liters: input.fuelLevelLiters,
        operating_hours: input.operatingHours, status: input.status,
      }).eq("id", input.id).eq("site_id", input.siteId);
      if (updateError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحديث المولد في Supabase." });
      await writeSupabaseAudit({ userId: ctx.user.id, tenantId: access.tenantId, siteId: input.siteId, entityType: "generator", entityId: String(input.id), action: "update", beforeData: existing, afterData: input });
      return { success: true };
    }),
  }),

  readings: router({
    list: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "collector", "technician", "viewer"]);
      return listSupabaseReadings(input.siteId);
    }),
    getImage: protectedProcedure.input(siteScoped.extend({ readingId: z.number().int().positive() })).mutation(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "collector", "technician", "viewer"]);
      const admin = supabaseAdmin();
      const { data: reading, error: readingError } = await admin.from("meter_readings")
        .select("id, subscriber_id, image_key")
        .eq("tenant_id", scope.tenantId).eq("id", input.readingId).maybeSingle();
      if (readingError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل بيانات صورة القراءة." });
      if (!reading?.image_key) throw new TRPCError({ code: "NOT_FOUND", message: "لا توجد صورة مرفقة بهذه القراءة." });
      const { data: subscriber, error: subscriberError } = await admin.from("subscribers")
        .select("id").eq("tenant_id", scope.tenantId).eq("site_id", input.siteId).eq("id", reading.subscriber_id).maybeSingle();
      if (subscriberError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من نطاق صورة القراءة." });
      if (!subscriber) throw new TRPCError({ code: "NOT_FOUND", message: "القراءة لا تتبع للفرع المحدد." });
      try {
        return { url: (await storageGet(reading.image_key)).url };
      } catch {
        throw new TRPCError({ code: "NOT_FOUND", message: "تعذر إنشاء رابط آمن لصورة القراءة." });
      }
    }),
    page: protectedProcedure.input(siteScoped.extend({ limit: z.number().int().min(1).max(200).default(50), cursor: z.string().max(500).optional() })).query(async ({ ctx, input }) => {
      await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "collector", "technician", "viewer"]);
      return listSupabaseReadingPage(input.siteId, input);
    }),
    create: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(), subscriberId: z.number().int().positive(), readingValue: z.string().regex(/^\d+(\.\d{1,2})?$/), readingAt: z.date().optional(),
      captureMethod: z.enum(["manual", "photo", "smart_meter"]).default("manual"), clientOperationId: z.string().uuid().optional(),
      offlineInvoiceNumberClaim: z.object({ grantId: z.string().uuid(), deviceId: z.string().uuid(), numberValue: z.string().regex(/^[1-9][0-9]{0,7}$/), partitionKey: z.string().regex(/^\d{4}$/), formattedNumber: z.string().regex(/^INV-\d{4}-\d{8}$/) }).optional(),
      imageData: z.string().max(9_500_000).optional(), imageMime: z.enum(["image/jpeg", "image/png", "image/webp"]).optional(), notes: z.string().max(1000).optional(), isReadingReset: z.boolean().default(false), overrideSameDay: z.boolean().default(false), fieldVerified: z.boolean().default(false),
    })).mutation(async ({ ctx, input }) => {
      // Resolve membership once for all three capabilities; this is a common hot path.
      const access = await requireSupabaseSiteCapabilities(ctx.user.id, input.siteId, ["recordReadings", "approveReadings", "issueInvoices"]);
      const readingAt = input.readingAt ?? new Date();
      const { data: activeTariff, error: tariffLookupError } = await supabaseAdmin().from("tariffs")
        .select("id")
        .eq("tenant_id", access.tenantId)
        .eq("site_id", input.siteId)
        .eq("is_active", true)
        .order("effective_from", { ascending: false })
        .limit(1)
        .maybeSingle();
      if (tariffLookupError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من التعرفة الفعالة قبل تسجيل القراءة." });
      if (!activeTariff) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "لا توجد تعرفة فعالة لهذا الفرع؛ أضف التعرفة قبل تسجيل القراءة حتى لا تُحفظ قراءة دون فاتورة." });
      const dueHours = Math.max(1, Math.min(2160, Number(access.invoiceDueHours ?? ((access.invoiceDueDays ?? 14) * 24))));
      const dueDate = new Date(readingAt.getTime() + dueHours * 60 * 60 * 1000);
      const billingPeriod = readingAt.toISOString().slice(0, 7);
      let imageKey: string | undefined;
      let imageHash: string | undefined;
      const offlineInvoiceClaim = input.offlineInvoiceNumberClaim;
      let offlineDeviceId: string | undefined;
      if (offlineInvoiceClaim) {
        const rawDeviceId = ctx.req?.headers?.["x-powerhub-device-id"];
        const headerDeviceId = Array.isArray(rawDeviceId) ? rawDeviceId[0] : rawDeviceId;
        const expectedInvoiceNo = `INV-${offlineInvoiceClaim.partitionKey}-${offlineInvoiceClaim.numberValue.padStart(8, "0")}`;
        if (!input.clientOperationId || typeof headerDeviceId !== "string" ||
            !/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(headerDeviceId) ||
            headerDeviceId.toLowerCase() !== offlineInvoiceClaim.deviceId.toLowerCase()) {
          throw new TRPCError({ code: "FORBIDDEN", message: "مطالبة رقم الفاتورة لا تخص جهاز PowerHub الحالي." });
        }
        if (offlineInvoiceClaim.partitionKey !== billingPeriod.slice(0,4) || offlineInvoiceClaim.formattedNumber !== expectedInvoiceNo) {
          throw new TRPCError({ code: "BAD_REQUEST", message: "رقم الفاتورة المحجوز لا يطابق سنة القراءة أو الصيغة الرسمية." });
        }
        offlineDeviceId = headerDeviceId;
      }
      if (Boolean(input.imageData) !== Boolean(input.imageMime)) throw new TRPCError({ code: "BAD_REQUEST", message: "يجب إرفاق صورة القراءة ونوعها معًا." });
      if (input.imageData && input.imageMime) {
        const imageBytes = Buffer.from(input.imageData, "base64");
        if (imageBytes.byteLength === 0 || imageBytes.byteLength > 7 * 1024 * 1024) throw new TRPCError({ code: "PAYLOAD_TOO_LARGE", message: "يجب ألا يتجاوز حجم صورة القراءة 7 ميغابايت." });
        imageHash = createHash("sha256").update(imageBytes).digest("hex");
        const extension = input.imageMime === "image/png" ? "png" : input.imageMime === "image/webp" ? "webp" : "jpg";
        const stored = await storagePut(`subscriber-readings/${ctx.user.id}/${input.subscriberId}-${randomUUID()}.${extension}`, imageBytes, input.imageMime);
        imageKey = stored.key;
      }
      const readingRpcArgs = {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_subscriber_id: input.subscriberId,
        p_client_operation_id: input.clientOperationId ?? null, p_reading_at: readingAt.toISOString(), p_reading_value: input.readingValue,
        p_capture_method: input.captureMethod, p_image_key: imageKey ?? "", p_image_hash: imageHash ?? "", p_notes: input.notes?.trim() ?? "",
        p_is_reading_reset: input.isReadingReset, p_field_verified: input.fieldVerified,
        p_can_override_same_day: input.overrideSameDay && ["owner", "manager", "accountant"].includes(access.role),
        p_due_date: dueDate.toISOString(), p_billing_period: billingPeriod,
      };
      const { data, error } = offlineInvoiceClaim
        ? await supabaseAdmin().rpc("powerhub_create_reading_and_issue_invoice_with_offline_number", {
            ...readingRpcArgs, p_offline_grant_id: offlineInvoiceClaim.grantId,
            p_offline_device_id: offlineDeviceId, p_offline_number_value: offlineInvoiceClaim.numberValue,
            p_offline_partition_key: offlineInvoiceClaim.partitionKey,
          })
        : await supabaseAdmin().rpc("powerhub_create_reading_and_issue_invoice", readingRpcArgs);
      if (!error && data?.[0]) {
        const row = data[0] as {
          reading_id: number | string; consumption_kwh: number | string; reading_status: "approved";
          replayed: boolean; invoice_id: number | string; invoice_no: string; total_amount: number | string;
          notification_ids: Array<number | string> | null; already_processed: boolean;
        };
        const notificationIds = (row.notification_ids ?? []).map(Number);
        // An idempotent replay reuses the existing reading, so a newly uploaded retry image is not attached.
        if (row.replayed && imageKey) {
          try { await storageRemove(imageKey); }
          catch (cleanupError) { console.error("[PowerHub] orphaned reading retry image cleanup failed", cleanupError); }
        }
        // The database commits reading + approval + invoice in one transaction. Notify only after commit.
        const deliveries = await Promise.all(notificationIds.map(async (notificationId) => {
          try {
            return { notificationId, ...await processNotificationById(notificationId, ctx.user.id) };
          } catch (deliveryError) {
            return { notificationId, status: "failed" as const, error: deliveryError instanceof Error ? deliveryError.message : "تعذر إرسال إشعار الفاتورة." };
          }
        }));
        return {
          id: Number(row.reading_id), consumptionKwh: Number(row.consumption_kwh), status: row.reading_status,
          replayed: Boolean(row.replayed), invoiceId: Number(row.invoice_id), invoiceNo: row.invoice_no,
          totalAmount: Number(row.total_amount), alreadyProcessed: Boolean(row.already_processed), deliveries,
        };
      }
      if (imageKey && error && isDefinitivePostgresRpcFailure(error)) {
        try { await storageRemove(imageKey); }
        catch (cleanupError) { console.error("[PowerHub] orphaned reading image cleanup failed after definitive SQL rejection", cleanupError); }
      } else if (imageKey) {
        console.warn("[PowerHub] reading transaction outcome indeterminate; retaining image for reconciliation", { errorCode: error?.code ?? "unknown" });
      }
      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (errorText.includes("SUBSCRIBER_OUT_OF_SCOPE_OR_INACTIVE")) throw new TRPCError({ code: "NOT_FOUND", message: "المشترك لا يتبع للمحطة المحددة أو أن خدمته غير نشطة." });
      if (errorText.includes("READING_ALREADY_EXISTS_IN_CYCLE") || errorText.includes("meter_readings_one_operational_reading_per_cycle")) throw new TRPCError({ code: "CONFLICT", message: "توجد قراءة غير مرفوضة لهذا المشترك ضمن دورة القراءة الحالية؛ لا يمكن تسجيل قراءة ثانية في الدورة نفسها." });
      if (errorText.includes("SAME_DAY_READING_EXISTS")) throw new TRPCError({ code: "CONFLICT", message: "توجد قراءة مسجلة لهذا المشترك في اليوم نفسه. لا يمكن تجاوز منع تكرار القراءة داخل دورة القراءة الحالية." });
      if (errorText.includes("READING_BELOW_PREVIOUS")) throw new TRPCError({ code: "CONFLICT", message: "القراءة الحالية أقل من القراءة المعتمدة السابقة. فعّل خيار إعادة ضبط سجل القراءة وسجل ملاحظة للتأكيد." });
      if (errorText.includes("READING_RESET_NOTES_REQUIRED")) throw new TRPCError({ code: "BAD_REQUEST", message: "أدخل ملاحظة توضح سبب إعادة ضبط سجل القراءة قبل حفظها." });
      if (errorText.includes("TARIFF_NOT_FOUND")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "لا توجد تعرفة فعالة في هذا الفرع؛ أضف التعرفة قبل تسجيل قراءة قابلة للفوترة." });
      if (errorText.includes("FINANCIAL_PERIOD_LOCKED")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "الفترة المالية مقفلة ولا يمكن إصدار فاتورة داخلها؛ لم يتم حفظ القراءة." });
      if (errorText.includes("OPENING_BASELINE_NOT_BILLABLE")) throw new TRPCError({ code: "BAD_REQUEST", message: "القراءة الافتتاحية خط أساس ولا تصدر عنها فاتورة استهلاك." });
      if (errorText.includes("OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH") || errorText.includes("OFFLINE_NUMBER_ALREADY_CLAIMED") || errorText.includes("OFFLINE_NUMBER_CLAIM_MISSING")) throw new TRPCError({ code: "CONFLICT", message: "تعارض رقم الفاتورة المحجوز؛ أوقفنا المزامنة لمنع تكرار الرقم." });
      if (errorText.includes("OFFLINE_NUMBER_") || errorText.includes("OFFLINE_INVOICE_CLAIM_INPUT_INVALID")) throw new TRPCError({ code: "CONFLICT", message: "انتهت صلاحية مطالبة رقم الفاتورة أو لم تعد صالحة. احتفظنا بالقراءة للمراجعة ولم نعتمد فاتورة جديدة." });
      if (errorText.includes("READING_NOT_PENDING") || errorText.includes("READING_VERSION_CONFLICT")) throw new TRPCError({ code: "CONFLICT", message: "تعذر اعتماد القراءة بسبب تغير حالتها؛ حدّث البيانات ثم أعد المحاولة." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تأكيد نتيجة حفظ القراءة وإصدار فاتورتها؛ تحقق من حالة العملية قبل إعادة المحاولة." });
    }),
    updatePending: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), readingId: z.number().int().positive(), baseVersion: z.number().int().positive(), readingValue: z.string().regex(/^\d+(\.\d{1,2})?$/), readingAt: z.date(), notes: z.string().max(1000).optional() })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "approveReadings");
      const { data, error } = await supabaseAdmin().rpc("powerhub_update_pending_reading", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_reading_id: input.readingId,
        p_base_version: input.baseVersion, p_reading_value: input.readingValue, p_reading_at: input.readingAt.toISOString(), p_notes: input.notes?.trim() ?? "",
      });
      if (!error && data?.[0]) return { success: true, consumptionKwh: Number((data[0] as { consumption_kwh: number | string }).consumption_kwh) };
      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (errorText.includes("READING_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "القراءة لا تتبع للفرع المحدد." });
      if (errorText.includes("READING_NOT_PENDING")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "لا يمكن تعديل قراءة معتمدة أو مرفوضة من هذه الواجهة." });
      if (errorText.includes("READING_VERSION_CONFLICT")) throw new TRPCError({ code: "CONFLICT", message: "تم تعديل القراءة من جهة أخرى؛ حدّث الصفحة ثم أعد المحاولة." });
      if (errorText.includes("READING_BELOW_PREVIOUS")) throw new TRPCError({ code: "CONFLICT", message: "القراءة المعدلة أقل من القراءة السابقة المعتمدة." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تعديل القراءة في Supabase." });
    }),
    deletePending: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), readingId: z.number().int().positive(), baseVersion: z.number().int().positive() })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "recordReadings");
      const { error } = await supabaseAdmin().rpc("powerhub_delete_pending_reading", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_reading_id: input.readingId, p_base_version: input.baseVersion,
      });
      if (!error) return { success: true };
      const errorText = `${error.code ?? ""} ${error.message ?? ""}`;
      if (errorText.includes("READING_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "القراءة لا تتبع للفرع المحدد." });
      if (errorText.includes("READING_NOT_PENDING")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "يمكن حذف القراءات بانتظار المراجعة فقط." });
      if (errorText.includes("READING_VERSION_CONFLICT")) throw new TRPCError({ code: "CONFLICT", message: "تم تحديث القراءة من جهة أخرى؛ حدّث البيانات ثم أعد المحاولة." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر حذف القراءة في Supabase." });
    }),
    approve: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), readingId: z.number().int().positive(), baseVersion: z.number().int().positive(), sendNow: z.boolean().default(true) }))
      .mutation(async ({ ctx, input }) => {
        const access = await measureSlowStage("readings.approve", "site_authorization", async () =>
          requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "approveReadings"));
        const { data, error } = await measureSlowStage("readings.approve", "atomic_approval_rpc", async () =>
          supabaseAdmin().rpc("powerhub_approve_reading", {
            p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_reading_id: input.readingId, p_base_version: input.baseVersion,
          }));
        if (!error && data?.[0]) return { success: true };
        const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
        if (errorText.includes("READING_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "القراءة لا تتبع للمحطة المحددة." });
        if (errorText.includes("READING_NOT_PENDING")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "يمكن اعتماد القراءات بانتظار المراجعة فقط." });
        if (errorText.includes("READING_VERSION_CONFLICT")) throw new TRPCError({ code: "CONFLICT", message: "تم تعديل القراءة من جهة أخرى؛ حدّث البيانات ثم أعد المحاولة." });
        if (error?.code === "P0001" && error.message === "MOBILE_READING_STALE_BASELINE") throw new TRPCError({ code: "CONFLICT", message: "تغيرت القراءة السابقة المعتمدة؛ راجع القراءة قبل الاعتماد." });
        if (error?.code === "P0001" && error.message === "MOBILE_READING_OUT_OF_ORDER") throw new TRPCError({ code: "CONFLICT", message: "توجد قراءة معتمدة بتاريخ أحدث؛ يلزم مراجعة القراءة." });
        if (error?.code === "P0001" && error.message === "MOBILE_READING_PROVENANCE_UNVERIFIED") throw new TRPCError({ code: "CONFLICT", message: "تعذر التحقق من مصدر القراءة الميدانية؛ يلزم مراجعتها." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر اعتماد القراءة في Supabase." });
      }),
  }),

  invoices: router({
    list: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      await requireSupabaseSiteAnyCapability(ctx.user.id, input.siteId, ["issueInvoices", "collectPayments", "viewFinancialReports"]);
      return listSupabaseInvoices(input.siteId);
    }),
    page: protectedProcedure.input(siteScoped.extend({ limit: z.number().int().min(1).max(200).default(50), cursor: z.string().max(500).optional() })).query(async ({ ctx, input }) => {
      await requireSupabaseSiteAnyCapability(ctx.user.id, input.siteId, ["issueInvoices", "collectPayments", "viewFinancialReports"]);
      return listSupabaseInvoicePage(input.siteId, input);
    }),
    createFromReading: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(), readingId: z.number().int().positive(), tariffId: z.number().int().positive(),
      billingPeriod: z.string().regex(/^\d{4}-\d{2}$/), dueDate: z.date(), discountAmount: z.number().min(0).default(0), clientOperationId: z.string().uuid().optional(),
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, createRoles, "issueInvoices");
      // The branch Settings policy is authoritative for every new invoice. Do not trust
      // a client-supplied due date (including an offline draft) to override it.
      const { data: reading, error: readingError } = await supabaseAdmin().from("meter_readings")
        .select("id, reading_at")
        .eq("tenant_id", access.tenantId).eq("site_id", input.siteId).eq("id", input.readingId)
        .maybeSingle();
      if (readingError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل تاريخ القراءة لتحديد استحقاق الفاتورة." });
      if (!reading) throw new TRPCError({ code: "NOT_FOUND", message: "القراءة غير موجودة ضمن الفرع المحدد." });
      // The invoice RPC remains responsible for validating approval/version and transactional consistency.
      const dueHours = Math.max(1, Math.min(2160, Number(access.invoiceDueHours ?? ((access.invoiceDueDays ?? 14) * 24))));
      const dueDate = new Date(new Date(reading.reading_at).getTime() + dueHours * 60 * 60 * 1000);
      if (!Number.isFinite(dueDate.getTime())) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تاريخ القراءة غير صالح لتحديد استحقاق الفاتورة." });
      const { data, error } = await supabaseAdmin().rpc("powerhub_issue_invoice_from_reading", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_reading_id: input.readingId, p_tariff_id: input.tariffId,
        p_billing_period: input.billingPeriod, p_due_date: dueDate.toISOString(), p_discount_amount: input.discountAmount, p_client_operation_id: input.clientOperationId ?? null,
      });
      if (!error && data?.[0]) {
        const row = data[0] as { invoice_id: number | string; invoice_no: string; total_amount: number | string; replayed: boolean };
        return { id: Number(row.invoice_id), invoiceNo: row.invoice_no, totalAmount: Number(row.total_amount), replayed: Boolean(row.replayed) };
      }
      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (errorText.includes("READING_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "القراءة لا تتبع للمحطة المحددة." });
      if (errorText.includes("READING_NOT_APPROVED")) throw new TRPCError({ code: "BAD_REQUEST", message: "لا يمكن فوترة قراءة غير معتمدة أو لا تتبع للمحطة المحددة." });
      if (errorText.includes("TARIFF_NOT_FOUND")) throw new TRPCError({ code: "NOT_FOUND", message: "لا توجد تعرفة فعالة يمكن استخدامها لإصدار الفاتورة." });
      if (errorText.includes("FINANCIAL_PERIOD_LOCKED")) throw new TRPCError({ code: "FORBIDDEN", message: "الفترة المالية مقفلة؛ لا يمكن تعديل أو إضافة بيانات مالية داخلها." });
      if (errorText.includes("INVALID_BILLING_PERIOD") || errorText.includes("INVALID_DISCOUNT")) throw new TRPCError({ code: "BAD_REQUEST", message: "بيانات فترة الفوترة أو الخصم غير صالحة." });
      if (error?.code === "23505") throw new TRPCError({ code: "CONFLICT", message: "تعذر إنشاء رقم فاتورة فريد؛ أعد المحاولة." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر إصدار الفاتورة في Supabase." });
    }),
    createShareLink: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), invoiceId: z.number().int().positive(), expiresAt: z.date().optional() }))
      .mutation(async ({ ctx, input }) => {
        const access = await measureSlowStage("invoices.createShareLink", "site_authorization", () =>
          withTimeout("invoices.createShareLink", "site_authorization", async () =>
            requireSupabaseSiteRole(ctx.user.id, input.siteId, createRoles, "issueInvoices"), 5_000));
        for (let attempt = 0; attempt < 3; attempt += 1) {
          const token = generateInvoiceShareToken();
          const { data, error } = await measureSlowStage("invoices.createShareLink", `create_link_rpc_attempt_${attempt + 1}`, () =>
            withTimeout("invoices.createShareLink", `create_link_rpc_attempt_${attempt + 1}`, async (signal) =>
              await withAbortSignalIfSupported(supabaseAdmin().rpc("powerhub_create_invoice_share_link", {
                p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_invoice_id: input.invoiceId,
                p_token_hash: hashInvoiceShareToken(token), p_token_preview: token.slice(0, 8), p_expires_at: input.expiresAt?.toISOString() ?? null,
              }), signal), 8_000));
          if (!error && Number((data as Array<{ share_link_id: number | string }> | null)?.[0]?.share_link_id)) return { token, path: `/invoice/${token}` };
          const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
          if (error?.code === "23505" && attempt < 2) continue;
          if (errorText.includes("INVOICE_NOT_SHAREABLE")) throw new TRPCError({ code: "BAD_REQUEST", message: "لا يمكن مشاركة فاتورة غير صادرة أو ملغاة." });
          throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر إنشاء رابط مشاركة الفاتورة في Supabase." });
        }
        throw new TRPCError({ code: "CONFLICT", message: "تعذر إنشاء رابط مشاركة فريد للفاتورة؛ أعد المحاولة." });
      }),
    publicByToken: publicProcedure.input(z.object({ token: z.string().min(16).max(200) })).query(async ({ input }) => {
      const { data, error } = await measureSlowStage("invoices.publicByToken", "shared_invoice_lookup_rpc", () =>
        withTimeout("invoices.publicByToken", "shared_invoice_lookup_rpc", async (signal) =>
          await withAbortSignalIfSupported(supabaseAdmin().rpc("powerhub_get_shared_invoice_by_token_hash", {
            p_token_hash: hashInvoiceShareToken(input.token),
          }), signal), 8_000));
      if (!error && data && typeof data === "object" && !Array.isArray(data)) {
        const payload = data as {
          siteId?: number;
          tenantId?: number;
          invoice: { id: number; subscriberId: number; invoiceNo: string; billingPeriod: string; issueDate: string; dueDate: string; previousReading: number | null; currentReading: number | null; consumptionKwh: number; pricePerKwh: number; fixedFee: number; taxAmount: number; discountAmount: number; totalAmount: number; paidAmount: number; creditAppliedAmount?: number; balanceDue: number; status: string };
          subscriber: { fullName: string; subscriberNo: string } | null;
          subscriberBalance?: { availableCredit?: number };
          lines: Array<{ id: number; lineType?: string; description: string; amount: number; quantity: number; unitPrice: number; displayOrder: number }>;
        };
        let paymentDocumentationAvailable = false;
        let companyName: string | null = null;
        let companyLogoUrl: string | null = null;
        if (payload.tenantId) {
          try {
            const [feature, branding, site, portalLogoAccess, portalSetting] = await measureSlowStage("invoices.publicByToken", "parallel_branding_entitlement_queries", () =>
              withTimeout("invoices.publicByToken", "parallel_branding_entitlement_queries", (signal) => Promise.all([
                withAbortSignalIfSupported(supabaseAdmin().rpc("powerhub_payment_documentation_access", { p_tenant_id: Number(payload.tenantId) }), signal),
                supabaseAdmin().from("tenant_owner_profiles").select("company_name").eq("tenant_id", Number(payload.tenantId)).maybeSingle(),
                payload.siteId
                  ? supabaseAdmin().from("sites").select("name").eq("tenant_id", Number(payload.tenantId)).eq("id", Number(payload.siteId)).maybeSingle()
                  : Promise.resolve({ data: null, error: null }),
                withAbortSignalIfSupported(supabaseAdmin().rpc("powerhub_subscriber_portal_logo_access", { p_tenant_id: Number(payload.tenantId) }), signal),
                payload.siteId
                  ? supabaseAdmin().from("site_portal_settings").select("logo_key").eq("tenant_id", Number(payload.tenantId)).eq("site_id", Number(payload.siteId)).eq("is_enabled", true).maybeSingle()
                  : Promise.resolve({ data: null, error: null }),
              ]), 2_500));
            paymentDocumentationAvailable = !feature.error && Boolean(feature.data?.[0]?.allowed);
            companyName = (!branding.error && branding.data?.company_name?.trim()) || (!site.error && site.data?.name?.trim()) || null;
            const canUsePortalLogo = !portalLogoAccess.error && Boolean(portalLogoAccess.data?.[0]?.allowed);
            const portalLogoKey = portalSetting.data?.logo_key;
            if (canUsePortalLogo && !portalSetting.error && portalLogoKey) {
              try {
                companyLogoUrl = await measureSlowStage("invoices.publicByToken", "sign_company_logo_url", () =>
                  withTimeout("invoices.publicByToken", "sign_company_logo_url", () => storageGetSignedUrl(portalLogoKey), 2_000));
              } catch {
                companyLogoUrl = null;
              }
            }
          } catch {
            // Branding and optional payment-documentation availability must never
            // prevent the invoice itself from rendering when an ancillary service stalls.
            paymentDocumentationAvailable = false;
            companyName = null;
            companyLogoUrl = null;
            console.warn("[PowerHub stage timeout]", {
              operation: "invoices.publicByToken",
              stage: "optional_invoice_enrichment",
              timeoutMs: 2_500,
              vercelRegion: process.env.VERCEL_REGION ?? "local",
            });
          }
        }
        return { ...payload, siteId: payload.siteId ? Number(payload.siteId) : null, companyName, companyLogoUrl, paymentDocumentationAvailable };
      };
      if (`${error?.code ?? ""} ${error?.message ?? ""}`.includes("SHARE_LINK_NOT_FOUND")) throw new TRPCError({ code: "NOT_FOUND", message: "رابط الفاتورة غير صالح أو منتهي." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل الفاتورة المشتركة من Supabase." });
    }),
  }),

  payments: router({
    list: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteAnyCapability(ctx.user.id, input.siteId, ["collectPayments", "viewFinancialReports"]);
      return listSupabasePayments(input.siteId, { includeSecurityDeposits: access.allowedCapabilities.includes("viewFinancialReports") });
    }),
    page: protectedProcedure.input(siteScoped.extend({ limit: z.number().int().min(1).max(200).default(50), cursor: z.string().max(500).optional() })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteAnyCapability(ctx.user.id, input.siteId, ["collectPayments", "viewFinancialReports"]);
      return listSupabasePaymentPage(input.siteId, input, { includeSecurityDeposits: access.allowedCapabilities.includes("viewFinancialReports") });
    }),
    getReceiptImage: protectedProcedure.input(siteScoped.extend({ paymentId: z.number().int().positive() })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteAnyCapability(ctx.user.id, input.siteId, ["collectPayments", "viewFinancialReports"]);
      const { data: payment, error } = await supabaseAdmin().from("payments").select("id, receipt_image_key, payment_purpose")
        .eq("tenant_id", access.tenantId).eq("site_id", input.siteId).eq("id", input.paymentId).maybeSingle();
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من صورة إيصال الدفع." });
      if (!payment?.receipt_image_key) throw new TRPCError({ code: "NOT_FOUND", message: "لا توجد صورة إيصال مرفقة بهذه الدفعة." });
      const requiredCapability = ["security_deposit", "security_deposit_refund"].includes(payment.payment_purpose ?? "")
        ? "viewFinancialReports" : "collectPayments";
      if (!access.allowedCapabilities.includes(requiredCapability)) {
        throw new TRPCError({ code: "FORBIDDEN", message: "لا تملك صلاحية عرض إيصال هذه الدفعة." });
      }
      try { return { url: (await storageGet(payment.receipt_image_key)).url }; }
      catch { throw new TRPCError({ code: "NOT_FOUND", message: "تعذر إنشاء رابط آمن لصورة الإيصال." }); }
    }),
    create: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(), subscriberId: z.number().int().positive(), invoiceId: z.number().int().positive().optional(),
      paymentNo: z.string().min(3).max(60), amount: z.number().positive().refine(hasAtMostTwoDecimalPlaces, "مبلغ التحصيل يجب ألا يتجاوز منزلتين عشريتين."), paymentMethod: z.enum(["cash", "jawwal_pay", "palpay", "bank_of_palestine", "wallet", "bank_transfer", "card"]).default("cash"), companyAccountId: z.number().int().positive(), transferFromAccount: z.string().trim().regex(/^\+?[0-9]{7,20}$/, "رقم الحساب المحوِّل يجب أن يكون رقم جوال صحيحاً.").optional(), transferFromType: z.enum(["jawwal_pay", "palpay", "bank_of_palestine"]).optional(), referenceNo: z.string().max(120).optional(), receiptImageData: z.string().max(9_500_000).optional(), receiptImageMime: z.enum(["image/jpeg", "image/png", "image/webp"]).optional(), clientOperationId: z.string().uuid().optional(), manualDiscountAmount: z.number().min(0).max(100000000).refine(hasAtMostTwoDecimalPlaces, "مبلغ الخصم يجب ألا يتجاوز منزلتين عشريتين.").default(0), manualDiscountReason: z.string().trim().max(300).optional(),
    }).superRefine((input, ctx) => {
      const hasTransferSource = Boolean(input.transferFromAccount);
      if ((hasTransferSource && !input.transferFromType) || (!hasTransferSource && input.transferFromType)) ctx.addIssue({ code: z.ZodIssueCode.custom, path: ["transferFromAccount"], message: "حدد نوع الحساب المحوِّل فقط عند إدخال رقمه." });
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, recordRoles, "collectPayments");
      if (input.manualDiscountAmount > 0 && !["owner", "manager", "accountant"].includes(access.role)) throw new TRPCError({ code: "FORBIDDEN", message: "الخصم اليدوي متاح للمالك والمدير والمحاسب فقط." });
      if (input.manualDiscountAmount > 0 && (!input.invoiceId || !input.manualDiscountReason || input.manualDiscountReason.length < 3)) {
        throw new TRPCError({ code: "BAD_REQUEST", message: "يتطلب الخصم اليدوي اختيار فاتورة واحدة وكتابة سبب واضح لا يقل عن 3 أحرف." });
      }
      let receiptImageKey: string | undefined;
      let receiptImageHash: string | undefined;
      let collectorSessionId: number | undefined;
      if (access.role === "collector") {
        const { data: openSession, error: sessionError } = await supabaseAdmin().from("collector_sessions").select("id")
          .eq("tenant_id", access.tenantId).eq("site_id", input.siteId).eq("collector_user_id", ctx.user.id).eq("status", "open").maybeSingle();
        if (sessionError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من جلسة التحصيل في Supabase." });
        if (!openSession) throw new TRPCError({ code: "BAD_REQUEST", message: "افتح جلسة تحصيل قبل تسجيل دفعاتك الميدانية." });
        collectorSessionId = Number(openSession.id);
      }

      // All authorization and collector-session preconditions must pass before
      // creating a receipt object in storage.
      if (input.receiptImageData) {
        if (!input.receiptImageMime) throw new TRPCError({ code: "BAD_REQUEST", message: "تعذر تحديد نوع صورة الإيصال." });
        const imageBytes = Buffer.from(input.receiptImageData, "base64");
        if (imageBytes.byteLength === 0 || imageBytes.byteLength > 7 * 1024 * 1024) throw new TRPCError({ code: "PAYLOAD_TOO_LARGE", message: "يجب ألا تتجاوز صورة الإيصال 7 ميغابايت." });
        receiptImageHash = crypto.createHash("sha256").update(imageBytes).digest("hex");
        const extension = input.receiptImageMime === "image/png" ? "png" : input.receiptImageMime === "image/webp" ? "webp" : "jpg";
        const stored = await storagePut(`payment-receipts/${ctx.user.id}/${input.paymentNo}-${Date.now()}.${extension}`, imageBytes, input.receiptImageMime);
        receiptImageKey = stored.key;
      }

      const rpcArgs = {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_subscriber_id: input.subscriberId, p_invoice_id: input.invoiceId ?? null,
        p_payment_no: input.paymentNo, p_amount: input.amount, p_payment_method: input.paymentMethod, p_company_account_id: input.companyAccountId,
        p_transfer_from_account: input.transferFromAccount ?? null, p_transfer_from_type: input.transferFromType ?? null, p_reference_no: input.referenceNo ?? null,
        p_receipt_image_key: receiptImageKey ?? null, p_receipt_image_hash: receiptImageHash ?? null, p_collector_session_id: collectorSessionId ?? null,
        p_client_operation_id: input.clientOperationId ?? null,
      };
      let data: unknown[] | null = null;
      let error: { code?: string; message?: string } | null = null;
      try {
        // Retry only a confirmed whole-transaction rollback, never a transport
        // exception or an unconfirmed acknowledgement. Retain the same image,
        // operation identity and financial request throughout the attempts.
        const admin = supabaseAdmin();
        const rpcResult = await retryRolledBackRpc(input.clientOperationId, () => input.manualDiscountAmount > 0
          ? admin.rpc("powerhub_create_payment_with_discount", { ...rpcArgs, p_manual_discount_amount: input.manualDiscountAmount, p_manual_discount_reason: input.manualDiscountReason })
          : admin.rpc("powerhub_create_payment", rpcArgs));
        data = rpcResult.data as unknown[] | null;
        error = rpcResult.error;
      } catch (rpcFailure) {
        // A transport exception does not prove that PostgreSQL rolled back: the
        // payment may have committed before the response was lost. Retain the
        // receipt rather than deleting an object a committed payment may reference.
        if (receiptImageKey) {
          console.warn("[PowerHub] payment RPC outcome is indeterminate; retaining uploaded receipt for safe replay/reconciliation", {
            errorName: rpcFailure instanceof Error ? rpcFailure.name : "unknown",
          });
        }
        throw rpcFailure;
      }
      if (!error) {
        const row = confirmedPaymentResult(data);
        if (!row) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "لم يتأكد تسجيل التحصيل؛ راجع العملية أو أعد المحاولة بنفس معرفها." });
        if (row.replayed && receiptImageKey) {
          // The existing payment owns its original receipt; discard the new upload
          // attached to this transport retry to prevent orphaned duplicate images.
          try { await storageRemove(receiptImageKey); }
          catch (cleanupError) { console.error("[PowerHub] orphaned payment retry image cleanup failed", cleanupError); }
        }
        return row;
      }
      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (receiptImageKey) {
        // A five-character SQLSTATE is an explicit PostgreSQL statement failure,
        // so the RPC transaction rolled back. PGRST/network/unknown errors may
        // represent an indeterminate commit and must not trigger destructive cleanup.
        await cleanupReceiptAfterDefinitiveRpcFailure(receiptImageKey, error, "payment RPC");
      }
      if (errorText.includes("MANUAL_DISCOUNT_EXCEEDS_BALANCE")) throw new TRPCError({ code: "BAD_REQUEST", message: "قيمة الخصم أكبر من الرصيد المستحق." });
      if (errorText.includes("PAYMENT_AND_DISCOUNT_EXCEED_BALANCE")) throw new TRPCError({ code: "BAD_REQUEST", message: "مبلغ التحصيل والخصم معًا يتجاوزان الرصيد المستحق." });
      if (errorText.includes("MANUAL_DISCOUNT_REASON_REQUIRED")) throw new TRPCError({ code: "BAD_REQUEST", message: "أدخل سبب الخصم اليدوي." });
      if (errorText.includes("PAYMENT_OPERATION_SCOPE_CONFLICT")) throw new TRPCError({ code: "CONFLICT", message: "معرّف العملية مستخدم في نطاق آخر." });
      if (errorText.includes("DUPLICATE_PAYMENT_NO")) throw new TRPCError({ code: "CONFLICT", message: "رقم الإيصال مستخدم مسبقاً؛ أدخل رقماً مرجعياً مختلفاً." });
      if (errorText.includes("SUBSCRIBER_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "المشترك لا يتبع للمحطة المحددة." });
      if (errorText.includes("COMPANY_ACCOUNT_NOT_FOUND") || errorText.includes("COMPANY_ACCOUNT_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "الحساب المستقبِل غير متاح ضمن حسابات الشركة." });
      if (errorText.includes("COMPANY_ACCOUNT_TYPE_MISMATCH")) throw new TRPCError({ code: "BAD_REQUEST", message: "الدفع النقدي يتطلب حساباً نقدياً، أما التحويل الإلكتروني فيتطلب حساباً إلكترونياً؛ ولا يشترط تطابق مزوّد المصدر مع مزوّد الحساب المستقبِل." });
      if (errorText.includes("INVOICE_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "الفاتورة لا تتبع للمشترك والمحطة المحددين." });
      if (errorText.includes("INVOICE_NOT_COLLECTIBLE")) throw new TRPCError({ code: "BAD_REQUEST", message: "لا يمكن تسجيل دفعة على فاتورة ملغاة أو مسودة." });
      if (errorText.includes("INVOICE_BALANCE_CONFLICT")) throw new TRPCError({ code: "CONFLICT", message: "تغير رصيد الفاتورة أثناء المزامنة؛ راجع المسودة ثم أعد المحاولة." });
      if (errorText.includes("FINANCIAL_PERIOD_LOCKED")) throw new TRPCError({ code: "FORBIDDEN", message: "الفترة المالية مقفلة؛ لا يمكن تعديل أو إضافة بيانات مالية داخلها." });
      if (errorText.includes("COLLECTOR_SESSION_NOT_OPEN")) throw new TRPCError({ code: "BAD_REQUEST", message: "افتح جلسة تحصيل قبل تسجيل دفعاتك الميدانية." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تسجيل التحصيل في Supabase." });
    }),
    refundSecurityDeposit: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(), subscriberId: z.number().int().positive(),
      amount: z.number().positive().refine(hasAtMostTwoDecimalPlaces, "مبلغ الرد يجب ألا يتجاوز منزلتين عشريتين."),
      paymentNo: z.string().trim().min(3).max(60), companyAccountId: z.number().int().positive(),
      paymentMethod: z.enum(["cash", "jawwal_pay", "palpay", "bank_of_palestine", "wallet", "bank_transfer", "card"]),
      referenceNo: z.string().trim().max(120).optional(), clientOperationId: z.string().uuid(),
      terminateSubscription: z.boolean().default(false),
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "collectPayments");
      const admin = supabaseAdmin();
      const { data, error } = await retryRolledBackRpc(input.clientOperationId, () => admin.rpc("powerhub_refund_subscriber_security_deposit", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id,
        p_subscriber_id: input.subscriberId, p_amount: input.amount, p_payment_no: input.paymentNo,
        p_company_account_id: input.companyAccountId, p_payment_method: input.paymentMethod,
        p_reference_no: input.referenceNo ?? null, p_client_operation_id: input.clientOperationId,
        p_terminate_subscription: input.terminateSubscription,
      }));
      if (!error) {
        const result = confirmedDepositRefundResult(data, input.amount, input.terminateSubscription);
        if (!result) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "لم يتأكد رد التأمين؛ راجع العملية أو أعد المحاولة بنفس معرفها." });
        return result;
      }
      const message = String(error?.message ?? "");
      if (message.includes("SECURITY_DEPOSIT_BALANCE_INSUFFICIENT") || message.includes("SECURITY_DEPOSIT_BALANCE_CHANGED")) throw new TRPCError({ code: "CONFLICT", message: "تغير رصيد التأمين منذ فتح النموذج؛ حدّث بيانات المشترك ثم أعد العملية." });
      if (message.includes("INSUFFICIENT_ACCOUNT_BALANCE")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "رصيد حساب الصرف المحدد لا يكفي لإتمام رد التأمين." });
      if (message.includes("COMPANY_ACCOUNT_NOT_FOUND") || message.includes("COMPANY_ACCOUNT_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "حساب الصرف غير نشط أو غير متاح لهذا الفرع." });
      if (message.includes("COMPANY_ACCOUNT_TYPE_MISMATCH")) throw new TRPCError({ code: "BAD_REQUEST", message: "طريقة رد التأمين لا تطابق نوع حساب الصرف." });
      if (message.includes("SECURITY_DEPOSIT_REFUND_OPERATION_CONFLICT")) throw new TRPCError({ code: "CONFLICT", message: "معرّف عملية الرد مستخدم مع بيانات مختلفة؛ لم يُسجل خصم جديد." });
      if (message.includes("DUPLICATE_PAYMENT_NO")) throw new TRPCError({ code: "CONFLICT", message: "رقم إيصال رد التأمين مستخدم مسبقاً." });
      if (message.includes("FINANCIAL_PERIOD_LOCKED")) throw new TRPCError({ code: "FORBIDDEN", message: "الفترة المالية مقفلة؛ لا يمكن تسوية أو رد التأمين خلالها." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تسجيل رد التأمين." });
    }),
  }),

  paymentDocumentation: router({
    publicStatus: publicProcedure.input(z.object({ token: z.string().min(16).max(200) })).query(async ({ input }) => {
      // This purpose-built RPC validates the token and reads pending status only.
      // It deliberately avoids loading invoice accounts/details on a status refresh.
      const { data, error } = await supabaseAdmin().rpc("powerhub_get_public_payment_documentation_status", {
        p_token_hash: hashInvoiceShareToken(input.token),
      });
      if (error || !data || typeof data !== "object" || Array.isArray(data)) {
        const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
        if (errorText.includes("SHARE_LINK_NOT_FOUND") || errorText.includes("INVOICE_NOT_FOUND")) {
          throw new TRPCError({ code: "NOT_FOUND", message: "رابط الفاتورة غير صالح أو منتهي." });
        }
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من حالة توثيق الدفع." });
      }
      const status = data as { hasPendingSubmission?: boolean; submittedAt?: string | null };
      return {
        hasPendingSubmission: Boolean(status.hasPendingSubmission),
        submittedAt: status.submittedAt ?? null,
      };
    }),
    publicContext: publicProcedure.input(z.object({ token: z.string().min(16).max(200) })).query(async ({ input }) => {
      const { data, error } = await supabaseAdmin().rpc("powerhub_get_public_payment_documentation_context", { p_token_hash: hashInvoiceShareToken(input.token) });
      if (!error && data && typeof data === "object" && !Array.isArray(data)) return data;
      const text = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (text.includes("SHARE_LINK_NOT_FOUND")) throw new TRPCError({ code: "NOT_FOUND", message: "رابط الفاتورة غير صالح أو منتهي." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تجهيز نموذج توثيق الدفع." });
    }),
    publicSubmit: publicProcedure.input(z.object({
      token: z.string().min(16).max(200),
      destinationAccountId: z.number().int().positive(),
      paymentAmount: z.number().positive(),
      paymentMethod: z.enum(["cash","jawwal_pay","palpay","bank_of_palestine","wallet","bank_transfer","card"]),
      senderPhone: z.string().trim().regex(/^\+?[0-9]{7,20}$/, "رقم الجوال المحوِّل يجب أن يكون صحيحاً.").optional(),
      referenceNo: z.string().trim().max(120).optional(),
      receiptImageData: z.string().max(9_500_000).optional(),
      receiptImageMime: z.enum(["image/jpeg","image/png","image/webp"]).optional(),
      clientOperationId: z.string().uuid(),
    })).mutation(async ({ input }) => {
      const access = await supabaseAdmin().rpc("powerhub_get_public_payment_documentation_target", { p_token_hash: hashInvoiceShareToken(input.token) });
      if (access.error || !access.data || typeof access.data !== "object" || Array.isArray(access.data)) throw new TRPCError({ code: "NOT_FOUND", message: "رابط الفاتورة غير صالح أو منتهي." });
      const context = access.data as { paymentDocumentationAvailable?: boolean; siteId?: number; invoice?: { id: number; balanceDue: number; status: string } };
      if (!context.paymentDocumentationAvailable) throw new TRPCError({ code: "FORBIDDEN", message: "ميزة توثيق الدفع الإلكتروني غير متاحة لهذه الفاتورة." });
      if (!context.siteId || !context.invoice?.id) throw new TRPCError({ code: "NOT_FOUND", message: "تعذر التحقق من سياق الفاتورة." });

      let receiptImageKey: string | undefined;
      let receiptImageHash: string | undefined;
      if (input.receiptImageData) {
        if (!input.receiptImageMime) throw new TRPCError({ code: "BAD_REQUEST", message: "تعذر تحديد نوع صورة التحويل." });
        const bytes = Buffer.from(input.receiptImageData, "base64");
        if (bytes.byteLength === 0 || bytes.byteLength > 7 * 1024 * 1024) throw new TRPCError({ code: "PAYLOAD_TOO_LARGE", message: "يجب ألا تتجاوز صورة التحويل 7 ميغابايت." });
        receiptImageHash = crypto.createHash("sha256").update(bytes).digest("hex");
        const extension = input.receiptImageMime === "image/png" ? "png" : input.receiptImageMime === "image/webp" ? "webp" : "jpg";
        const stored = await storagePut(`payment-documentation/public/${context.siteId}/${crypto.randomUUID()}.${extension}`, bytes, input.receiptImageMime);
        receiptImageKey = stored.key;
      }

      const { data, error } = await supabaseAdmin().rpc("powerhub_submit_public_payment_documentation", {
        p_token_hash: hashInvoiceShareToken(input.token),
        p_destination_account_id: input.destinationAccountId,
        p_payment_amount: input.paymentAmount,
        p_payment_method: input.paymentMethod,
        p_sender_phone: input.senderPhone ?? null,
        p_reference_no: input.referenceNo ?? null,
        p_receipt_image_key: receiptImageKey ?? null,
        p_receipt_image_hash: receiptImageHash ?? null,
        p_client_operation_id: input.clientOperationId,
      });
      if (!error && data?.[0]) {
        const replayed = Boolean((data[0] as { replayed?: boolean }).replayed);
        if (replayed && receiptImageKey) await storageRemove(receiptImageKey).catch(() => undefined);
        return { id: Number((data[0] as { request_id: number | string }).request_id), replayed };
      }
      await cleanupReceiptAfterDefinitiveRpcFailure(receiptImageKey, error, "public payment documentation RPC");
      const text = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (text.includes("SHARE_LINK_NOT_FOUND")) throw new TRPCError({ code: "NOT_FOUND", message: "رابط الفاتورة غير صالح أو منتهي." });
      if (text.includes("PAYMENT_DOCUMENTATION_DISABLED")) throw new TRPCError({ code: "FORBIDDEN", message: "ميزة توثيق الدفع الإلكتروني غير مفعلة." });
      if (text.includes("INVOICE_ALREADY_PAID")) throw new TRPCError({ code: "CONFLICT", message: "الفاتورة مسددة بالكامل." });
      if (text.includes("PAYMENT_AMOUNT_EXCEEDS_BALANCE")) throw new TRPCError({ code: "CONFLICT", message: "مبلغ الدفع يتجاوز الرصيد الحالي للفاتورة." });
      if (text.includes("COMPANY_ACCOUNT_NOT_ENABLED")) throw new TRPCError({ code: "BAD_REQUEST", message: "الحساب المستقبِل غير مفعّل لتوثيق الدفع." });
      if (text.includes("COMPANY_ACCOUNT_TYPE_MISMATCH")) throw new TRPCError({ code: "BAD_REQUEST", message: "الدفع النقدي يتطلب حساباً نقدياً، أما التحويل الإلكتروني فيتطلب حساباً إلكترونياً؛ ولا يشترط تطابق مزوّد المصدر مع مزوّد الحساب المستقبِل." });
      if (text.includes("COMPANY_ACCOUNT_OUT_OF_SCOPE")) throw new TRPCError({ code: "FORBIDDEN", message: "الحساب المستقبِل غير متاح لهذا الفرع." });
      if (text.includes("PAYMENT_DOCUMENTATION_ALREADY_PENDING")) throw new TRPCError({ code: "CONFLICT", message: "يوجد طلب توثيق قيد التحقق لهذه الفاتورة بالفعل." });
      if (text.includes("TRANSFER_SOURCE_PHONE_REQUIRED") || text.includes("RECEIPT_IMAGE_REQUIRED")) throw new TRPCError({ code: "BAD_REQUEST", message: "أكمل بيانات التحويل وإرفاق صورة التحويل." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر إرسال طلب توثيق الدفع." });
    }),
    access: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      // Match the submission and review feature entry points. An empty
      // role list without a capability denies every tenant account.
      const access = await requireSupabaseSiteAnyCapability(ctx.user.id, input.siteId, [
        "collectPayments", "approvePaymentDocumentation",
      ]);
      const [featureResult, adminControlResult] = await Promise.all([
        supabaseAdmin().rpc("powerhub_payment_documentation_access", { p_tenant_id: access.tenantId }),
        supabaseAdmin().from("tenant_feature_controls").select("status").eq("tenant_id", access.tenantId).eq("feature_key", "payment_documentation").maybeSingle(),
      ]);
      if (featureResult.error || !featureResult.data?.[0] || adminControlResult.error) {
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من إتاحة توثيق الدفع الإلكتروني." });
      }
      const adminStatus = String(adminControlResult.data?.status ?? "inherit");
      return {
        allowed: Boolean(featureResult.data[0].allowed),
        policy: String(featureResult.data[0].policy ?? "not_included"),
        packageCode: featureResult.data[0].package_code ? String(featureResult.data[0].package_code) : null,
        entitlementEnabled: Boolean(featureResult.data[0].entitlement_enabled),
        adminStatus,
        disabledByAdmin: adminStatus === "disabled",
      };
    }),
    searchSubscriber: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), query: z.string().trim().min(1).max(120) })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "collector", "viewer"], "collectPayments");
      await requirePaymentDocumentationFeature(access.tenantId);
      const q = input.query.trim();
      const safeQuery = q.replace(/[%_]/g, "");
      const phoneVariants = phoneSearchVariants(q);
      const phoneClauses = Array.from(new Set([
        `phone.ilike.%${safeQuery}%`,
        ...phoneVariants.flatMap((value) => [`phone.ilike.%${value.replace(/[%_]/g, "")}%`]),
      ])).join(",");
      const searchClauses = [`full_name.ilike.%${safeQuery}%`, `subscriber_no.ilike.%${safeQuery}%`, phoneClauses].filter(Boolean).join(",");
      const admin = supabaseAdmin();
      const { data: subscribers, error: subscriberError } = await admin.from("subscribers")
        .select("id, full_name, subscriber_no, phone, whatsapp_number, service_status")
        .eq("tenant_id", access.tenantId).eq("site_id", input.siteId).is("archived_at", null)
        .or(searchClauses)
        .limit(20);
      if (subscriberError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر البحث عن المشترك." });
      if (!subscribers?.length) return [];
      const ids = subscribers.map((row) => Number(row.id));
      const { data: invoices, error: invoiceError } = await admin.from("invoices")
        .select("id, subscriber_id, invoice_no, billing_period, issue_date, due_date, previous_reading, current_reading, consumption_kwh, price_per_kwh, fixed_fee, tax_amount, discount_amount, total_amount, paid_amount, balance_due, status")
        .eq("tenant_id", access.tenantId).eq("site_id", input.siteId).in("subscriber_id", ids)
        .order("issue_date", { ascending: false }).limit(200);
      if (invoiceError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل فواتير المشترك." });
      const invoiceIds = Array.from(new Set((invoices ?? []).map((invoice) => Number(invoice.id))));
      const invoiceLinesById = new Map<number, Array<{ id: number; lineType: string; description: string; amount: number; quantity: number; unitPrice: number; displayOrder: number }>>();
      if (invoiceIds.length) {
        const { data: invoiceLines, error: invoiceLinesError } = await admin.from("invoice_lines")
          .select("id, invoice_id, line_type, description, amount, quantity, unit_price, display_order")
          .eq("tenant_id", access.tenantId)
          .in("invoice_id", invoiceIds)
          .order("display_order", { ascending: true })
          .order("id", { ascending: true });
        if (invoiceLinesError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل تفاصيل الفواتير وتسوياتها." });
        for (const line of invoiceLines ?? []) {
          const invoiceId = Number(line.invoice_id);
          const items = invoiceLinesById.get(invoiceId) ?? [];
          items.push({
            id: Number(line.id),
            lineType: String(line.line_type),
            description: String(line.description),
            amount: Number(line.amount),
            quantity: Number(line.quantity),
            unitPrice: Number(line.unit_price),
            displayOrder: Number(line.display_order),
          });
          invoiceLinesById.set(invoiceId, items);
        }
      }
      return subscribers.map((subscriber) => ({
        ...subscriber,
        invoices: (invoices ?? [])
          .filter((invoice) => Number(invoice.subscriber_id) === Number(subscriber.id))
          .map((invoice) => ({ ...invoice, lines: invoiceLinesById.get(Number(invoice.id)) ?? [] })),
      }));
    }),
    // Accounts are listed independently of the limited request page, so filtering
    // cannot omit an account that has older payment documentation requests.
    // The same site capability and entitlement gate as paymentDocumentation.list
    // applies; no company-account management permission is required.
    recipientAccounts: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, [], "approvePaymentDocumentation");
      await requirePaymentDocumentationFeature(access.tenantId);
      const admin = supabaseAdmin();
      const { data: accounts, error: accountsError } = await admin.from("company_accounts")
        .select("id, name, account_type, phone_number")
        .eq("tenant_id", access.tenantId)
        .order("name", { ascending: true });
      if (accountsError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل الحسابات المستقبلة." });
      if (!accounts?.length) return [];
      const { data: links, error: linksError } = await admin.from("company_account_sites")
        .select("account_id, site_id")
        .eq("tenant_id", access.tenantId)
        .in("account_id", accounts.map((account) => account.id));
      if (linksError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من فروع الحسابات المستقبلة." });
      const linkedSiteIds = new Map<number, Set<number>>();
      for (const link of links ?? []) {
        const id = Number(link.account_id);
        if (!linkedSiteIds.has(id)) linkedSiteIds.set(id, new Set());
        linkedSiteIds.get(id)!.add(Number(link.site_id));
      }
      // Legacy unlinked accounts are tenant-wide, matching the existing list
      // response; linked accounts must explicitly belong to the requested site.
      return accounts.filter((account) => {
        const linked = linkedSiteIds.get(Number(account.id));
        return !linked?.size || linked.has(input.siteId);
      }).map((account) => ({
        id: Number(account.id),
        name: String(account.name),
        accountType: String(account.account_type),
        phoneNumber: account.phone_number ? String(account.phone_number) : null,
      }));
    }),
    list: protectedProcedure.input(siteScoped.extend({
      status: z.enum(["pending","approved","rejected","all"]).default("pending"),
      period: z.enum(["current_cycle","today","specific_day","date_range","all_time"]).default("current_cycle"),
      destinationAccountId: z.number().int().positive().optional(),
      specificDate: paymentDocumentationDateKeySchema.optional(),
      fromDate: paymentDocumentationDateKeySchema.optional(),
      toDate: paymentDocumentationDateKeySchema.optional(),
    }).superRefine((input, issueContext) => {
      if (input.period === "specific_day" && !input.specificDate) {
        issueContext.addIssue({ code: z.ZodIssueCode.custom, path: ["specificDate"], message: "اختر اليوم المطلوب." });
      }
      if (input.period === "date_range" && (!input.fromDate || !input.toDate)) {
        issueContext.addIssue({ code: z.ZodIssueCode.custom, path: ["fromDate"], message: "حدد تاريخ البداية والنهاية." });
      }
      if (input.period === "date_range" && input.fromDate && input.toDate && input.fromDate > input.toDate) {
        issueContext.addIssue({ code: z.ZodIssueCode.custom, path: ["toDate"], message: "تاريخ النهاية يجب أن يساوي تاريخ البداية أو يأتي بعده." });
      }
    })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, [], "approvePaymentDocumentation");
      const admin = supabaseAdmin();
      // Entitlement and current-cycle bounds are independent reads; overlap them so
      // opening the review tab doesn't pay two sequential database round trips.
      const cyclePromise = input.period === "current_cycle"
        ? measureSlowStage("paymentDocumentation.list", "cycle_bounds", async () =>
            admin.rpc("powerhub_cycle_for_reading", {
              p_tenant_id: access.tenantId,
              p_site_id: input.siteId,
              p_reading_at: new Date().toISOString(),
            }))
        : Promise.resolve(null);
      const [, cycle] = await Promise.all([
        measureSlowStage("paymentDocumentation.list", "feature_entitlement", async () =>
          requirePaymentDocumentationFeature(access.tenantId)),
        cyclePromise,
      ]);
      let query = admin.from("payment_documentation_requests")
        .select("id, tenant_id, site_id, subscriber_id, invoice_id, destination_account_id, invoice_no_snapshot, subscriber_name_snapshot, subscriber_no_snapshot, billing_period_snapshot, previous_reading_snapshot, current_reading_snapshot, consumption_kwh_snapshot, price_per_kwh_snapshot, consumption_value_snapshot, invoice_total_snapshot, invoice_balance_snapshot, payment_amount, payment_method, sender_phone, reference_no, receipt_image_key, receipt_image_hash, status, rejection_reason, submitted_by_user_id, reviewed_by_user_id, reviewed_at, payment_id, submitted_at, created_at, updated_at")
        .eq("tenant_id", access.tenantId).eq("site_id", input.siteId).order("submitted_at", { ascending: false }).limit(200);
      if (input.status !== "all") query = query.eq("status", input.status);
      // Filter at the database before the 200-row cap; a client-side filter
      // would silently lose older matching requests.
      if (input.destinationAccountId !== undefined) query = query.eq("destination_account_id", input.destinationAccountId);

      if (input.period === "current_cycle") {
        const cycleRow = Array.isArray(cycle?.data) ? cycle.data[0] : null;
        if (cycle?.error || !cycleRow?.cycle_start_at || !cycleRow?.cycle_end_at) {
          throw new TRPCError({ code: "PRECONDITION_FAILED", message: "تعذر تحديد دورة القراءة الحالية لهذا الفرع." });
        }
        query = query.gte("submitted_at", String(cycleRow.cycle_start_at)).lte("submitted_at", String(cycleRow.cycle_end_at));
      } else if (input.period === "today" || input.period === "specific_day") {
        const dateKey = input.period === "today" ? paymentDocumentationGazaDateKey() : input.specificDate!;
        const from = paymentDocumentationGazaDateBoundary(dateKey);
        const to = paymentDocumentationGazaDateBoundary(paymentDocumentationNextDateKey(dateKey));
        query = query.gte("submitted_at", from.toISOString()).lt("submitted_at", to.toISOString());
      } else if (input.period === "date_range") {
        const from = paymentDocumentationGazaDateBoundary(input.fromDate!);
        const to = paymentDocumentationGazaDateBoundary(paymentDocumentationNextDateKey(input.toDate!));
        query = query.gte("submitted_at", from.toISOString()).lt("submitted_at", to.toISOString());
      }

      const { data, error } = await query;
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل طلبات توثيق الدفع." });
      const rows = data ?? [];
      if (!rows.length) return rows;
      const accountIds = Array.from(new Set(rows.map((row) => Number(row.destination_account_id)).filter((id) => Number.isInteger(id) && id > 0)));
      if (!accountIds.length) return rows;
      const [accountsResult, linksResult] = await Promise.all([
        measureSlowStage("paymentDocumentation.list", "destination_accounts", async () =>
          admin.from("company_accounts")
            .select("id, name, account_type, phone_number")
            .eq("tenant_id", access.tenantId)
            .in("id", accountIds)),
        measureSlowStage("paymentDocumentation.list", "destination_account_site_scope", async () =>
          admin.from("company_account_sites")
            .select("account_id, site_id")
            .eq("tenant_id", access.tenantId)
            .in("account_id", accountIds)),
      ]);
      const { data: accounts, error: accountError } = accountsResult;
      if (accountError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل بيانات الحسابات المستقبلة لطلبات التوثيق." });
      const { data: accountLinks, error: linksError } = linksResult;
      if (linksError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من نطاق حسابات الاستقبال." });
      const linksByAccount = new Map<number, number[]>();
      for (const link of accountLinks ?? []) {
        const accountId = Number(link.account_id);
        linksByAccount.set(accountId, [...(linksByAccount.get(accountId) ?? []), Number(link.site_id)]);
      }
      const accountById = new Map((accounts ?? []).map((account) => [Number(account.id), account]));
      return rows.map((row) => {
        const accountId = Number(row.destination_account_id);
        const account = accountById.get(accountId);
        const scopedSites = linksByAccount.get(accountId) ?? [];
        const visibleAccount = account && (scopedSites.length === 0 || scopedSites.includes(input.siteId)) ? account : null;
        return {
          ...row,
          destination_account_name: visibleAccount?.name ?? null,
          destination_account_type: visibleAccount?.account_type ?? null,
          destination_account_phone_number: visibleAccount?.phone_number ?? null,
        };
      });
    }),
    // Opaque, revision-only cursor. Payment-documentation payloads remain server-only;
    // the trigger advances this scope without appending request rows to the Delta journal.
    revision: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, [], "approvePaymentDocumentation");
      await requirePaymentDocumentationFeature(access.tenantId);
      const { data, error } = await supabaseAdmin().from("powerhub_sync_scope_state")
        .select("last_cursor")
        .eq("tenant_id", access.tenantId)
        .eq("site_id", input.siteId)
        .eq("entity_type", "payment_documentation")
        .maybeSingle();
      if (error) {
        console.error("[PowerHub] paymentDocumentation.revision failed", { code: error.code, message: error.message });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من تحديث طلبات توثيق الدفع." });
      }
      return {
        revision: String(data?.last_cursor ?? 0),
        realtimeTopic: `powerhub:tenant:${access.tenantId}:site:${input.siteId}`,
        observedAt: new Date().toISOString(),
      };
    }),
    availableAccounts: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "collector", "viewer"], "collectPayments");
      await requirePaymentDocumentationFeature(access.tenantId);
      const { data, error } = await supabaseAdmin().from("company_accounts")
        .select("id, name, account_type, phone_number")
        .eq("tenant_id", access.tenantId)
        .eq("is_active", true)
        .eq("allow_payment_documentation", true)
        .order("id", { ascending: true });
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل حسابات الدفع المفعلة." });
      const ids = (data ?? []).map((row) => Number(row.id));
      if (!ids.length) return [];
      const { data: links, error: linkError } = await supabaseAdmin().from("company_account_sites")
        .select("account_id, site_id")
        .eq("tenant_id", access.tenantId).in("account_id", ids);
      if (linkError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من ربط حسابات الدفع بالمحطة." });
      const linksByAccount = new Map<number, number[]>();
      for (const row of links ?? []) {
        const accountId = Number(row.account_id);
        linksByAccount.set(accountId, [...(linksByAccount.get(accountId) ?? []), Number(row.site_id)]);
      }
      return (data ?? []).filter((row) => {
        const accountLinks = linksByAccount.get(Number(row.id)) ?? [];
        // No site links means a tenant-wide company account; an account with
        // explicit links is available only on those branches.
        return accountLinks.length === 0 || accountLinks.includes(input.siteId);
      }).map((row) => ({
        id: Number(row.id), name: row.name, accountType: row.account_type, phoneNumber: row.phone_number,
      }));
    }),
    ownerFeature: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), isEnabled: z.boolean() })).mutation(async ({ ctx, input }) => {
      const { data, error } = await supabaseAdmin().rpc("powerhub_owner_set_payment_documentation", { p_user_id: ctx.user.id, p_site_id: input.siteId, p_is_enabled: input.isEnabled });
      if (error) {
        if (error.message.includes("FEATURE_DISABLED_BY_ADMIN")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "ميزة توثيق الدفع متوقفة من إدارة المنصة، ولا يمكن تفعيلها من حسابك حالياً." });
        if (error.message.includes("FEATURE_GLOBALLY_DISABLED")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "توثيق الدفع متوقف حالياً من إدارة PowerHub." });
        if (error.message.includes("FEATURE_NOT_AVAILABLE")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "توثيق الدفع غير متاح ضمن باقتك الحالية." });
        throw new TRPCError({ code: "FORBIDDEN", message: "لا يمكن تعديل إتاحة توثيق الدفع لهذا الحساب." });
      }
      const row = data?.[0];
      return { success: true, allowed: Boolean(row?.is_enabled), policy: String(row?.policy ?? "not_included") };
    }),
    submit: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(), subscriberId: z.number().int().positive(), invoiceId: z.number().int().positive(),
      destinationAccountId: z.number().int().positive(), paymentAmount: z.number().positive(),
      paymentMethod: z.enum(["cash", "jawwal_pay", "palpay", "bank_of_palestine", "wallet", "bank_transfer", "card"]),
      senderPhone: z.string().trim().regex(/^\\+?[0-9]{7,20}$/, "رقم الجوال المحوِّل يجب أن يكون صحيحاً.").optional(),
      referenceNo: z.string().trim().max(120).optional(), receiptImageData: z.string().max(9_500_000).optional(),
      receiptImageMime: z.enum(["image/jpeg", "image/png", "image/webp"]).optional(), clientOperationId: z.string().uuid().optional(),
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, recordRoles, "collectPayments");
      // requirePaymentDocumentationFeature already calls the entitlement RPC and rejects
      // unavailable plans. The submission RPC independently validates invoice/account scope.
      // Do not issue the same entitlement RPC twice on this latency-sensitive path.
      await requirePaymentDocumentationFeature(access.tenantId);
      let receiptImageKey: string | undefined;
      let receiptImageHash: string | undefined;
      if (input.receiptImageData) {
        if (!input.receiptImageMime) throw new TRPCError({ code: "BAD_REQUEST", message: "تعذر تحديد نوع صورة التحويل." });
        const imageBytes = Buffer.from(input.receiptImageData, "base64");
        if (imageBytes.byteLength === 0 || imageBytes.byteLength > 7 * 1024 * 1024) throw new TRPCError({ code: "PAYLOAD_TOO_LARGE", message: "يجب ألا تتجاوز صورة التحويل 7 ميغابايت." });
        receiptImageHash = crypto.createHash("sha256").update(imageBytes).digest("hex");
        const extension = input.receiptImageMime === "image/webp" ? "webp" : "jpg";
        const stored = await storagePut(`payment-documentation/${access.tenantId}/${input.siteId}/${ctx.user.id}/${crypto.randomUUID()}.${extension}`, imageBytes, input.receiptImageMime);
        receiptImageKey = stored.key;
      }
      const { data, error } = await supabaseAdmin().rpc("powerhub_submit_payment_documentation", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_subscriber_id: input.subscriberId,
        p_invoice_id: input.invoiceId, p_destination_account_id: input.destinationAccountId, p_payment_amount: input.paymentAmount,
        p_payment_method: input.paymentMethod, p_sender_phone: input.senderPhone ?? null, p_reference_no: input.referenceNo ?? null,
        p_receipt_image_key: receiptImageKey ?? null, p_receipt_image_hash: receiptImageHash ?? null, p_client_operation_id: input.clientOperationId ?? null,
      });
      if (!error && data?.[0]) {
        const replayed = Boolean((data[0] as { replayed?: boolean }).replayed);
        if (replayed && receiptImageKey) await storageRemove(receiptImageKey).catch(() => undefined);
        return { id: Number((data[0] as { request_id: number | string }).request_id), replayed };
      }
      await cleanupReceiptAfterDefinitiveRpcFailure(receiptImageKey, error, "payment documentation RPC");
      const text = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (text.includes("INVOICE_OUT_OF_SCOPE") || text.includes("SUBSCRIBER_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "الفاتورة أو المشترك لا يتبعان للمحطة المحددة." });
      if (text.includes("INVOICE_ALREADY_PAID")) throw new TRPCError({ code: "CONFLICT", message: "الفاتورة مسددة بالكامل." });
      if (text.includes("PAYMENT_AMOUNT_EXCEEDS_BALANCE")) throw new TRPCError({ code: "CONFLICT", message: "مبلغ الدفع يتجاوز الرصيد الحالي للفاتورة." });
      if (text.includes("COMPANY_ACCOUNT_NOT_ENABLED")) throw new TRPCError({ code: "BAD_REQUEST", message: "الحساب المستقبِل غير مفعّل لتوثيق الدفع الإلكتروني." });
      if (text.includes("COMPANY_ACCOUNT_TYPE_MISMATCH")) throw new TRPCError({ code: "BAD_REQUEST", message: "الدفع النقدي يتطلب حساباً نقدياً، أما التحويل الإلكتروني فيتطلب حساباً إلكترونياً؛ ولا يشترط تطابق مزوّد المصدر مع مزوّد الحساب المستقبِل." });
      if (text.includes("COMPANY_ACCOUNT_OUT_OF_SCOPE")) throw new TRPCError({ code: "FORBIDDEN", message: "الحساب المستقبِل غير متاح في هذه المحطة." });
      if (text.includes("PAYMENT_DOCUMENTATION_ALREADY_PENDING")) throw new TRPCError({ code: "CONFLICT", message: "يوجد طلب توثيق قيد التحقق لهذه الفاتورة بالفعل." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر إرسال طلب توثيق الدفع." });
    }),
    approve: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), requestId: z.number().int().positive() })).mutation(async ({ ctx, input }) => {
      const access = await measureSlowStage("paymentDocumentation.approve", "site_authorization", async () =>
        requireSupabaseSiteRole(ctx.user.id, input.siteId, [], "approvePaymentDocumentation"));
      await measureSlowStage("paymentDocumentation.approve", "feature_entitlement", async () =>
        requirePaymentDocumentationFeature(access.tenantId));
      const { data, error } = await measureSlowStage("paymentDocumentation.approve", "atomic_approval_rpc", async () =>
        supabaseAdmin().rpc("powerhub_approve_payment_documentation", { p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_request_id: input.requestId }));
      if (error || !data?.[0]) {
        const text = `${error?.code ?? ""} ${error?.message ?? ""}`;
        if (text.includes("NOT_FOUND")) throw new TRPCError({ code: "NOT_FOUND", message: "طلب توثيق الدفع غير موجود." });
        if (text.includes("REJECTED")) throw new TRPCError({ code: "CONFLICT", message: "لا يمكن اعتماد طلب مرفوض." });
        if (text.includes("FINANCIAL_PERIOD_LOCKED")) throw new TRPCError({ code: "FORBIDDEN", message: "الفترة المالية مقفلة؛ لا يمكن اعتماد الدفع." });
        if (text.includes("INVOICE_BALANCE_CONFLICT")) throw new TRPCError({ code: "CONFLICT", message: "تغير رصيد الفاتورة؛ راجع الطلب قبل الاعتماد." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر اعتماد طلب توثيق الدفع." });
      }
      const approval = data[0] as { payment_id: number | string; replayed: boolean };
      const paymentId = Number(approval.payment_id);
      const replayed = Boolean(approval.replayed);
      // Approval is the financial source of truth. Receipt preparation and SMS queuing
      // are secondary, best-effort work and must never turn a successful approval into a
      // misleading failed button state. Read receipt context and display policy in parallel.
      try {
        const [contextResult, billingPolicyResult] = await Promise.all([
          measureSlowStage("paymentDocumentation.approve", "receipt_context_rpc", async () =>
            supabaseAdmin().rpc("powerhub_payment_receipt_context", {
              p_tenant_id: access.tenantId, p_site_id: input.siteId, p_payment_id: paymentId,
            })),
          measureSlowStage("paymentDocumentation.approve", "receipt_billing_policy", async () =>
            supabaseAdmin().from("site_billing_policies")
              .select("automatic_fraction_discount_enabled,fraction_carry_enabled")
              .eq("tenant_id", access.tenantId).eq("site_id", input.siteId).maybeSingle()),
        ]);
        const { data: contextRows, error: contextError } = contextResult;
        const receiptContext = Array.isArray(contextRows) ? contextRows[0] as {
          invoice_id?: number | string | null;
          payment_no?: string | null;
          payment_amount?: number | string | null;
          invoice_no?: string | null;
          balance_due?: number | string | null;
          subscriber_name?: string | null;
          subscriber_phone?: string | null;
          template_body?: string | null;
        } | undefined : undefined;
        if (contextError) {
          console.warn("[PowerHub payment receipt] context lookup failed after approval", { code: contextError.code ?? "unknown" });
        } else if (receiptContext?.invoice_id && receiptContext.subscriber_phone) {
          const { data: billingPolicy, error: billingPolicyError } = billingPolicyResult;
          if (billingPolicyError) {
            console.warn("[PowerHub payment receipt] billing policy lookup failed after approval", { code: billingPolicyError.code ?? "unknown" });
          } else {
            const receipt = {
              subscriberName: String(receiptContext.subscriber_name ?? ""),
              paymentNo: String(receiptContext.payment_no ?? ""),
              paymentAmount: Number(receiptContext.payment_amount ?? 0),
              invoiceNo: String(receiptContext.invoice_no ?? ""),
              balanceDue: Number(receiptContext.balance_due ?? 0),
            };
            const settlementDisplayEnabled = Boolean(billingPolicy?.automatic_fraction_discount_enabled || billingPolicy?.fraction_carry_enabled);
            const renderedText = renderPaymentReceiptTemplate(receiptContext.template_body ?? defaultPaymentReceiptSmsTemplate, receipt, settlementDisplayEnabled) || renderPaymentReceiptMessage(receipt, settlementDisplayEnabled);
            const { error: queueError } = await measureSlowStage("paymentDocumentation.approve", "queue_receipt_notification", async () =>
              supabaseAdmin().rpc("powerhub_queue_payment_sms", {
                p_user_id: ctx.user.id, p_tenant_id: access.tenantId, p_site_id: input.siteId,
                p_event_type: "payment_received", p_invoice_id: Number(receiptContext.invoice_id),
                p_payment_id: paymentId, p_operation_key: `payment_receipt:${paymentId}`, p_rendered_text: renderedText,
              }));
            if (queueError) console.warn("[PowerHub payment receipt] queue failed after approval", { code: queueError.code ?? "unknown" });
          }
        }
      } catch (secondaryError) {
        console.warn("[PowerHub payment receipt] secondary notification processing failed after approval", {
          errorName: secondaryError instanceof Error ? secondaryError.name : "unknown",
        });
      }
      return { paymentId, replayed };
    }),
    receiptUrl: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), requestId: z.number().int().positive() })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, [], "approvePaymentDocumentation");
      await requirePaymentDocumentationFeature(access.tenantId);
      const { data, error } = await supabaseAdmin().from("payment_documentation_requests")
        .select("receipt_image_key")
        .eq("id", input.requestId).eq("tenant_id", access.tenantId).eq("site_id", input.siteId).maybeSingle();
      if (error || !data?.receipt_image_key) throw new TRPCError({ code: "NOT_FOUND", message: "صورة التحويل غير متاحة." });
      try { return { url: await storageGetSignedUrl(data.receipt_image_key) }; }
      catch { throw new TRPCError({ code: "NOT_FOUND", message: "تعذر فتح صورة التحويل." }); }
    }),
    reject: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), requestId: z.number().int().positive(), rejectionReason: z.string().trim().min(2).max(1000) })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, [], "approvePaymentDocumentation");
      await requirePaymentDocumentationFeature(access.tenantId);
      const request = await supabaseAdmin().from("payment_documentation_requests")
        .select("receipt_image_key, status")
        .eq("id", input.requestId).eq("tenant_id", access.tenantId).eq("site_id", input.siteId).maybeSingle();
      if (request.error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل طلب توثيق الدفع." });
      const { data, error } = await supabaseAdmin().rpc("powerhub_reject_payment_documentation", { p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_request_id: input.requestId, p_rejection_reason: input.rejectionReason });
      if (error || !data?.[0]) {
        const text = `${error?.code ?? ""} ${error?.message ?? ""}`;
        if (text.includes("ALREADY_APPROVED")) throw new TRPCError({ code: "CONFLICT", message: "تم اعتماد الطلب مسبقاً ولا يمكن رفضه." });
        if (text.includes("NOT_FOUND")) throw new TRPCError({ code: "NOT_FOUND", message: "طلب توثيق الدفع غير موجود." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر رفض طلب توثيق الدفع." });
      }
      if (request.data?.receipt_image_key) {
        try {
          await storageRemove(request.data.receipt_image_key);
          const deletedAt = new Date().toISOString();
          const cleanup = await supabaseAdmin().from("payment_documentation_requests")
            .update({ receipt_image_key: null, receipt_image_deleted_at: deletedAt, updated_at: deletedAt })
            .eq("id", input.requestId).eq("tenant_id", access.tenantId).eq("site_id", input.siteId).eq("status", "rejected");
          if (cleanup.error) throw cleanup.error;
        } catch {
          throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تم رفض الطلب لكن تعذر حذف صورة التوثيق فوراً؛ ستتم إعادة المحاولة تلقائياً." });
        }
      }
      return { requestId: Number((data[0] as { request_id: number | string }).request_id) };
    }),  }),

  collectorSessions: router({
    list: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, recordRoles, "collectPayments");
      await requirePaymentDocumentationFeature(access.tenantId);
      let query = supabaseAdmin().from("collector_sessions").select("id, tenant_id, site_id, collector_user_id, status, opening_cash, expected_cash, declared_cash, variance_amount, opened_at, closed_at, notes, closed_by_user_id, created_at, updated_at").eq("site_id", input.siteId).order("opened_at", { ascending: false }).limit(100);
      if (access.role === "collector") query = query.eq("collector_user_id", ctx.user.id);
      const { data, error } = await query;
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل جلسات التحصيل من Supabase." });
      const userIds = Array.from(new Set((data ?? []).map((row) => Number(row.collector_user_id))));
      const { data: userRows, error: usersError } = userIds.length ? await supabaseAdmin().from("users").select("id, name, email, phone_number, platform_role, created_at, updated_at").in("id", userIds) : { data: [], error: null };
      if (usersError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل المحصلين من Supabase." });
      const usersById = new Map((userRows ?? []).map((row) => [Number(row.id), { id: Number(row.id), name: row.name, email: row.email, phoneNumber: row.phone_number, platformRole: row.platform_role, createdAt: new Date(row.created_at), updatedAt: new Date(row.updated_at) }]));
      return (data ?? []).map((row) => ({ session: { id: Number(row.id), tenantId: Number(row.tenant_id), siteId: Number(row.site_id), collectorUserId: Number(row.collector_user_id), status: row.status, openingCash: String(row.opening_cash), expectedCash: String(row.expected_cash), declaredCash: row.declared_cash === null ? null : String(row.declared_cash), varianceAmount: row.variance_amount === null ? null : String(row.variance_amount), openedAt: new Date(row.opened_at), closedAt: row.closed_at ? new Date(row.closed_at) : null, notes: row.notes, closedByUserId: row.closed_by_user_id === null ? null : Number(row.closed_by_user_id), createdAt: new Date(row.created_at), updatedAt: new Date(row.updated_at) }, collector: usersById.get(Number(row.collector_user_id)) ?? { id: Number(row.collector_user_id), name: null, email: null, phoneNumber: null, platformRole: null, createdAt: new Date(row.created_at), updatedAt: new Date(row.updated_at) } }));
    }),
    current: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, recordRoles, "collectPayments");
      await requirePaymentDocumentationFeature(access.tenantId);
      const { data, error } = await supabaseAdmin().from("collector_sessions").select("id, tenant_id, site_id, collector_user_id, status, opening_cash, expected_cash, declared_cash, variance_amount, opened_at, closed_at, notes, closed_by_user_id, created_at, updated_at").eq("tenant_id", access.tenantId).eq("site_id", input.siteId).eq("collector_user_id", ctx.user.id).eq("status", "open").maybeSingle();
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل جلسة التحصيل من Supabase." });
      return data ? { id: Number(data.id), tenantId: Number(data.tenant_id), siteId: Number(data.site_id), collectorUserId: Number(data.collector_user_id), status: data.status, openingCash: String(data.opening_cash), expectedCash: String(data.expected_cash), declaredCash: data.declared_cash === null ? null : String(data.declared_cash), varianceAmount: data.variance_amount === null ? null : String(data.variance_amount), openedAt: new Date(data.opened_at), closedAt: data.closed_at ? new Date(data.closed_at) : null, notes: data.notes, closedByUserId: data.closed_by_user_id === null ? null : Number(data.closed_by_user_id), createdAt: new Date(data.created_at), updatedAt: new Date(data.updated_at) } : null;
    }),
    open: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), openingCash: z.number().min(0).default(0), notes: z.string().max(1000).optional() })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, recordRoles, "collectPayments");
      await requirePaymentDocumentationFeature(access.tenantId);
      if (access.role !== "collector") throw new TRPCError({ code: "FORBIDDEN", message: "جلسة التحصيل الميدانية مخصصة لدور المحصل." });
      const { data, error } = await supabaseAdmin().rpc("powerhub_open_collector_session", { p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_opening_cash: input.openingCash, p_notes: input.notes ?? null });
      if (!error && data?.[0]) return { id: Number((data[0] as { session_id: number | string }).session_id) };
      if (`${error?.message ?? ""}`.includes("COLLECTOR_SESSION_EXISTS")) throw new TRPCError({ code: "CONFLICT", message: "لديك جلسة تحصيل مفتوحة بالفعل لهذه المحطة." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر فتح جلسة التحصيل في Supabase." });
    }),
    close: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), sessionId: z.number().int().positive(), declaredCash: z.number().min(0), notes: z.string().max(1000).optional() })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, recordRoles, "collectPayments");
      await requirePaymentDocumentationFeature(access.tenantId);
      const { data, error } = await supabaseAdmin().rpc("powerhub_close_collector_session", { p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_session_id: input.sessionId, p_declared_cash: input.declaredCash, p_notes: input.notes ?? null, p_allow_foreign_close: access.role !== "collector" });
      if (!error && data?.[0]) return { expectedCash: Number((data[0] as { expected_cash: number | string }).expected_cash), varianceAmount: Number((data[0] as { variance_amount: number | string }).variance_amount) };
      const errorText = `${error?.message ?? ""}`;
      if (errorText.includes("COLLECTOR_SESSION_NOT_FOUND")) throw new TRPCError({ code: "NOT_FOUND", message: "جلسة التحصيل غير موجودة ضمن المحطة المحددة." });
      if (errorText.includes("COLLECTOR_SESSION_CLOSED")) throw new TRPCError({ code: "CONFLICT", message: "تم إغلاق جلسة التحصيل مسبقاً." });
      if (errorText.includes("COLLECTOR_SESSION_FORBIDDEN")) throw new TRPCError({ code: "FORBIDDEN", message: "لا يمكن للمحصل إغلاق جلسة محصل آخر." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر إغلاق جلسة التحصيل في Supabase." });
    }),
  }),

  expenses: router({
    filterAccounts: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteAnyCapability(ctx.user.id, input.siteId, ["manageExpenses", "viewFinancialReports"]);
      const { data: links, error: linksError } = await supabaseAdmin()
        .from("company_account_sites")
        .select("account_id")
        .eq("tenant_id", access.tenantId)
        .eq("site_id", input.siteId)
        .limit(1000);
      if (linksError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل حسابات فلتر المصروفات." });
      const accountIds = Array.from(new Set((links ?? []).map((row) => Number(row.account_id)).filter((id) => Number.isInteger(id) && id > 0)));
      if (!accountIds.length) return [];
      const { data: accounts, error: accountsError } = await supabaseAdmin()
        .from("company_accounts")
        .select("id, name, account_type")
        .eq("tenant_id", access.tenantId)
        .eq("is_active", true)
        .in("id", accountIds)
        .order("id", { ascending: true });
      if (accountsError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل أسماء حسابات فلتر المصروفات." });
      return (accounts ?? []).map((account) => ({ id: Number(account.id), name: account.name, accountType: account.account_type }));
    }),
    list: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      await requireSupabaseSiteAnyCapability(ctx.user.id, input.siteId, ["manageExpenses", "viewFinancialReports"]);
      return listSupabaseExpenses(input.siteId);
    }),
    page: protectedProcedure.input(siteScoped.extend({ limit: z.number().int().min(1).max(200).default(50), cursor: z.string().max(500).optional(), startDate: paymentDocumentationDateKeySchema.optional(), endDate: paymentDocumentationDateKeySchema.optional(), companyAccountId: z.number().int().positive().optional() }).refine((value) => !value.startDate || !value.endDate || value.startDate <= value.endDate, { message: "تاريخ بداية الفترة يجب ألا يتجاوز نهايتها." })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteAnyCapability(ctx.user.id, input.siteId, ["manageExpenses", "viewFinancialReports"]);
      return listSupabaseExpensePage(input.siteId, input, access.tenantId);
    }),
    create: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      generatorId: z.number().int().positive().optional(),
      companyAccountId: z.number().int().positive(),
      category: z.enum(["fuel", "maintenance", "payroll", "parts", "transport", "other"]),
      expenseClassification: z.enum(["operating", "non_operating"]).default("operating"),
      description: z.string().min(2).max(255),
      amount: z.number().positive(),
      referenceNo: z.string().max(120).optional(),
      clientOperationId: z.string().uuid().optional(),
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, createRoles, "manageExpenses");
      const rpcArgs = {
        p_tenant_id: access.tenantId,
        p_site_id: input.siteId,
        p_user_id: ctx.user.id,
        p_generator_id: input.generatorId ?? null,
        p_company_account_id: input.companyAccountId,
        p_category: input.category,
        p_description: input.description,
        p_amount: input.amount,
        p_reference_no: input.referenceNo ?? null,
      };
      // New expense classifications use one transactional, idempotent RPC.
      // Old clients without a key remain compatible for operating expenses.
      if (input.expenseClassification === "non_operating" && !input.clientOperationId) {
        throw new TRPCError({ code: "BAD_REQUEST", message: "تسجيل المصروف غير التشغيلي يتطلب مفتاح عملية ثابتاً." });
      }
      const { data, error } = input.clientOperationId
        ? await supabaseAdmin().rpc("powerhub_create_expense_classified_idempotent", {
            ...rpcArgs,
            p_client_operation_id: input.clientOperationId,
            p_expense_classification: input.expenseClassification,
          })
        : await supabaseAdmin().rpc("powerhub_create_expense_with_account", rpcArgs);
      if (!error && data?.[0]) {
        return {
          id: Number((data[0] as { expense_id: number | string }).expense_id),
          transactionId: Number((data[0] as { transaction_id: number | string }).transaction_id),
          ...(input.clientOperationId ? { replayed: Boolean((data[0] as { replayed?: boolean }).replayed) } : {}),
        };
      }
      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (error?.code === "PGRST202" || /powerhub_create_expense_(?:classified_idempotent|with_account).*schema cache|schema cache.*powerhub_create_expense_/i.test(errorText)) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "دالة تسجيل المصروفات غير متاحة في مخطط Supabase. تم تحديث إعدادات قاعدة البيانات؛ حدّث الصفحة وأعد المحاولة." });
      if (errorText.includes("IDEMPOTENCY_KEY_REUSED")) throw new TRPCError({ code: "CONFLICT", message: "مفتاح العملية مستخدم سابقًا لبيانات مصروف مختلفة؛ أُوقفت إعادة الإرسال للحماية من التكرار." });
      if (errorText.includes("SITE_OUT_OF_SCOPE")) throw new TRPCError({ code: "FORBIDDEN", message: "المحطة غير متاحة ضمن مساحة العمل الحالية." });
      if (errorText.includes("GENERATOR_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "المولد لا يتبع للمحطة المحددة." });
      if (errorText.includes("COMPANY_ACCOUNT_NOT_FOUND")) throw new TRPCError({ code: "NOT_FOUND", message: "حساب الصرف غير موجود أو غير نشط." });
      if (errorText.includes("COMPANY_ACCOUNT_OUT_OF_SCOPE")) throw new TRPCError({ code: "FORBIDDEN", message: "حساب الصرف غير مرتبط بالفرع المحدد." });
      if (errorText.includes("INSUFFICIENT_ACCOUNT_BALANCE")) throw new TRPCError({ code: "BAD_REQUEST", message: "رصيد حساب الصرف لا يكفي لتسجيل هذا المصروف." });
      if (errorText.includes("FINANCIAL_PERIOD_LOCKED")) throw new TRPCError({ code: "FORBIDDEN", message: "الفترة المالية مقفلة؛ لا يمكن تعديل أو إضافة بيانات مالية داخلها." });
      if (errorText.includes("INVALID_EXPENSE_AMOUNT") || errorText.includes("INVALID_EXPENSE_CATEGORY")) throw new TRPCError({ code: "BAD_REQUEST", message: "بيانات المصروف غير صالحة." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تسجيل المصروف في Supabase." });
    }),
  }),

  dashboard: router({
    summary: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const [access, capabilityAccess] = await Promise.all([
        requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "collector", "technician", "viewer"]),
        resolveSupabaseSiteCapabilityAccess(ctx.user.id, input.siteId, ["viewFinancialReports"]),
      ]);
      const summary = await getSupabaseDashboardSummary(input.siteId, access.tenantId);
      return capabilityAccess.allowedCapabilities.length
        ? summary
        : { ...summary, financial: null };
    }),
    allBranchesSummary: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseAllBranchesRole(ctx.user.id, input.siteId, ["manager", "accountant", "viewer"]);
      const canViewFinancial = access.permissions.includes("viewFinancialReports");
      const admin = supabaseAdmin();
      const aggregate = await admin.rpc("powerhub_dashboard_operational_summary", { p_tenant_id: access.tenantId, p_site_id: null });
      if (!aggregate.error) {
        const result = aggregate.data as Record<string, unknown> | null;
        if (!result || typeof result !== "object" || Array.isArray(result)) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل ملخص لوحة التشغيل من Supabase." });
        const generators = result.generators as Record<string, unknown> | null;
        const financial = result.financial as Record<string, unknown> | null;
        return {
          branchCount: Number(result.branchCount ?? 0),
          subscribers: Number(result.subscribers ?? 0),
          generators: { active: Number(generators?.active ?? 0), maintenance: Number(generators?.maintenance ?? 0) },
          financial: canViewFinancial ? {
            invoiced: Number(financial?.invoiced ?? 0), collected: Number(financial?.collected ?? 0),
            outstanding: Number(financial?.outstanding ?? 0), expenses: Number(financial?.expenses ?? 0),
            operatingProfit: Number(financial?.operatingProfit ?? 0),
          } : null,
          energyKwh: Number(result.energyKwh ?? 0),
          failedNotifications: Number(result.failedNotifications ?? 0),
        };
      }
      if (!isMissingDashboardAggregateRpc(aggregate.error, "powerhub_dashboard_operational_summary")) {
        console.error("[PowerHub] dashboard.allBranchesSummary.aggregate failed", { code: aggregate.error.code, message: aggregate.error.message });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل ملخص لوحة التشغيل من Supabase." });
      }
      // Migration-first rollout compatibility: use the paged implementation only when the RPC is not installed.
      const { data: branchRows, error: branchesError } = await admin.from("sites").select("id").eq("tenant_id", access.tenantId).neq("status", "archived");
      if (branchesError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل فروع المستأجر من Supabase." });
      const branchIds = (branchRows ?? []).map((branch) => Number(branch.id));
      if (!branchIds.length) return { branchCount: 0, subscribers: 0, generators: { active: 0, maintenance: 0 }, financial: canViewFinancial ? { invoiced: 0, collected: 0, outstanding: 0, expenses: 0, operatingProfit: 0 } : null, energyKwh: 0, failedNotifications: 0 };
      const [subscriberRows, generatorRows, invoiceRows, expenseRows] = await Promise.all([
        readSupabaseReportPages((from, to) => admin.from("subscribers").select("id, service_status").eq("tenant_id", access.tenantId).in("site_id", branchIds).is("archived_at", null).order("id", { ascending: true }).range(from, to), "تعذر تحميل المشتركين لملخص جميع الأفرع من Supabase."),
        readSupabaseReportPages((from, to) => admin.from("generators").select("status").eq("tenant_id", access.tenantId).in("site_id", branchIds).order("id", { ascending: true }).range(from, to), "تعذر تحميل المولدات لملخص جميع الأفرع من Supabase."),
        canViewFinancial
          ? readSupabaseReportPages((from, to) => admin.from("invoices").select("status, total_amount, paid_amount, balance_due, consumption_kwh").eq("tenant_id", access.tenantId).in("site_id", branchIds).neq("status", "cancelled").neq("status", "draft").order("id", { ascending: true }).range(from, to), "تعذر تحميل الفواتير لملخص جميع الأفرع من Supabase.")
          : Promise.resolve([]),
        canViewFinancial
          ? readSupabaseReportPages((from, to) => admin.from("expenses").select("amount").eq("tenant_id", access.tenantId).in("site_id", branchIds).order("id", { ascending: true }).range(from, to), "تعذر تحميل المصروفات لملخص جميع الأفرع من Supabase.")
          : Promise.resolve([]),
      ]);
      const subscriberIds = subscriberRows.map((row) => Number(row.id)).filter(Number.isInteger);
      const notificationRows: Array<{ status: string }> = [];
      // Bound concurrency to four batches; large tenants should not fan out hundreds of requests at once.
      for (let offset = 0; offset < subscriberIds.length; offset += 800) {
        const notificationPageRequests: Array<Promise<Array<{ status: string }>>> = [];
        const batchEnd = Math.min(offset + 800, subscriberIds.length);
        for (let batchOffset = offset; batchOffset < batchEnd; batchOffset += 200) {
          const subscriberIdBatch = subscriberIds.slice(batchOffset, batchOffset + 200);
          notificationPageRequests.push(readSupabaseReportPages(
            (from, to) => admin.from("notification_messages").select("status").eq("tenant_id", access.tenantId).in("subscriber_id", subscriberIdBatch).order("id", { ascending: true }).range(from, to),
            "تعذر تحميل حالات الإشعارات لجميع الأفرع من Supabase.",
          ));
        }
        notificationRows.push(...(await Promise.all(notificationPageRequests)).flat());
      }
      const invoiceTotals = invoiceRows.reduce((totals, row) => ({
        invoiced: totals.invoiced + Number(row.total_amount ?? 0),
        paid: totals.paid + Number(row.paid_amount ?? 0),
        outstanding: totals.outstanding + Number(row.balance_due ?? 0),
        energy: totals.energy + Number(row.consumption_kwh ?? 0),
      }), { invoiced: 0, paid: 0, outstanding: 0, energy: 0 });
      const expensesTotal = expenseRows.reduce((total, row) => total + Number(row.amount ?? 0), 0);
      return {
        branchCount: branchIds.length,
        subscribers: subscriberRows.filter((row) => row.service_status === "active").length,
        generators: { active: generatorRows.filter((row) => row.status === "active").length, maintenance: generatorRows.filter((row) => row.status === "maintenance").length },
        financial: canViewFinancial ? { invoiced: invoiceTotals.invoiced, collected: invoiceTotals.paid, outstanding: invoiceTotals.outstanding, expenses: expensesTotal, operatingProfit: invoiceTotals.paid - expensesTotal } : null,
        energyKwh: invoiceTotals.energy,
        failedNotifications: notificationRows.filter((row) => row.status === "failed").length,
      };
    }),
    // Lightweight revision fingerprint for dashboard snapshots. This exposes no
    // row data; it lets clients know when server-authoritative aggregates need
    // refetching after an operational Delta feed advances.
    // Each KPI has its own scoped dependency fingerprint. This returns no rows or
    // aggregate values; the UI refreshes the server-owned aggregate that supplies a changed KPI.
    deltaRevision: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      scope: z.enum(["branch", "all"]).default("branch"),
    })).query(async ({ ctx, input }) => {
      const access = input.scope === "all"
        ? await requireSupabaseAllBranchesRole(ctx.user.id, input.siteId, ["manager", "accountant", "viewer"])
        : await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "collector", "technician", "viewer"]);
      const entityTypes = DASHBOARD_KPI_REVISION_ENTITIES;
      let query = supabaseAdmin().from("powerhub_sync_scope_state")
        .select("site_id,entity_type,last_cursor")
        .eq("tenant_id", access.tenantId)
        .in("entity_type", entityTypes)
        .order("site_id", { ascending: true })
        .order("entity_type", { ascending: true });
      if (input.scope === "branch") query = query.eq("site_id", input.siteId);
      const { data, error } = await query;
      if (error) {
        console.error("[PowerHub] dashboard.deltaRevision failed", { code: error.code, message: error.message });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من تحديث مؤشرات لوحة التحكم." });
      }
      const revisions = buildDashboardKpiRevisions(data ?? []);
      // Keep a combined fingerprint for old diagnostic consumers; KPI refreshes
      // use the independent scoped revisions above.
      const revision = createHash("sha256").update(JSON.stringify(revisions)).digest("hex");
      return { revision, revisions, realtimeTopic: input.scope === "all" ? `powerhub:tenant:${access.tenantId}:all` : `powerhub:tenant:${access.tenantId}:site:${input.siteId}`, observedAt: new Date().toISOString(), scope: input.scope, siteId: input.siteId };
    }),
    activeSubscribersKpi: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      scope: z.enum(["branch", "all"]).default("branch"),
    })).query(async ({ ctx, input }) => {
      let tenantId: number;
      let siteIds: number[];
      if (input.scope === "branch") {
        const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"], "viewFinancialReports");
        tenantId = access.tenantId;
        siteIds = [input.siteId];
      } else {
        const access = await requireSupabaseAllBranchesRole(ctx.user.id, input.siteId, ["manager", "accountant", "viewer"], "viewFinancialReports");
        tenantId = access.tenantId;
        const { data, error } = await supabaseAdmin().from("sites")
          .select("id")
          .eq("tenant_id", tenantId)
          .neq("status", "archived");
        if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحديد الأفرع لمؤشر المشتركين النشطين." });
        siteIds = (data ?? []).map((row) => Number(row.id)).filter((id) => Number.isSafeInteger(id) && id > 0);
      }
      if (!siteIds.length) return { metric: "activeSubscribers" as const, value: 0, scope: input.scope, siteId: input.siteId };
      const { count, error } = await supabaseAdmin().from("subscribers")
        .select("id", { count: "exact", head: true })
        .eq("tenant_id", tenantId)
        .in("site_id", siteIds)
        .eq("service_status", "active");
      if (error) {
        console.error("[PowerHub] dashboard.activeSubscribersKpi failed", { code: error.code, message: error.message });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل عدد المشتركين النشطين." });
      }
      return { metric: "activeSubscribers" as const, value: count ?? 0, scope: input.scope, siteId: input.siteId };
    }),
    // Each period KPI has its own tRPC cache key and small response. Invoice-only
    // metrics do not read payments, and the collection-only metric does not read invoices.
    periodKpi: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      scope: z.enum(["branch", "all"]).default("branch"),
      metric: z.enum(["periodInvoiced", "periodCollected", "collectionRate", "periodOverdue"]),
      startDate: paymentDocumentationDateKeySchema,
      endDate: paymentDocumentationDateKeySchema,
      boundaryMode: z.enum(["gaza", "utc"]).default("gaza"),
    }).refine((input) => input.startDate <= input.endDate, {
      message: "يجب أن يكون تاريخ بداية الفترة قبل تاريخ نهايتها أو مساوياً لها.",
    })).query(async ({ ctx, input }) => {
      let tenantId: number;
      let siteRows: Array<{ id: number; name: string }>;
      if (input.scope === "branch") {
        const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"], "viewFinancialReports");
        tenantId = access.tenantId;
        const { data, error } = await supabaseAdmin().from("sites")
          .select("id, name")
          .eq("tenant_id", tenantId)
          .eq("id", input.siteId)
          .neq("status", "archived")
          .limit(1);
        if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل بيانات الفرع لمؤشر الفترة." });
        siteRows = (data ?? []).map((row) => ({ id: Number(row.id), name: String(row.name ?? "فرع غير محدد") }));
      } else {
        const access = await requireSupabaseAllBranchesRole(ctx.user.id, input.siteId, ["manager", "accountant", "viewer"], "viewFinancialReports");
        tenantId = access.tenantId;
        const { data, error } = await supabaseAdmin().from("sites")
          .select("id, name")
          .eq("tenant_id", tenantId)
          .neq("status", "archived")
          .order("created_at", { ascending: true });
        if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل الأفرع لمؤشر الفترة." });
        siteRows = (data ?? []).map((row) => ({ id: Number(row.id), name: String(row.name ?? "فرع غير محدد") }));
      }

      const siteIds = siteRows.map((site) => site.id);
      const start = input.boundaryMode === "utc"
        ? new Date(`${input.startDate}T00:00:00.000Z`)
        : paymentDocumentationGazaDateBoundary(input.startDate);
      const nextDate = paymentDocumentationNextDateKey(input.endDate);
      const endExclusive = input.boundaryMode === "utc"
        ? new Date(`${nextDate}T00:00:00.000Z`)
        : paymentDocumentationGazaDateBoundary(nextDate);
      const needsInvoices = input.metric !== "periodCollected";
      const needsPayments = input.metric === "periodCollected" || input.metric === "collectionRate";
      const [invoiceRows, paymentRows] = siteIds.length ? await Promise.all([
        needsInvoices
          ? listSupabaseReportInvoices({ tenantId, siteIds, start, endExclusive, summaryOnly: true })
          : Promise.resolve([]),
        needsPayments
          ? listSupabaseReportPayments({ tenantId, siteIds, start, endExclusive, summaryOnly: true })
          : Promise.resolve([]),
      ]) : [[], []];

      const branchNameById = new Map(siteRows.map((site) => [site.id, site.name]));
      const invoices = invoiceRows
        .filter((invoice) => invoice.status !== "cancelled" && invoice.status !== "draft")
        .map((invoice) => ({
          id: invoice.id,
          siteId: invoice.siteId,
          siteName: branchNameById.get(invoice.siteId) ?? "فرع غير محدد",
          subscriberId: invoice.subscriberId,
          subscriberName: "",
          subscriberNo: "",
          invoiceNo: invoice.invoiceNo,
          issueDate: invoice.issueDate,
          dueDate: invoice.dueDate,
          totalAmount: invoice.totalAmount,
          paidAmount: invoice.paidAmount,
          balanceDue: invoice.balanceDue,
          status: invoice.status,
        }));
      const metrics = buildDashboardPeriodMetrics({
        scope: input.scope,
        startDate: input.startDate,
        endDate: input.endDate,
        invoices,
        payments: paymentRows.map(({ payment }) => ({ status: payment.status, amount: payment.invoiceAppliedAmount })),
        includeDetails: false,
      });
      const value = input.metric === "periodInvoiced"
        ? metrics.summary.invoiced
        : input.metric === "periodCollected"
          ? metrics.summary.collected
          : input.metric === "collectionRate"
            ? metrics.summary.collectionRate
            : metrics.summary.overdue;
      return {
        metric: input.metric,
        value,
        auxiliaryCount: input.metric === "periodOverdue" ? metrics.summary.overdueSubscriberCount : null,
        range: metrics.range,
        scope: metrics.scope,
        siteId: input.siteId,
      };
    }),
    financialKpi: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      scope: z.enum(["branch", "all"]).default("branch"),
      metric: z.enum(["expenses", "netCash", "currentArrears"]),
    })).query(async ({ ctx, input }) => {
      let tenantId: number;
      let siteIds: number[];
      if (input.scope === "branch") {
        const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"]);
        tenantId = access.tenantId;
        siteIds = [input.siteId];
      } else {
        const access = await requireSupabaseAllBranchesRole(ctx.user.id, input.siteId, ["manager", "accountant", "viewer"]);
        tenantId = access.tenantId;
        const { data, error } = await supabaseAdmin().from("sites")
          .select("id")
          .eq("tenant_id", tenantId)
          .neq("status", "archived");
        if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحديد الأفرع للمؤشر المالي." });
        siteIds = (data ?? []).map((row) => Number(row.id)).filter((id) => Number.isSafeInteger(id) && id > 0);
      }

      const now = new Date();
      const monthStart = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), 1));
      const nextMonthStart = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth() + 1, 1));
      const admin = supabaseAdmin();
      let expenseRows: Array<{ amount: number | string }> = [];
      let paymentRows: Array<{ invoice_applied_amount: number | string; status: string }> = [];
      let arrearsRows: Array<{
        site_id: number | string;
        subscriber_id: number | string;
        due_date: string;
        balance_due: number | string;
        status: string;
      }> = [];

      if (siteIds.length && (input.metric === "expenses" || input.metric === "netCash")) {
        expenseRows = await readSupabaseReportPages((from, to) =>
          admin.from("expenses")
            .select("amount")
            .eq("tenant_id", tenantId)
            .in("site_id", siteIds)
            .gte("occurred_at", monthStart.toISOString())
            .lt("occurred_at", nextMonthStart.toISOString())
            .order("id", { ascending: true })
            .range(from, to),
        "تعذر تحميل مصروفات الشهر لمؤشر لوحة التحكم.");
      }
      if (siteIds.length && input.metric === "netCash") {
        paymentRows = await readSupabaseReportPages((from, to) =>
          admin.from("payments")
            .select("invoice_applied_amount, status")
            .eq("tenant_id", tenantId)
            .in("site_id", siteIds)
            .in("payment_purpose", ["invoice_collection", "invoice_collection_with_credit"])
            .gte("paid_at", monthStart.toISOString())
            .lt("paid_at", nextMonthStart.toISOString())
            .eq("status", "completed")
            .order("id", { ascending: true })
            .range(from, to),
        "تعذر تحميل تحصيلات الشهر لصافي النقد.");
      }
      if (siteIds.length && input.metric === "currentArrears") {
        arrearsRows = await readSupabaseReportPages((from, to) =>
          admin.from("invoices")
            .select("site_id, subscriber_id, due_date, balance_due, status")
            .eq("tenant_id", tenantId)
            .in("site_id", siteIds)
            .not("status", "in", "(cancelled,draft)")
            .gt("balance_due", 0)
            .order("id", { ascending: true })
            .range(from, to),
        "تعذر تحميل الذمم الحالية لمؤشر لوحة التحكم.");
      }

      const result = buildDashboardFinancialKpi({
        metric: input.metric as DashboardFinancialKpiMetric,
        expenses: expenseRows,
        payments: paymentRows.map((row) => ({ amount: row.invoice_applied_amount, status: row.status })),
        arrears: arrearsRows.map((row) => ({
          siteId: row.site_id,
          subscriberId: row.subscriber_id,
          dueDate: row.due_date,
          balanceDue: row.balance_due,
          status: row.status,
        })),
        now,
      });
      return { ...result, scope: input.scope, siteId: input.siteId, observedAt: now.toISOString() };
    }),
    financialOverview: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      scope: z.enum(["branch", "all"]).default("branch"),
      includeDetails: z.boolean().default(true),
    })).query(async ({ ctx, input }) => {
      await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"], "viewFinancialReports");
      if (input.scope === "branch") {
        const site = await getSupabaseSite(input.siteId);
        return getSupabaseFinancialOverview(site, input.includeDetails);
      }
      const access = await requireSupabaseAllBranchesRole(ctx.user.id, input.siteId, ["manager", "accountant", "viewer"], "viewFinancialReports");
      const admin = supabaseAdmin();
      const aggregate = await admin.rpc("powerhub_dashboard_financial_overview", {
        p_tenant_id: access.tenantId, p_site_id: null, p_now: new Date().toISOString(),
        p_include_details: input.includeDetails,
      });
      if (!aggregate.error) {
        const result = aggregate.data;
        if (!result || typeof result !== "object" || Array.isArray(result)) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل الملخص المالي من Supabase." });
        return result;
      }
      if (!isMissingDashboardAggregateRpc(aggregate.error, "powerhub_dashboard_financial_overview")) {
        console.error("[PowerHub] dashboard.financialOverview.all.aggregate failed", { code: aggregate.error.code, message: aggregate.error.message });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل الملخص المالي من Supabase." });
      }
      // Keep the paged fallback for databases that have not received the aggregate migration yet.
      const { data: branchRows, error: branchesError } = await admin.from("sites").select("id, name").eq("tenant_id", access.tenantId).neq("status", "archived").order("created_at", { ascending: false });
      if (branchesError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل فروع التقرير المالي من Supabase." });
      const branchIds = (branchRows ?? []).map((branch) => Number(branch.id));
      if (!branchIds.length) return buildFinancialOverview({ branches: [], invoices: [], payments: [], expenses: [] });
      const [invoiceRows, paymentRows, expenseRows, subscriberRows] = await Promise.all([
        readSupabaseReportPages((from, to) => admin.from("invoices").select("id, site_id, subscriber_id, invoice_no, issue_date, due_date, total_amount, paid_amount, balance_due, status").eq("tenant_id", access.tenantId).in("site_id", branchIds).not("status", "in", "(cancelled,draft)").order("id", { ascending: true }).range(from, to), "تعذر تحميل فواتير ملخص جميع الأفرع من Supabase."),
        readSupabaseReportPages((from, to) => admin.from("payments").select("site_id, subscriber_id, invoice_applied_amount, status, payment_purpose, paid_at").eq("tenant_id", access.tenantId).in("site_id", branchIds).eq("status", "completed").in("payment_purpose", ["invoice_collection", "invoice_collection_with_credit"]).order("id", { ascending: true }).range(from, to), "تعذر تحميل تحصيلات ملخص جميع الأفرع من Supabase."),
        readSupabaseReportPages((from, to) => admin.from("expenses").select("site_id, amount, occurred_at").eq("tenant_id", access.tenantId).in("site_id", branchIds).order("id", { ascending: true }).range(from, to), "تعذر تحميل مصروفات ملخص جميع الأفرع من Supabase."),
        readSupabaseReportPages((from, to) => admin.from("subscribers").select("id, site_id, full_name, subscriber_no, service_status").eq("tenant_id", access.tenantId).in("site_id", branchIds).order("id", { ascending: true }).range(from, to), "تعذر تحميل المشتركين لملخص جميع الأفرع من Supabase."),
      ]);
      const subscribersById = new Map(subscriberRows.map((subscriber) => [Number(subscriber.id), subscriber]));
      const subscriberCountBySite = new Map<number, number>();
      for (const subscriber of subscriberRows) { if (subscriber.service_status === "active") { const siteId = Number(subscriber.site_id); subscriberCountBySite.set(siteId, (subscriberCountBySite.get(siteId) ?? 0) + 1); } }
      const overview = buildFinancialOverview({
        branches: (branchRows ?? []).map((branch) => ({ id: Number(branch.id), name: branch.name, activeSubscribers: subscriberCountBySite.get(Number(branch.id)) ?? 0 })),
        invoices: invoiceRows.flatMap((invoice) => {
          const subscriber = subscribersById.get(Number(invoice.subscriber_id));
          return subscriber ? [{ id: Number(invoice.id), siteId: Number(invoice.site_id), subscriberId: Number(invoice.subscriber_id), subscriberName: subscriber.full_name, subscriberNo: subscriber.subscriber_no, invoiceNo: invoice.invoice_no, issueDate: new Date(invoice.issue_date), dueDate: new Date(invoice.due_date), totalAmount: Number(invoice.total_amount), paidAmount: Number(invoice.paid_amount), balanceDue: Number(invoice.balance_due), status: invoice.status }] : [];
        }),
        payments: paymentRows.map((payment) => ({ siteId: Number(payment.site_id), subscriberId: Number(payment.subscriber_id), amount: Number(payment.invoice_applied_amount ?? 0), status: payment.status, paidAt: new Date(payment.paid_at) })),
        expenses: expenseRows.map((expense) => ({ siteId: Number(expense.site_id), amount: Number(expense.amount), occurredAt: new Date(expense.occurred_at) })),
      });
      return input.includeDetails ? overview : { ...overview, outstandingInvoices: [] };
    }),

    periodMetrics: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      scope: z.enum(["branch", "all"]).default("branch"),
      startDate: paymentDocumentationDateKeySchema,
      endDate: paymentDocumentationDateKeySchema,
      includeDetails: z.boolean().default(true),
    }).refine((input) => input.startDate <= input.endDate, {
      message: "يجب أن يكون تاريخ بداية الفترة قبل تاريخ نهايتها أو مساوياً لها.",
    })).query(async ({ ctx, input }) => {
      let tenantId: number;
      let siteRows: Array<{ id: number; name: string }>;
      if (input.scope === "branch") {
        const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"], "viewFinancialReports");
        tenantId = access.tenantId;
        const { data, error } = await supabaseAdmin().from("sites")
          .select("id, name")
          .eq("tenant_id", tenantId)
          .eq("id", input.siteId)
          .neq("status", "archived")
          .limit(1);
        if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل بيانات الفرع لمؤشرات الفترة." });
        siteRows = (data ?? []).map((row) => ({ id: Number(row.id), name: String(row.name ?? "فرع غير محدد") }));
      } else {
        const access = await requireSupabaseAllBranchesRole(ctx.user.id, input.siteId, ["manager", "accountant", "viewer"], "viewFinancialReports");
        tenantId = access.tenantId;
        const { data, error } = await supabaseAdmin().from("sites")
          .select("id, name")
          .eq("tenant_id", tenantId)
          .neq("status", "archived")
          .order("created_at", { ascending: true });
        if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل الأفرع لمؤشرات الفترة." });
        siteRows = (data ?? []).map((row) => ({ id: Number(row.id), name: String(row.name ?? "فرع غير محدد") }));
      }

      const siteIds = siteRows.map((site) => site.id);
      // Date filters are entered and displayed in the Gaza billing timezone; use its exact local day boundaries.
      const start = paymentDocumentationGazaDateBoundary(input.startDate);
      const endExclusive = paymentDocumentationGazaDateBoundary(paymentDocumentationNextDateKey(input.endDate));
      if (!siteIds.length) {
        return buildDashboardPeriodMetrics({
          scope: input.scope,
          startDate: input.startDate,
          endDate: input.endDate,
          invoices: [],
          payments: [],
        });
      }

      const [invoiceRows, paymentRows] = await Promise.all([
        listSupabaseReportInvoices({ tenantId, siteIds, start, endExclusive, summaryOnly: !input.includeDetails }),
        listSupabaseReportPayments({ tenantId, siteIds, start, endExclusive, summaryOnly: !input.includeDetails }),
      ]);
      const eligibleInvoices = invoiceRows.filter((invoice) => invoice.status !== "cancelled" && invoice.status !== "draft");
      // The dashboard needs only four aggregate KPIs. Avoid a second large subscriber lookup
      // and invoice-detail serialization until the user opens the arrears workspace.
      const subscriberRows = input.includeDetails
        ? await listSupabaseReportSubscribers({
            tenantId,
            siteIds,
            subscriberIds: eligibleInvoices.map((invoice) => invoice.subscriberId),
          })
        : [];
      const subscribersById = new Map(subscriberRows.map((subscriber) => [subscriber.id, subscriber]));
      const branchNameById = new Map(siteRows.map((site) => [site.id, site.name]));
      const invoices = eligibleInvoices.map((invoice) => {
        const subscriber = subscribersById.get(invoice.subscriberId);
        return {
          id: invoice.id,
          siteId: invoice.siteId,
          siteName: branchNameById.get(invoice.siteId) ?? "فرع غير محدد",
          subscriberId: invoice.subscriberId,
          subscriberName: subscriber?.fullName ?? "مشترك غير محدد",
          subscriberNo: subscriber?.subscriberNo ?? "—",
          invoiceNo: invoice.invoiceNo,
          issueDate: invoice.issueDate,
          dueDate: invoice.dueDate,
          totalAmount: invoice.totalAmount,
          paidAmount: invoice.paidAmount,
          balanceDue: invoice.balanceDue,
          status: invoice.status,
        };
      });

      return buildDashboardPeriodMetrics({
        scope: input.scope,
        startDate: input.startDate,
        endDate: input.endDate,
        invoices,
        payments: paymentRows.map(({ payment }) => ({ status: payment.status, amount: payment.invoiceAppliedAmount })),
        includeDetails: input.includeDetails,
      });
    }),
  }),

  settlements: router({
    list: protectedProcedure.input(siteScoped.extend({ branchId: z.number().int().positive().optional(), allBranches: z.boolean().optional() })).query(async ({ ctx, input }) => {
      const targetSiteId = input.branchId ?? input.siteId;
      const access = input.allBranches
        ? await requireSupabaseAllBranchesRole(ctx.user.id, input.siteId, ["manager", "accountant"], "viewFinancialReports")
        : await requireSupabaseSiteRole(ctx.user.id, targetSiteId, ["owner", "manager", "accountant", "viewer"], "viewFinancialReports");
      const { data, error } = await supabaseAdmin().from("financial_settlements")
        .select("id, tenant_id, site_id, period_start, period_end, total_collected, total_expenses, book_profit, actual_cash, difference, cash_opening_balance, cash_inflows, cash_outflows, book_cash_balance, ledger_reconciliation_status, ledger_snapshot, notes, status, created_by_user_id, approved_by_user_id, locked_at, created_at, updated_at")
        .eq("tenant_id", access.tenantId)
        .in("site_id", input.allBranches
          ? (await supabaseAdmin().from("sites").select("id").eq("tenant_id", access.tenantId).neq("status", "archived")).data?.map((site) => Number(site.id)) ?? []
          : [targetSiteId])
        .order("period_start", { ascending: false })
        .limit(300);
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل التسويات المالية من Supabase." });
      return (data ?? []).map((row) => ({
        id: Number(row.id), tenantId: Number(row.tenant_id), siteId: Number(row.site_id),
        periodStart: new Date(row.period_start), periodEnd: new Date(row.period_end),
        totalCollected: String(row.total_collected), totalExpenses: String(row.total_expenses), bookProfit: String(row.book_profit),
        actualCash: row.actual_cash === null ? null : String(row.actual_cash),
        difference: row.ledger_reconciliation_status === "reconciled" && row.difference != null ? String(row.difference) : null,
        cashOpeningBalance: row.cash_opening_balance == null ? null : String(row.cash_opening_balance),
        cashInflows: row.cash_inflows == null ? null : String(row.cash_inflows),
        cashOutflows: row.cash_outflows == null ? null : String(row.cash_outflows),
        bookCashBalance: row.book_cash_balance == null ? null : String(row.book_cash_balance),
        ledgerReconciliationStatus: row.ledger_reconciliation_status ?? "legacy",
        ledgerBreakdown: normalizeSettlementLedgerSnapshot(row.ledger_snapshot),
        notes: row.notes, status: row.status,
        createdByUserId: Number(row.created_by_user_id),
        approvedByUserId: row.approved_by_user_id === null ? null : Number(row.approved_by_user_id),
        lockedAt: row.locked_at ? new Date(row.locked_at) : null,
        createdAt: new Date(row.created_at), updatedAt: new Date(row.updated_at),
      }));
    }),
    preview: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      periodStart: z.string().datetime(),
      periodEnd: z.string().datetime(),
    }).refine((value) => value.periodStart < value.periodEnd, {
      message: "بداية الفترة يجب أن تسبق نهايتها.",
    })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id,input.siteId,["owner","manager","accountant"],"manageExpenses");
      const { data, error } = await supabaseAdmin().rpc("powerhub_financial_settlement_preview", {
        p_tenant_id: access.tenantId,
        p_site_id: input.siteId,
        p_period_start: input.periodStart,
        p_period_end: input.periodEnd,
      });
      if (error) throw new TRPCError({ code: "BAD_REQUEST", message: error.message.includes("INVALID_SETTLEMENT_PERIOD") ? "نطاق فترة التسوية غير صحيح." : "تعذر احتساب ملخص التسوية من الدفاتر." });
      const row = (data ?? {}) as Record<string, unknown>;
      const reconciliation = (row.reconciliation ?? {}) as Record<string, unknown>;
      const rawCashBreakdown = (row.cashBreakdown ?? {}) as Record<string, unknown>;
      const cashInflowsBreakdown = (rawCashBreakdown.inflows ?? {}) as Record<string, unknown>;
      const cashOutflowsBreakdown = (rawCashBreakdown.outflows ?? {}) as Record<string, unknown>;
      return {
        totalCollected: Number(row.totalCollected ?? 0),
        totalExpenses: Number(row.totalExpenses ?? 0),
        bookProfit: Number(row.bookProfit ?? 0),
        cashOpeningBalance: Number(row.cashOpeningBalance ?? 0),
        cashInflows: Number(row.cashInflows ?? 0),
        cashOutflows: Number(row.cashOutflows ?? 0),
        bookCashBalance: row.bookCashBalance === null ? null : Number(row.bookCashBalance ?? 0),
        cashBalanceComplete: row.cashBalanceComplete === true,
        isReconciled: row.isReconciled === true,
        subscriberCreditCreated: Number(row.subscriberCreditCreated ?? 0),
        securityDepositReceived: Number(row.securityDepositReceived ?? 0),
        securityDepositRefunded: Number(row.securityDepositRefunded ?? 0),
        supplierPaymentAmount: Number(row.supplierPaymentAmount ?? 0),
        supplierPurchaseInvoiceAmount: Number(row.supplierPurchaseInvoiceAmount ?? 0),
        supplierReturnCreditAmount: Number(row.supplierReturnCreditAmount ?? 0),
        supplierReturnRefundAmount: Number(row.supplierReturnRefundAmount ?? 0),
        operatingExpensesByCategory: row.operatingExpensesByCategory ?? {},
        cashBreakdown: {
          inflows: {
            subscriberCollections: Number(cashInflowsBreakdown.subscriberCollections ?? 0),
            otherCollections: Number(cashInflowsBreakdown.otherCollections ?? 0),
            securityDepositReceipts: Number(cashInflowsBreakdown.securityDepositReceipts ?? 0),
            supplierReturnRefunds: Number(cashInflowsBreakdown.supplierReturnRefunds ?? 0),
            otherDeposits: Number(cashInflowsBreakdown.otherDeposits ?? 0),
            transfersIn: Number(cashInflowsBreakdown.transfersIn ?? 0),
            accountOpeningBalanceAdded: Number(cashInflowsBreakdown.accountOpeningBalanceAdded ?? 0),
          },
          outflows: {
            operatingExpenses: Number(cashOutflowsBreakdown.operatingExpenses ?? 0),
            supplierPayments: Number(cashOutflowsBreakdown.supplierPayments ?? 0),
            securityDepositRefunds: Number(cashOutflowsBreakdown.securityDepositRefunds ?? 0),
            otherPaymentRefunds: Number(cashOutflowsBreakdown.otherPaymentRefunds ?? 0),
            otherWithdrawals: Number(cashOutflowsBreakdown.otherWithdrawals ?? 0),
            transfersOut: Number(cashOutflowsBreakdown.transfersOut ?? 0),
          },
        },
        reconciliation: {
          issueCount: Number(reconciliation.issueCount ?? 0),
          status: String(reconciliation.status ?? "unknown"),
          paymentCashMismatchCount: Number(reconciliation.paymentCashMismatchCount ?? 0),
          expenseCashMismatchCount: Number(reconciliation.expenseCashMismatchCount ?? 0),
          supplierPaymentCashMismatchCount: Number(reconciliation.supplierPaymentCashMismatchCount ?? 0),
          supplierReturnCashMismatchCount: Number(reconciliation.supplierReturnCashMismatchCount ?? 0),
          unlinkedAccountMovementCount: Number(reconciliation.unlinkedAccountMovementCount ?? 0),
          orphanReferenceMovementCount: Number(reconciliation.orphanReferenceMovementCount ?? 0),
          unallocatedSharedOpeningBalance: Number(reconciliation.unallocatedSharedOpeningBalance ?? 0),
        },
      };
    }),
    create: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      periodStart: z.string().datetime(),
      periodEnd: z.string().datetime(),
      actualCash: z.number().nonnegative().optional(),
      notes: z.string().max(2000).optional(),
    }).refine((value) => value.periodStart < value.periodEnd, {
      message: "بداية الفترة يجب أن تسبق نهايتها.",
    })).mutation(async ({ctx,input}) => {
      const access = await requireSupabaseSiteRole(ctx.user.id,input.siteId,["owner","manager","accountant"],"manageExpenses");
      const { data, error } = await supabaseAdmin().rpc("powerhub_create_financial_settlement", {
        p_tenant_id: access.tenantId,
        p_site_id: input.siteId,
        p_user_id: ctx.user.id,
        p_period_start: input.periodStart,
        p_period_end: input.periodEnd,
        p_actual_cash: input.actualCash ?? null,
        p_notes: input.notes ?? null,
      });
      if (error) throw new TRPCError({
        code: "BAD_REQUEST",
        message: error.message.includes("INVALID_SETTLEMENT_PERIOD") ? "بداية الفترة يجب أن تسبق نهايتها."
          : error.message.includes("SETTLEMENT_PERIOD_OVERLAPS_LOCKED") ? "تتداخل الفترة مع تسوية مقفلة."
          : error.message.includes("SETTLEMENT_LEDGER_RECONCILIATION_FAILED") ? "لا يمكن حفظ التسوية: توجد حركات مالية غير مرتبطة أو رصيد افتتاحي مشترك لا يمكن إسناده بأمان."
          : error.message.includes("SETTLEMENT_SOURCE_LEDGER_CHANGED") ? "تغيرت القيود المالية بعد إعداد المسودة؛ أعد احتساب التسوية وأنشئ مسودة جديدة قبل إرسالها."
          : "تعذر إنشاء التسوية المالية من الدفاتر.",
      });
      const id = Number((data as Array<{settlement_id:number}> | null)?.[0]?.settlement_id);
      if (!id) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"لم تُعد دالة التسوية معرفاً صالحاً."});
      return {id};
    }),
    exceptionalEdit: protectedProcedure.input(z.object({ siteId:z.number().int().positive(), entityType:z.enum(["invoice","payment","expense"]), entityId:z.number().int().positive(), reason:z.string().trim().min(10,"سبب التصحيح يجب ألا يقل عن 10 أحرف.").max(1000), changes:z.object({ description:z.string().trim().min(2).max(255).optional(), referenceNo:z.string().trim().max(120).optional(), dueDate:z.date().optional(), category:z.enum(["fuel","maintenance","payroll","parts","transport","other"]).optional() }).refine((value)=>Object.keys(value).length>0,{message:"أدخل حقلاً واحداً على الأقل للتعديل."}) })).mutation(async({ctx,input})=>{ const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,["manager"],"manageExpenses"); const {data,error}=await supabaseAdmin().rpc("powerhub_exceptional_locked_edit",{p_tenant_id:access.tenantId,p_site_id:input.siteId,p_user_id:ctx.user.id,p_entity_type:input.entityType,p_entity_id:input.entityId,p_reason:input.reason,p_description:input.changes.description??null,p_reference_no:input.changes.referenceNo??null,p_due_date:input.changes.dueDate?.toISOString()??null,p_category:input.changes.category??null}); if(error) throw new TRPCError({code:error.message.includes("OUT_OF_SCOPE")?"NOT_FOUND":"BAD_REQUEST",message:error.message.includes("NOT_LOCKED")?"هذه العملية ليست ضمن فترة مقفلة.":error.message.includes("INVALID_EXCEPTIONAL_FIELDS")?"الحقول المسموح تعديلها لهذا النوع غير موجودة.":"تعذر تنفيذ التصحيح الاستثنائي."}); const result=(data as Array<{before_data:unknown;after_data:unknown}>|null)?.[0]; if(!result) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"لم تُعد دالة التصحيح استجابة صالحة."}); return {success:true,before:result.before_data,after:result.after_data}; }),
    setStatus: protectedProcedure.input(z.object({ siteId:z.number().int().positive(), settlementId:z.number().int().positive(), status:z.enum(["submitted","approved","locked"]) })).mutation(async({ctx,input})=>{ const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,["owner","manager","accountant"],"manageExpenses"); const {data,error}=await supabaseAdmin().rpc("powerhub_set_financial_settlement_status",{p_tenant_id:access.tenantId,p_site_id:input.siteId,p_user_id:ctx.user.id,p_settlement_id:input.settlementId,p_status:input.status}); if(error) throw new TRPCError({code:error.message.includes("OUT_OF_SCOPE")?"NOT_FOUND":error.message.includes("CREATOR_CANNOT_APPROVE")?"FORBIDDEN":"BAD_REQUEST",message:error.message.includes("CREATOR_CANNOT_APPROVE")?"لا يمكن لمنشئ التسوية اعتمادها؛ يجب أن يعتمدها مستخدم آخر.":error.message.includes("SOURCE_FINGERPRINT_REQUIRED")?"هذه المسودة أُنشئت قبل تفعيل بصمة مصادر الدفاتر؛ أنشئ تسوية جديدة قبل إرسالها أو اعتمادها أو إقفالها.":error.message.includes("SOURCE_LEDGER_CHANGED")?"تغيرت القيود المالية منذ إعداد التسوية؛ لا يمكن إرسالها أو اعتمادها أو إقفالها قبل إنشاء تسوية محدثة.":error.message.includes("LEDGER_RECONCILIATION_FAILED")?"تعذرت مطابقة الدفاتر المالية؛ راجع مصادر الحركة النقدية قبل المتابعة.":error.message.includes("MUST_BE_SUBMITTED")?"يجب إرسال التسوية للمراجعة قبل اعتمادها.":error.message.includes("MUST_BE_APPROVED")?"يجب اعتماد التسوية قبل قفلها.":error.message.includes("ALREADY_LOCKED")?"التسوية مقفلة ولا يمكن تعديلها.":error.message.includes("INVALID_SETTLEMENT_TRANSITION")?"انتقال حالة التسوية غير مسموح.":"تعذر تحديث حالة التسوية."}); if(!Number((data as Array<{settlement_id:number}>|null)?.[0]?.settlement_id)) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"لم تُعد دالة التسوية استجابة صالحة."}); return {success:true}; }),
  }),
  reports: router({
    currentPosition: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      // No date filter: cash, liabilities and receivables are as-of-now balances.
      const access = await requireSupabaseSiteRole(
        ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"], "viewFinancialReports"
      );
      const { data, error } = await supabaseAdmin().rpc("powerhub_financial_current_position_v2", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId,
      });
      if (error || !data || typeof data !== "object" || Array.isArray(data)) {
        console.error("[PowerHub] financial current position unavailable", { code: error?.code ?? "INVALID_RESPONSE" });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR",
          message: "تعذر تحميل المركز المالي الحالي؛ تحقّق من ترحيل التقرير وإمكانية الاتصال بالخادم." });
      }
      const result = data as Record<string, unknown>;
      const amount = (name: string) => {
        const numeric = Number(result[name]);
        if (result[name] == null || !Number.isFinite(numeric)) {
          throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "أعادت قاعدة البيانات رصيداً مالياً غير صالح." });
        }
        return numeric;
      };
      if (Number(result.scopeSiteId) !== input.siteId) {
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعارض نطاق الفرع في المركز المالي." });
      }
      if (amount("inventoryValuationIssueCount") > 0 || amount("subscriberLiabilityIssueCount") > 0) {
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR",
          message: "توجد حركة مخزون أو رصيد مشترك يحتاج إلى تسوية؛ لا يمكن عرض قيمة مالية غير موثوقة." });
      }
      const accounts = Array.isArray(result.accounts) ? result.accounts : [];
      return {
        asOf: String(result.asOf ?? new Date().toISOString()),
        cashBalance: amount("cashBalance"),
        supplierPayables: amount("supplierPayables"),
        supplierPrepayments: amount("supplierPrepayments"),
        employeeAdvances: amount("employeeAdvances"),
        subscriberReceivables: amount("subscriberReceivables"),
        inventoryValue: amount("inventoryValue"),
        subscriberCreditLiability: amount("subscriberCreditLiability"),
        securityDepositLiability: amount("securityDepositLiability"),
        approvedPayrollPayable: amount("approvedPayrollPayable"),
        accountCount: amount("accountCount"),
        sharedAccountCount: amount("sharedAccountCount"),
        accounts: accounts.map((account) => {
          const item = account as Record<string, unknown>;
          const balance = Number(item.balance);
          if (!Number.isFinite(balance)) throw new TRPCError({
            code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من رصيد حساب الشركة." });
          return { id: Number(item.id), name: String(item.name), type: String(item.type),
            balance, shared: item.shared === true };
        }),
      };
    }),

    // Explicit, on-demand tenant-wide financial position for users with multiple authorized sites.
    // Account balances are deduplicated by account ID; site-level ledger balances are additive.
    allSitesCurrentPosition: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const anchor = await requireSupabaseSiteRole(
        ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"], "viewFinancialReports"
      );
      await requireTenantMultiBranchEntitlement(anchor.tenantId);
      const accessible = await listSupabaseAccessibleSites(ctx.user.id, isActivePlatformAdmin(ctx.user));
      const candidateSites = accessible
        .filter(site => site.tenantId === anchor.tenantId && site.status !== "archived")
        .sort((a, b) => a.id - b.id);
      if (candidateSites.length > 40) {
        throw new TRPCError({code:"PRECONDITION_FAILED",message:"هذا الاشتراك يضم عدداً كبيراً من الفروع؛ يلزم تقرير تجميعي مفهرس قبل تحميل المركز الموحد."});
      }
      const permittedSites: typeof candidateSites = [];
      for (const site of candidateSites) {
        try {
          const permission = await requireSupabaseSiteRole(
            ctx.user.id, site.id, ["owner", "manager", "accountant", "viewer"], "viewFinancialReports"
          );
          if (permission.tenantId !== anchor.tenantId) {
            throw new TRPCError({code:"FORBIDDEN",message:"تعارض نطاق الاشتراك."});
          }
          permittedSites.push(site);
        } catch (error) {
          if (error instanceof TRPCError && (error.code === "FORBIDDEN" || error.code === "NOT_FOUND")) continue;
          throw error;
        }
      }
      if (!permittedSites.some(site => site.id === input.siteId)) {
        throw new TRPCError({code:"FORBIDDEN",message:"الفرع المحدد غير مخوّل."});
      }
      if (permittedSites.length < 2) {
        throw new TRPCError({code:"PRECONDITION_FAILED",message:"لا توجد فروع إضافية مخوّلة لهذا العرض."});
      }
      const snapshots: SiteFinancialSnapshot[] = [];
      // Bounded concurrent RPC calls; no ledger movements downloaded into application memory.
      for (let offset = 0; offset < permittedSites.length; offset += 3) {
        const batch = permittedSites.slice(offset, offset + 3);
        const positions = await Promise.all(batch.map(async site => {
          const {data,error} = await supabaseAdmin().rpc("powerhub_financial_current_position_v2", {
            p_tenant_id:anchor.tenantId,p_site_id:site.id,
          });
          if (error || !data || typeof data !== "object" || Array.isArray(data)) {
            throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
              message:"تعذر استكمال أرصدة أحد الفروع؛ لم يُعرض مجموع جزئي."});
          }
          return {siteId:site.id,siteName:site.name,position:data as Record<string,unknown>};
        }));
        snapshots.push(...positions);
      }
      try {
        return {
          ...aggregateAuthorizedFinancialPositions(snapshots),
          asOf:new Date().toISOString(),scopeTenantId:anchor.tenantId,
        };
      } catch (error) {
        if (error instanceof InvalidFinancialSnapshot) {
          console.error("[PowerHub] invalid multi-site financial snapshot", {reason:error.message});
          throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
            message:"لم تجتز الأرصدة المجمعة فحص السلامة؛ لا يمكن عرض مجموع غير موثوق."});
        }
        throw error;
      }
    }),

    cashFlow: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      startDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
      endDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
    }).refine(input => input.startDate <= input.endDate, {
      message: "يجب أن تكون بداية الفترة قبل نهايتها.",
    })).query(async ({ ctx,input }) => {
      const access = await requireSupabaseSiteRole(
        ctx.user.id,input.siteId,["owner","manager","accountant","viewer"],"viewFinancialReports"
      );
      const { start,endExclusive } = reportDateRange(input.startDate,input.endDate);
      const { data,error } = await supabaseAdmin().rpc("powerhub_financial_period_cash_flow", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId,
        p_period_start: start.toISOString(), p_period_end_exclusive: endExclusive.toISOString(),
      });
      if (error || !data || typeof data !== "object" || Array.isArray(data)) {
        console.error("[PowerHub] finance cash-flow aggregate failed",{code:error?.code??"INVALID_RESPONSE"});
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:String(error?.message??"").includes("GL_CASHFLOW_FIXTURE_REVIEW_REQUIRED")
            ?"تحتوي الفترة على حركات أداء تجريبية؛ يلزم اعتماد عزلها من مراجع مستقل قبل عرض تدفق نقدي موثوق."
            :"تعذر تحميل التدفق النقدي للفترة؛ تحقق من ترحيل التقرير واتصال الخادم."});
      }
      const result=data as Record<string,unknown>;
      if (Number(result.scopeSiteId)!==input.siteId) {
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعارض نطاق الفرع في التدفق النقدي."});
      }
      const num=(key:string) => {
        const v=Number(result[key]);
        if (result[key]==null || !Number.isFinite(v)) throw new TRPCError({
          code:"INTERNAL_SERVER_ERROR",message:"استعلام التدفق النقدي أعاد مبلغاً غير صالح."});
        return v;
      };
      const treatment=result.fixtureTreatment;
      if(result.accountingCertification!=="NOT_CERTIFIED"){
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"حالة الاعتماد المحاسبي لتقرير التدفق النقدي غير متوقعة."});
      }
      if(treatment!=="NO_FIXTURE_IN_SCOPED_PERIOD"
          && treatment!=="EXACT_REVIEWED_COHORT_EXCLUDED") {
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تقرير التدفق النقدي غير محمي بتصنيف حركات الأداء؛ يلزم ترحيل قاعدة البيانات."});
      }
      const excluded=num("fixtureExcludedMovements");
      if(!Number.isSafeInteger(excluded) || excluded<0
          || (treatment==="EXACT_REVIEWED_COHORT_EXCLUDED" && excluded===0)
          || (treatment==="NO_FIXTURE_IN_SCOPED_PERIOD" && excluded!==0)) {
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر التحقق من فصل الحركات التجريبية عن التدفق النقدي."});
      }
      return {
        externalCashIn:num("externalCashIn"),
        externalCashOut:num("externalCashOut"),
        netCashFlow:num("netCashFlow"),
        internalTransferVolume:num("internalTransferVolume"),
        transactionCount:num("transactionCount"),
        fixtureExcludedMovements:excluded,
        fixtureTreatment:treatment,
        accountingCertification:"NOT_CERTIFIED" as const,
        scopeNotice:"site_attributed_only" as const,
      };
    }),
    // A month-scoped, SQL-aggregated accrual statement; never advertised as audited final profit.
    accrualMonthStatement: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_accrual_month_statement",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,p_period:input.period,
        p_as_of:new Date().toISOString(),
      });
      if(error || !data || typeof data!=="object" || Array.isArray(data)){
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر تجميع الاستحقاق الشهري؛ تحقق من الترحيلات ومصادر القيود."});
      }
      const result=data as Record<string,unknown>;
      const signedKeys=[
        "serviceBillingExTax","operatingDirectExpenses","nonOperatingDirectExpenses",
        "payrollGrossCost","inventoryConsumptionCost","revenueAfterAdjustments",
        "operatingCostsAfterAdjustments","nonOperatingCostsAfterAdjustments",
        "provisionalNetAfterAdjustments",
      ] as const;
      const numbers=Object.fromEntries(signedKeys.map(key=>{
        const value=Number(result[key]);
        if(result[key]===null||result[key]===undefined||!Number.isFinite(value)){
          throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
            message:"نتيجة الاستحقاق الشهري غير مكتملة."});
        }
        return [key,value];
      })) as Record<(typeof signedKeys)[number],number>;
      const journal=(result.journalAdjustments??{}) as Record<string,unknown>;
      const adjustments=[
        "revenue","operating","nonoperating","postedCount","draftCount",
        "reversalCount","balancedDebits","balancedCredits",
      ] as const;
      const entries=Object.fromEntries(adjustments.map(key=>{
        const value=Number(journal[key]);
        if(journal[key]===null||journal[key]===undefined||!Number.isFinite(value)){
          throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"المجاميع المحاسبية للتسويات غير صالحة."});
        }
        return [key,value];
      })) as Record<(typeof adjustments)[number],number>;
      for(const key of ["missingCycleCount","draftPayrollCount","uncompletedInvoiceCount",
        "unclassifiedInventoryIssueCount","unreconciledPayrollPayoutCount"]){
        const value=Number(result[key]);
        if(result[key]===undefined || result[key]===null ||
           !Number.isSafeInteger(value) || value<0){
          throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
            message:"مؤشرات جاهزية الإقفال غير صالحة أو غير مكتملة."});
        }
      }
      if(Number(result.scopeTenantId)!==access.tenantId ||
         Number(result.scopeSiteId)!==input.siteId ||
         result.period!==input.period ||
         result.isFinalProfit!==false || result.isCompleteAccrualStatement!==false ||
         Math.abs(entries.balancedDebits-entries.balancedCredits)>0.01 ||
         Math.abs(numbers.revenueAfterAdjustments-numbers.serviceBillingExTax-entries.revenue)>0.01 ||
         Math.abs(numbers.provisionalNetAfterAdjustments-
           (numbers.revenueAfterAdjustments-numbers.operatingCostsAfterAdjustments-
             numbers.nonOperatingCostsAfterAdjustments))>0.01){
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"فشلت مطابقة الأرصدة أو نطاق الاستحقاق الشهري."});
      }
      return {
        period:input.period,asOf:String(result.asOf),
        ...numbers,journalAdjustments:entries,
        missingCycleCount:Number(result.missingCycleCount),
        draftPayrollCount:Number(result.draftPayrollCount),
        uncompletedInvoiceCount:Number(result.uncompletedInvoiceCount),
        unclassifiedInventoryIssueCount:Number(result.unclassifiedInventoryIssueCount),
        unreconciledPayrollPayoutCount:Number(result.unreconciledPayrollPayoutCount),
        purchaseGrossNotExpensed:Number(result.purchaseGrossNotExpensed),
        isFinalProfit:false as const,isCompleteAccrualStatement:false as const,
      };
    }),
    // C2 advisory read-only preflight. Never authorizes posting, approval or lock.
    accrualCloseReadiness: protectedProcedure.input(financialCloseReadinessScope)
      .query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      const now=new Date();
      const [month,review]=await Promise.all([
        supabaseAdmin().rpc("powerhub_financial_accrual_month_statement",{
          p_tenant_id:access.tenantId,p_site_id:input.siteId,p_period:input.period,
          p_as_of:now.toISOString(),
        }),
        supabaseAdmin().rpc("powerhub_financial_accrual_period_review_status",{
          p_tenant_id:access.tenantId,p_site_id:input.siteId,p_period:input.period,
        }),
      ]);
      if(month.error||review.error||!month.data||!review.data)
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر التحقق من مصادر الإقفال الشهرية؛ لا يمكن عرض جاهزية مؤكدة."});
      try {
        return buildFinancialCloseReadiness({
          tenantId:access.tenantId,siteId:input.siteId,period:input.period,
          now,statement:month.data,review:review.data,
        });
      } catch {
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"لم تتطابق مصادر الإقفال أو نطاق الصلاحيات؛ أُوقف عرض الجاهزية."});
      }
    }),
    accrualPeriodReviewStatus: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_accrual_period_review_status",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,p_period:input.period,
      });
      if(error||!data||typeof data!=="object"||Array.isArray(data))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر التحقق من حالة مراجعة الإقفال الشهري."});
      const value=data as Record<string,unknown>;
      if(!["draft","locked","unprepared"].includes(String(value.status))||
         value.isCertifiedProfit!==false){
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"نتيجة حالة الإقفال الشهرية غير صالحة."});
      }
      return {
        status:String(value.status),
        driftDetected:value.driftDetected===true,
        preparedByUserId:value.preparedByUserId==null?null:Number(value.preparedByUserId),
        lockedByUserId:value.lockedByUserId==null?null:Number(value.lockedByUserId),
        evidence:value.evidence && typeof value.evidence==="object" && !Array.isArray(value.evidence)
          ? value.evidence as Record<string,string> : null,
        lockedAt:value.lockedAt==null?null:String(value.lockedAt),
        isCertifiedProfit:false as const,
      };
    }),
    accrualPeriodReviewSave: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
      evidence:z.object({
        unbilled_service:z.string().trim().min(8).max(1000),
        invoice_cutoff:z.string().trim().min(8).max(1000),
        supplier_reconciliation:z.string().trim().min(8).max(1000),
        inventory_reconciliation:z.string().trim().min(8).max(1000),
        payroll_reconciliation:z.string().trim().min(8).max(1000),
        depreciation_register:z.string().trim().min(8).max(1000),
        provision_assessment:z.string().trim().min(8).max(1000),
        tax_reconciliation:z.string().trim().min(8).max(1000),
      }).strict(),
    })).mutation(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageExpenses");
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_accrual_period_save_review",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,p_period:input.period,
        p_user_id:ctx.user.id,p_evidence:input.evidence,
      });
      if(error||!Number.isSafeInteger(Number(data))||Number(data)<=0)
        throw new TRPCError({code:"BAD_REQUEST",
          message:"تعذر حفظ أدلة المراجعة؛ تحقق من اكتمال المراجع أو حالة الإقفال."});
      return {reviewId:Number(data),status:"draft" as const};
    }),
    accrualPeriodReviewLock: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
    })).mutation(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageExpenses");
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_accrual_period_lock",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,p_period:input.period,
        p_user_id:ctx.user.id,
      });
      if(error||!data)throw new TRPCError({code:"BAD_REQUEST",
        message:"تعذر إقفال المراجعة: يجب انتهاء الشهر، ومطابقة المصادر، واعتماد القيود والرواتب، ومراجعة مستخدم مخوّل آخر."});
      return data;
    }),
    // A3: on-demand, server-aggregated source coverage; never a certified P&L.
    // A3: explicit, source-derived posting. No automatic historical backfill.
    // B4.11 read-only source-first reversal and correction readiness.
    // The browser cannot generate a generic correction journal.
    financialGLCorrectionReadiness: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
      beforeEntryId:z.number().int().positive().optional(),
      limit:z.number().int().min(1).max(50).default(25),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      const {data,error}=await supabaseAdmin().rpc(
        "powerhub_financial_gl_correction_readiness",{
          p_tenant_id:access.tenantId,p_site_id:input.siteId,
          p_period:input.period,p_limit:input.limit,
          p_before_entry_id:input.beforeEntryId??null,
        });
      if(error||!data||typeof data!=="object"||Array.isArray(data))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر التحقق من حالة تصحيح القيود؛ لم تُعرض نتائج غير موثقة."});
      const result=data as Record<string,unknown>;
      if(result.tenantId!==access.tenantId||result.siteId!==input.siteId
        ||result.period!==input.period||result.glOnlyReversalAllowed!==false
        ||result.isFinalFinancialAcceptance!==false
        ||result.accountingCertification!=="NOT_CERTIFIED"
        ||!Array.isArray(result.items)||result.items.length>input.limit
        ||Number(result.returnedCount)!==result.items.length
        ||typeof result.hasMore!=="boolean"
        ||(result.hasMore===true &&
           (!Number.isSafeInteger(Number(result.nextBeforeEntryId)) ||
            Number(result.nextBeforeEntryId)<=0))
        ||result.items.some(item=>{
          if(!item||typeof item!=="object"||Array.isArray(item))return true;
          const v=item as Record<string,unknown>;
          return !Number.isSafeInteger(Number(v.entryId))
            ||Number(v.entryId)<=0||v.period!==input.period
            ||v.canReverseGLDirectly!==false
            ||v.accountingCertification!=="NOT_CERTIFIED"
            ||!validDepositCorrectionEvidence(v)
            ||typeof v.status!=="string";
        }))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تقرير التصحيح غير متسق مع دفتر الأستاذ أو الصلاحيات."});
      return result as {
        tenantId:number;siteId:number;period:string;
        returnedCount:number;hasMore:boolean;nextBeforeEntryId:number|null;
        glOnlyReversalAllowed:false;isFinalFinancialAcceptance:false;
        accountingCertification:"NOT_CERTIFIED";
        items:Array<{
          entryId:number;period:string;sourceType:string;sourceId:string;
          reversesEntryId:number|null;existingReversalEntryId:number|null;
          status:string;reasonCode:string;canReverseGLDirectly:false;
          canPrepareAccrualSourceReversal:boolean;
          depositCorrection?:DepositCorrectionEvidence|null;
          accountingCertification:"NOT_CERTIFIED";
        }>;
      };
    }),
    // B4.15: read-only financial source evidence. Never exposes a correction mutation.
    financialSupplierPaymentCorrectionReadiness: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      paymentId:z.number().int().positive(),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageSupplierPayments");
      const {data,error}=await supabaseAdmin().rpc(
        "powerhub_financial_supplier_payment_correction_readiness",{
          p_tenant_id:access.tenantId,
          p_site_id:input.siteId,
          p_payment_id:input.paymentId,
        });
      if(error||!data||typeof data!=="object"||Array.isArray(data))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر فحص مستند تصحيح دفعة المورد؛ لم تُنشأ أي حركة عكس."});
      const result=data as Record<string,unknown>;
      if(result.tenantId!==access.tenantId
        ||result.siteId!==input.siteId
        ||result.paymentId!==input.paymentId
        ||result.accountingCertification!=="NOT_CERTIFIED"
        ||result.canPostCorrection!==false
        ||result.canReverseGLDirectly!==false
        ||result.correctionWorkflowImplemented!==false
        ||result.makerCheckerRequired!==true
        ||result.requiresDocumentedCashRefund!==true
        ||typeof result.sourceEvidenceVerified!=="boolean"
        ||typeof result.status!=="string"
        ||(result.sourceEvidenceVerified===true &&
          (result.status!=="SOURCE_VERIFIED_WORKFLOW_NOT_IMPLEMENTED"
            ||!Number.isSafeInteger(Number(result.originalGLEntryId))
            ||Number(result.originalGLEntryId)<=0
            ||!Number.isSafeInteger(Number(result.supplierLedgerEntryId))
            ||Number(result.supplierLedgerEntryId)<=0
            ||typeof result.originalGLFingerprint!=="string"
            ||!/^[0-9a-f]{64}$/.test(result.originalGLFingerprint))))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تقرير تدقيق دفعة المورد غير متسق؛ مُنع أي تصحيح أو اعتماد."});
      return result as {
        tenantId:number;siteId:number;paymentId:number;
        supplierLedgerEntryId:number|null;originalGLEntryId:number|null;
        originalGLFingerprint:string|null;originalGLEntryPeriod:string|null;
        paymentAmount:number|null;status:string;sourceEvidenceVerified:boolean;
        canPostCorrection:false;canReverseGLDirectly:false;
        makerCheckerRequired:true;requiresDocumentedCashRefund:true;
        correctionWorkflowImplemented:false;accountingCertification:"NOT_CERTIFIED";
      };
    }),
    // B4.16: source-specific posted-GL supplier correction, not a generic GL reversal.
    financialSupplierPaymentCorrectionRequest: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      paymentId:z.number().int().positive(),
      reason:z.string().trim().min(10).max(500),
      operationKey:z.string().trim().min(8).max(160),
    })).mutation(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageSupplierPayments");
      await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"reverseSupplierPayments");
      await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"viewFinancialReports");
      const {data,error}=await supabaseAdmin().rpc(
        "powerhub_financial_supplier_payment_correction_request",{
          p_tenant_id:access.tenantId,p_site_id:input.siteId,
          p_payment_id:input.paymentId,p_user_id:ctx.user.id,
          p_reason:input.reason,p_operation_key:input.operationKey,
        });
      if(error||!data||typeof data!=="object"||Array.isArray(data))
        throw new TRPCError({code:"CONFLICT",
          message:"تعذّر إعداد التصحيح؛ تحقق من مصدر المورد والصلاحيات والفترة المالية."});
      const result=data as Record<string,unknown>;
      if(!Number.isSafeInteger(Number(result.correctionId))
        ||Number(result.correctionId)<=0
        ||!["pending_review","posted"].includes(String(result.status))
        ||typeof result.alreadyRequested!=="boolean"
        ||typeof result.alreadyPosted!=="boolean"
        ||result.accountingCertification!=="NOT_CERTIFIED"
        ||(result.status==="posted")!==result.alreadyPosted)
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"لم تُؤكّد قاعدة البيانات طلب تصحيح المورد."});
      // The RPC response is not financial proof by itself. Read back the
      // exact tenant/site, maker, idempotency key and source document.
      const {data:stored,error:storedError}=await supabaseAdmin()
        .from("financial_supplier_payment_corrections")
        .select("id,tenant_id,site_id,payment_id,requested_by_user_id,operation_key,reason,status")
        .eq("id",Number(result.correctionId))
        .eq("tenant_id",access.tenantId).eq("site_id",input.siteId)
        .eq("payment_id",input.paymentId).maybeSingle();
      if(storedError||!stored
        ||Number(stored.id)!==Number(result.correctionId)
        ||Number(stored.tenant_id)!==access.tenantId
        ||Number(stored.site_id)!==input.siteId
        ||Number(stored.payment_id)!==input.paymentId
        ||Number(stored.requested_by_user_id)!==ctx.user.id
        ||stored.operation_key!==input.operationKey
        ||stored.reason!==input.reason
        ||stored.status!==result.status)
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر إثبات تطابق طلب التصحيح مع المستند والمُعدّ؛ تحقّق من حالة الطلب قبل إعادة المحاولة."});
      return result as {
        correctionId:number;status:"pending_review"|"posted";
        alreadyRequested:boolean;alreadyPosted:boolean;
        accountingCertification:"NOT_CERTIFIED";
      };
    }),
    financialSupplierPaymentCorrectionApprovePost: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      correctionId:z.number().int().positive(),
      confirmIndependentReview:z.literal(true),
    })).mutation(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageSupplierPayments");
      await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"reverseSupplierPayments");
      await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"viewFinancialReports");
      const {data,error}=await supabaseAdmin().rpc(
        "powerhub_financial_supplier_payment_correction_approve_post",{
          p_tenant_id:access.tenantId,p_site_id:input.siteId,
          p_correction_id:input.correctionId,p_approver_id:ctx.user.id,
        });
      if (isSupplierCorrectionReplayBusy(error))
        throw new TRPCError({code:"CONFLICT",message:supplierCorrectionReplayBusyNotice});
      if(error||!data||typeof data!=="object"||Array.isArray(data))
        throw new TRPCError({code:"CONFLICT",
          message:"تعذّر الاعتماد الذري؛ مُنع النجاح الجزئي. تحقق من فصل المُعد عن المعتمد وصحة المصدر."});
      const result=data as Record<string,unknown>;
      if(Number(result.correctionId)!==input.correctionId
        ||result.status!=="posted"
        ||!Number.isSafeInteger(Number(result.entryId))
        ||Number(result.entryId)<=0
        ||typeof result.alreadyPosted!=="boolean"
        ||result.accountingCertification!=="NOT_CERTIFIED")
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"لا يوجد إثبات صالح لاكتمال قيد تصحيح المورد."});
      // A returned GL entry id is not enough to report success. Require
      // the persisted independent reviewer, matching reversal IDs, and
      // source-backed ledger/cash/GL proof after the atomic database commit.
      const {data:posted,error:postedError}=await supabaseAdmin()
        .from("financial_supplier_payment_corrections")
        .select("id,tenant_id,site_id,payment_id,status,approved_by_user_id,reversal_gl_entry_id,refund_transaction_id,reversal_supplier_ledger_entry_id")
        .eq("id",input.correctionId)
        .eq("tenant_id",access.tenantId).eq("site_id",input.siteId)
        .eq("status","posted").maybeSingle();
      if(postedError||!posted
        ||Number(posted.id)!==input.correctionId
        ||Number(posted.tenant_id)!==access.tenantId
        ||Number(posted.site_id)!==input.siteId
        ||Number(posted.approved_by_user_id)!==ctx.user.id
        ||Number(posted.reversal_gl_entry_id)!==Number(result.entryId)
        ||!Number.isSafeInteger(Number(posted.payment_id))||Number(posted.payment_id)<=0
        ||!Number.isSafeInteger(Number(posted.refund_transaction_id))
        ||Number(posted.refund_transaction_id)<=0
        ||!Number.isSafeInteger(Number(posted.reversal_supplier_ledger_entry_id))
        ||Number(posted.reversal_supplier_ledger_entry_id)<=0)
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"لم تُثبَت سلامة القيد المعكوس والاسترداد بعد الاعتماد؛ أعِد فحص حالة الدفعة."});
      const {data:sourceProof,error:proofError}=await supabaseAdmin().rpc(
        "powerhub_financial_supplier_payment_correction_proof",{
          p_tenant_id:access.tenantId,
          p_site_id:input.siteId,
          p_payment_id:Number(posted.payment_id),
        });
      if(proofError||sourceProof!=="SOURCE_BACKED_REVERSAL_VALID")
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"إثبات عكس GL والمورد وحركة الاسترداد غير مكتمل؛ لا يمكن إعلان نجاح الاعتماد."});
      return result as {
        correctionId:number;status:"posted";entryId:number;
        alreadyPosted:boolean;accountingCertification:"NOT_CERTIFIED";
      };
    }),
    // B4.16: independent reviewer queue, server-scoped; never expose all tenants.
    financialSupplierPaymentCorrectionPending: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      beforeId:z.number().int().positive().optional(),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageSupplierPayments");
      await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"reverseSupplierPayments");
      await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"viewFinancialReports");
      let query=supabaseAdmin().from("financial_supplier_payment_corrections")
        .select("id,tenant_id,site_id,payment_id,requested_by_user_id,original_gl_entry_id,amount,reason,status,requested_at")
        .eq("tenant_id",access.tenantId).eq("site_id",input.siteId)
        .eq("status","pending_review").order("id",{ascending:false}).limit(26);
      if(input.beforeId)query=query.lt("id",input.beforeId);
      const {data,error}=await query;
      if(error||!Array.isArray(data))throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
        message:"تعذر تحميل طلبات تصحيح الموردين؛ لا يُعرض سجل مخزن كأنه محدث."});
      if(data.some((raw)=>{
        const item=raw as Record<string,unknown>;
        return item.tenant_id!==access.tenantId||item.site_id!==input.siteId
          ||item.status!=="pending_review"
          ||!Number.isSafeInteger(Number(item.id))||Number(item.id)<=0
          ||!Number.isSafeInteger(Number(item.payment_id))||Number(item.payment_id)<=0
          ||!Number.isSafeInteger(Number(item.requested_by_user_id))
          ||Number(item.requested_by_user_id)<=0
          ||!Number.isSafeInteger(Number(item.original_gl_entry_id))
          ||Number(item.original_gl_entry_id)<=0
          ||typeof item.reason!=="string"||item.reason.length<10
          ||!Number.isFinite(Number(item.amount))||Number(item.amount)<=0;
      }))throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
        message:"فشل التحقق من نطاق أو بيانات طلبات تصحيح الموردين."});
      const items=data.slice(0,25).map(item=>({
        correctionId:Number(item.id),paymentId:Number(item.payment_id),
        requestedByUserId:Number(item.requested_by_user_id),
        originalGLEntryId:Number(item.original_gl_entry_id),
        amount:String(item.amount),reason:String(item.reason),
        requestedAt:String(item.requested_at),
        status:"pending_review" as const,
      }));
      return {siteId:input.siteId,tenantId:access.tenantId,
        accountingCertification:"NOT_CERTIFIED" as const,items,
        hasMore:data.length>25,
        nextBeforeId:data.length>25?items[items.length-1]?.correctionId??null:null};
    }),
    // B4.9: site-filtered transfer source discovery for safe, user-initiated GL posting.
    financialGLCashTransferCandidates: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
      beforeSourceId:z.number().int().positive().optional(),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageExpenses");
      await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"viewFinancialReports");
      const {data,error}=await supabaseAdmin().rpc(
        "powerhub_financial_gl_cash_transfer_candidates",{
          pt:access.tenantId,ps:input.siteId,pp:input.period,
          p_before_source_id:input.beforeSourceId??null,
        });
      if(error || !data || typeof data!=="object" || Array.isArray(data))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر جلب تحويلات الحسابات من المصدر. لم تُعرض بيانات مخزنة غير متحقق منها."});
      const result=data as Record<string,unknown>;
      if(result.tenantId!==access.tenantId ||
        result.siteId!==input.siteId || result.period!==input.period ||
        result.accountingCertification!=="NOT_CERTIFIED" ||
        !Array.isArray(result.items) || typeof result.hasMore!=="boolean"
        || result.items.length>25 ||
        result.items.some(item=>typeof item!=="object"||item===null||
          !Number.isSafeInteger(Number((item as Record<string,unknown>).sourceId))))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"فشل التحقق من نطاق أو اكتمال نتائج تحويلات الحسابات."});
      return result as {
        tenantId:number;siteId:number;period:string;accountingCertification:"NOT_CERTIFIED";
        hasMore:boolean;nextBeforeSourceId:number|null;
        items:Array<{
          sourceId:number;amount:number;occurredAt:string;
          sourceAccountId:number;destinationAccountId:number;
          sourceAccountName:string;destinationAccountName:string;
          glEntryId:number|null;status:"PENDING_GL"|"GL_ENTRY_PRESENT";
        }>;
      };
    }),
    // B3.11: independent site-authorized elimination journal workspace.
    // This is a consolidation-only journal, and NEVER posts new branch GL.
    financialGLPrepareInterSiteElimination: protectedProcedure.input(z.object({
      fromSiteId:z.number().int().positive(),
      sourceId:z.number().int().positive(),
      evidenceReference:z.string().trim().min(8).max(250),
      operationKey:z.string().uuid(),
      confirmEvidence:z.literal(true),
    })).mutation(async ({ctx,input})=>{
      const from=await requireSupabaseSiteRole(ctx.user.id,input.fromSiteId,
        ["owner","manager","accountant"],"manageExpenses");
      await requireTenantMultiBranchEntitlement(from.tenantId);
      await requireSupabaseSiteRole(ctx.user.id,input.fromSiteId,
        ["owner","manager","accountant"],"viewFinancialReports");
      const {data:source,error:sourceError}=await supabaseAdmin()
        .from("account_transactions").select("site_id,tenant_id")
        .eq("tenant_id",from.tenantId).eq("site_id",input.fromSiteId)
        .eq("id",input.sourceId).eq("transaction_type","transfer_out").maybeSingle();
      if(sourceError||!source)throw new TRPCError({code:"BAD_REQUEST",
        message:"لا يوجد مصدر مالي موثق لهذا الفرع."});
      const {data:op,error:opError}=await supabaseAdmin()
        .from("company_account_movement_operations")
        .select("counterpart_transaction_id")
        .eq("tenant_id",from.tenantId).eq("site_id",input.fromSiteId)
        .eq("primary_transaction_id",input.sourceId).eq("operation_type","transfer").maybeSingle();
      if(opError||!op||!Number.isSafeInteger(Number(op.counterpart_transaction_id)))
        throw new TRPCError({code:"BAD_REQUEST",message:"لا توجد عملية تحويل متقابلة مثبتة."});
      const {data:to,error:toError}=await supabaseAdmin()
        .from("account_transactions").select("site_id,tenant_id")
        .eq("tenant_id",from.tenantId).eq("id",op.counterpart_transaction_id)
        .eq("transaction_type","transfer_in").maybeSingle();
      const toSiteId=Number(to?.site_id);
      if(toError||!Number.isSafeInteger(toSiteId)||toSiteId<=0||toSiteId===input.fromSiteId)
        throw new TRPCError({code:"BAD_REQUEST",message:"تعذر إثبات الفرع المقابل."});
      const toAccess=await requireSupabaseSiteRole(ctx.user.id,toSiteId,
        ["owner","manager","accountant"],"manageExpenses");
      await requireSupabaseSiteRole(ctx.user.id,toSiteId,
        ["owner","manager","accountant"],"viewFinancialReports");
      if(toAccess.tenantId!==from.tenantId)
        throw new TRPCError({code:"FORBIDDEN",message:"الفرع المقابل خارج الاشتراك."});
      const {data,error}=await supabaseAdmin().rpc(
        "powerhub_financial_gl_inter_site_elimination_prepare",{
          pt:from.tenantId,ps:input.sourceId,actor:ctx.user.id,
          evidence:input.evidenceReference,opkey:input.operationKey,
        });
      if(error||!data||typeof data!=="object"||Array.isArray(data))
        throw new TRPCError({code:"BAD_REQUEST",
          message:"لم تُحفظ مسودة الاستبعاد؛ تحقق من مطابقة مصدر التحويل وقيدي GL."});
      const v=data as Record<string,unknown>;
      if(!Number.isSafeInteger(Number(v.eliminationId))
        ||Number(v.eliminationId)<=0
        ||!["draft","approved"].includes(String(v.status))
        ||v.accountingCertification!=="NOT_CERTIFIED"
        ||(v.alreadyPrepared!==true&&v.alreadyPrepared!==false))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"نتيجة إعداد التسوية غير متسقة."});
      return v;
    }),
    financialGLApproveInterSiteElimination: protectedProcedure.input(z.object({
      fromSiteId:z.number().int().positive(),
      eliminationId:z.number().int().positive(),
      confirmIndependentReview:z.literal(true),
    })).mutation(async ({ctx,input})=>{
      const from=await requireSupabaseSiteRole(ctx.user.id,input.fromSiteId,
        ["owner","manager","accountant"],"manageExpenses");
      await requireTenantMultiBranchEntitlement(from.tenantId);
      await requireSupabaseSiteRole(ctx.user.id,input.fromSiteId,
        ["owner","manager","accountant"],"viewFinancialReports");
      const {data:draft,error:draftError}=await supabaseAdmin()
        .from("financial_gl_inter_site_eliminations")
        .select("id,tenant_id,from_site_id,to_site_id,prepared_by_user_id,status")
        .eq("tenant_id",from.tenantId).eq("from_site_id",input.fromSiteId)
        .eq("id",input.eliminationId).maybeSingle();
      if(draftError||!draft)throw new TRPCError({code:"NOT_FOUND",
        message:"لا توجد مسودة استبعاد في نطاق الفرع."});
      if(Number(draft.prepared_by_user_id)===ctx.user.id)
        throw new TRPCError({code:"FORBIDDEN",
          message:"يجب أن يكون معتمد التسوية مستخدمًا آخر غير المُعدّ."});
      const to=await requireSupabaseSiteRole(ctx.user.id,Number(draft.to_site_id),
        ["owner","manager","accountant"],"manageExpenses");
      await requireSupabaseSiteRole(ctx.user.id,Number(draft.to_site_id),
        ["owner","manager","accountant"],"viewFinancialReports");
      if(to.tenantId!==from.tenantId)
        throw new TRPCError({code:"FORBIDDEN",message:"نطاق اعتماد التسوية غير صالح."});
      const {data,error}=await supabaseAdmin().rpc(
        "powerhub_financial_gl_inter_site_elimination_approve",{
          pt:from.tenantId,elimination_id:input.eliminationId,checker:ctx.user.id,
        });
      if(error||!data||typeof data!=="object"||Array.isArray(data))
        throw new TRPCError({code:"BAD_REQUEST",
          message:"تعذر اعتماد التسوية؛ لا يمكن تجاوز تحقق القيود والمراجعة المستقلة."});
      const v=data as Record<string,unknown>;
      if(Number(v.eliminationId)!==input.eliminationId
       ||v.status!=="approved"||v.accountingCertification!=="NOT_CERTIFIED"
       ||(v.alreadyApproved!==true&&v.alreadyApproved!==false))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"لم تتطابق نتيجة اعتماد التسوية مع المستند."});
      return v;
    }),
    // B3.10: source creation only; GL posting requires an independent checker.
    financialGLCreateInterSiteTransfer: protectedProcedure.input(z.object({
      fromSiteId:z.number().int().positive(),
      toSiteId:z.number().int().positive(),
      fromAccountId:z.number().int().positive(),
      toAccountId:z.number().int().positive(),
      amount:z.number().finite().positive().max(100_000_000)
        .refine(x=>Math.round(x*100)/100===x,"حد أقصى منزلتان عشريتان"),
      description:z.string().trim().min(2).max(255),
      operationKey:z.string().uuid(),
      confirmTransfer:z.literal(true),
    })).mutation(async ({ctx,input})=>{
      if(input.fromSiteId===input.toSiteId ||
        input.fromAccountId===input.toAccountId)
        throw new TRPCError({code:"BAD_REQUEST",
          message:"يجب اختلاف الفرعين والحسابين لإجراء تحويل بين فرعين."});
      const origin=await requireSupabaseSiteRole(ctx.user.id,input.fromSiteId,
        ["owner","manager","accountant"],"manageExpenses");
      await requireTenantMultiBranchEntitlement(origin.tenantId);
      await requireSupabaseSiteRole(ctx.user.id,input.fromSiteId,
        ["owner","manager","accountant"],"viewFinancialReports");
      const destination=await requireSupabaseSiteRole(ctx.user.id,input.toSiteId,
        ["owner","manager","accountant"],"manageExpenses");
      await requireSupabaseSiteRole(ctx.user.id,input.toSiteId,
        ["owner","manager","accountant"],"viewFinancialReports");
      if(origin.tenantId!==destination.tenantId)
        throw new TRPCError({code:"FORBIDDEN",
          message:"لا يمكن إجراء تحويل مالي بين اشتراكين مختلفين."});
      await requireCompanyAccountSiteScope(origin,input.fromSiteId,[input.fromAccountId]);
      await requireCompanyAccountSiteScope(destination,input.toSiteId,[input.toAccountId]);
      const {data,error}=await supabaseAdmin().rpc(
        "powerhub_transfer_company_accounts_inter_site_idempotent",{
          p_tenant_id:origin.tenantId,
          p_from_site_id:input.fromSiteId,p_to_site_id:input.toSiteId,
          p_user_id:ctx.user.id,
          p_from_account_id:input.fromAccountId,p_to_account_id:input.toAccountId,
          p_amount:input.amount,p_description:input.description,
          p_operation_key:input.operationKey,
        });
      if(error||!data||typeof data!=="object"||Array.isArray(data))
        throw new TRPCError({code:"BAD_REQUEST",
          message:"تعذر إنشاء مصدر التحويل بين الفرعين؛ تحقق من الرصيد وربط الحسابات وحالة الفترة."});
      const v=data as Record<string,unknown>;
      if(!Number.isSafeInteger(Number(v.sourceId)) ||
         !Number.isSafeInteger(Number(v.counterpartId)) ||
         Number(v.sourceId)<=0||Number(v.counterpartId)<=0||
         v.fromSiteId!==input.fromSiteId||v.toSiteId!==input.toSiteId||
         Number(v.amount)!==input.amount||
         (v.alreadyCreated!==true&&v.alreadyCreated!==false))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"لم يتم التحقق من طرفَي التحويل، لا يمكن إعلان نجاح جزئي."});
      return {...v,accountingCertification:"NOT_CERTIFIED" as const,
        requiresIndependentGLReview:true as const} as Record<string,unknown>;
    }),
    // B3.8 cross-site source posting: authenticated reviewer with capabilities
    // at BOTH sites, never the original maker. This does not post eliminations.
    financialGLPostInterSiteTransfer: protectedProcedure.input(z.object({
      fromSiteId:z.number().int().positive(),
      sourceId:z.number().int().positive(),
      confirmSourceReview:z.literal(true),
    })).mutation(async ({ctx,input})=>{
      const origin=await requireSupabaseSiteRole(ctx.user.id,input.fromSiteId,
        ["owner","manager","accountant"],"manageExpenses");
      await requireTenantMultiBranchEntitlement(origin.tenantId);
      await requireSupabaseSiteRole(ctx.user.id,input.fromSiteId,
        ["owner","manager","accountant"],"viewFinancialReports");
      const {data:source,error:sourceError}=await supabaseAdmin()
        .from("account_transactions").select("site_id,tenant_id")
        .eq("tenant_id",origin.tenantId).eq("id",input.sourceId)
        .eq("site_id",input.fromSiteId).eq("transaction_type","transfer_out").maybeSingle();
      if(sourceError||!source)
        throw new TRPCError({code:"BAD_REQUEST",
          message:"مصدر التحويل غير موجود أو لا يتبع الفرع المحدد."});
      const {data:op,error:opError}=await supabaseAdmin()
        .from("company_account_movement_operations")
        .select("created_by_user_id,counterpart_transaction_id")
        .eq("tenant_id",origin.tenantId).eq("site_id",input.fromSiteId)
        .eq("operation_type","transfer").eq("primary_transaction_id",input.sourceId)
        .maybeSingle();
      if(opError||!op||!Number.isSafeInteger(Number(op.counterpart_transaction_id)))
        throw new TRPCError({code:"BAD_REQUEST",
          message:"لم يتم العثور على طرفي التحويل الأصليين."});
      if(Number(op.created_by_user_id)===ctx.user.id)
        throw new TRPCError({code:"FORBIDDEN",
          message:"لا يستطيع مُنشئ التحويل ترحيله بنفسه إلى الأستاذ."});
      const {data:counterpart,error:counterpartError}=await supabaseAdmin()
        .from("account_transactions").select("site_id,tenant_id")
        .eq("tenant_id",origin.tenantId)
        .eq("id",op.counterpart_transaction_id)
        .eq("transaction_type","transfer_in").maybeSingle();
      const toSiteId=Number(counterpart?.site_id);
      if(counterpartError||!Number.isSafeInteger(toSiteId)||toSiteId<=0
         ||toSiteId===input.fromSiteId)
        throw new TRPCError({code:"BAD_REQUEST",
          message:"لم تتأكد هوية الفرع المستفيد."});
      const recipient=await requireSupabaseSiteRole(ctx.user.id,toSiteId,
        ["owner","manager","accountant"],"manageExpenses");
      await requireSupabaseSiteRole(ctx.user.id,toSiteId,
        ["owner","manager","accountant"],"viewFinancialReports");
      if(recipient.tenantId!==origin.tenantId)
        throw new TRPCError({code:"FORBIDDEN",
          message:"لا يمكن ترحيل تحويل بين اشتراكين مختلفين."});
      const {data,error}=await supabaseAdmin().rpc(
        "powerhub_financial_gl_post_inter_site_source",{
          p_tenant_id:origin.tenantId,p_from_site_id:input.fromSiteId,
          p_source_id:input.sourceId,p_checker_id:ctx.user.id,
        });
      if(error||!data||typeof data!=="object"||Array.isArray(data))
        throw new TRPCError({code:"BAD_REQUEST",
          message:"رُفض الترحيل؛ تحقق من المصدر، الصلاحيات، ربط الحسابات، والفترة المالية."});
      const value=data as Record<string,unknown>;
      if(value.accountingCertification!=="NOT_CERTIFIED" ||
        value.consolidationEliminationPosted!==false ||
        !Number.isSafeInteger(Number(value.fromEntryId)) ||
        !Number.isSafeInteger(Number(value.toEntryId)) ||
        Number(value.fromEntryId)<=0 || Number(value.toEntryId)<=0 ||
        Number(value.sourceId)!==input.sourceId ||
        Number(value.counterpartId)!==Number(op.counterpart_transaction_id) ||
        (value.alreadyPosted!==true&&value.alreadyPosted!==false))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"لم تكتمل مطابقة طرفي قيد التحويل؛ لا يمكن إعلان نجاح جزئي."});
      return value as {
        fromEntryId:number;toEntryId:number;sourceId:number;counterpartId:number;
        amount:number;period:string;alreadyPosted:boolean;
        accountingCertification:"NOT_CERTIFIED";consolidationEliminationPosted:false;
      };
    }),
    financialGLPostSource: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      sourceType:z.enum(["invoice","payment","expense","stock_movement",
        "supplier_ledger","payroll","payroll_payment","account_movement","deposit_application"]),
      sourceId:z.number().int().positive(),
    })).mutation(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageExpenses");
      // Posting a ledger projection does not bypass the source operation's
      // feature-specific capability. Both checks must pass.
      const sourceCapability=input.sourceType==="invoice"?"issueInvoices"
        :input.sourceType==="payment" || input.sourceType==="deposit_application"?"collectPayments"
        :input.sourceType==="payroll" || input.sourceType==="payroll_payment"
          ?"managePayroll"
        :input.sourceType==="account_movement"?"manageExpenses":null;
      if(sourceCapability){
        await requireSupabaseSiteRole(ctx.user.id,input.siteId,
          ["owner","manager","accountant"],sourceCapability);
      }
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_gl_post_source",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,
        p_source_type:input.sourceType,p_source_id:input.sourceId,
        p_user_id:ctx.user.id,
      });
      if(error && String(error.message??"").includes("GL_PAYROLL_ADVANCE_DISBURSEMENT_OR_ALLOCATION_INVALID"))
        throw new TRPCError({code:"CONFLICT",
          message:"لا يمكن ترحيل الرواتب: خصم السلفة غير مدعوم بحركة صرف موثقة ومطابقة. يجب تصحيح المصدر أولاً."});
      if(error || !data || typeof data!=="object" || Array.isArray(data))
        throw new TRPCError({code:"BAD_REQUEST",
          message:"تعذر ترحيل العملية إلى دفتر الأستاذ؛ تحقق من مستند المصدر والرصيد الافتتاحي وحالة الفترة."});
      const result=data as Record<string,unknown>;
      if(result.status!=="posted" || result.sourceType!==input.sourceType
        || Number(result.sourceId)!==input.sourceId
        || !Number.isSafeInteger(Number(result.entryId))
        || Number(result.entryId)<=0)
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"لم يُؤكَّد قيد الأستاذ؛ لا يمكن إعلان نجاح جزئي."});
      return result;
    }),
    financialGLRecognizeBilledService: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      invoiceId:z.number().int().positive(),
      period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
    })).mutation(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageExpenses");
      await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"issueInvoices");
      const {data,error}=await supabaseAdmin().rpc(
        "powerhub_financial_gl_recognize_billed_service",{
          p_tenant_id:access.tenantId,p_site_id:input.siteId,
          p_invoice_id:input.invoiceId,p_period:input.period,
          p_actor_id:ctx.user.id,
        });
      if(error || !data || typeof data!=="object" || Array.isArray(data))
        throw new TRPCError({code:"BAD_REQUEST",
          message:"تعذر الاعتراف بإيراد هذه الفترة؛ يجب اكتمال شهر الخدمة وترحيل الفاتورة أولاً."});
      const result=data as Record<string,unknown>;
      if(result.status!=="posted" || Number(result.invoiceId)!==input.invoiceId
        || result.period!==input.period || result.accountingCertification!=="NOT_CERTIFIED"
        || !Number.isSafeInteger(Number(result.entryId)) || Number(result.entryId)<=0
        || !Number.isSafeInteger(Number(result.amountMinor))
        || Number(result.amountMinor)<=0)
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"لم تُؤكَّد مطابقة قيمة الخدمة مع قيد الأستاذ."});
      return result;
    }),
    // A28: bind the actual private file bytes to immutable opening evidence.
    // The independent reviewer re-downloads the object before approving.
    financialGLChartInitialize: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
    })).mutation(async({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageExpenses");
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_gl_seed_chart",{
        p_tenant_id:access.tenantId,
      });
      if(error || Number(data)!==23)
        throw new TRPCError({code:"BAD_REQUEST",
          message:"تعذر تهيئة دليل الحسابات أو يوجد تعارض مع سياسات الحسابات المعتمدة."});
      return {chartValidated:true,accountCount:23,
        accountingCertification:"NOT_CERTIFIED" as const};
    }),
    financialGLChartAccounts: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      const {data,error}=await supabaseAdmin().from("financial_gl_accounts")
        .select("code,name,account_class,normal_side")
        .eq("tenant_id",access.tenantId).order("code",{ascending:true}).limit(250);
      if(error||!data)throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
        message:"تعذر قراءة دليل الحسابات؛ لا يمكن إنشاء افتتاحية برموز غير مؤكدة."});
      return data.map(x=>({code:x.code,name:x.name,
        accountClass:x.account_class,normalSide:x.normal_side}));
    }),
    financialGLOpeningEvidenceWorkspace: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      const admin=supabaseAdmin();
      const {data:batch,error:batchError}=await admin.from("financial_gl_opening_batches")
        .select("id,as_of_date,status,created_by_user_id")
        .eq("tenant_id",access.tenantId).eq("site_id",input.siteId)
        .neq("status","void").order("as_of_date",{ascending:true})
        .limit(1).maybeSingle();
      if(batchError) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
        message:"تعذر قراءة الافتتاحية من دفتر الأستاذ."});
      if(!batch) return {opening:null,lines:[],evidence:[],
        accountingCertification:"NOT_CERTIFIED" as const};
      const [linesResult,evidenceResult]=await Promise.all([
        admin.from("financial_gl_opening_lines")
          .select("id,account_code,side,amount,evidence_reference")
          .eq("tenant_id",access.tenantId).eq("site_id",input.siteId)
          .eq("opening_id",batch.id).order("sequence_number",{ascending:true}),
        admin.from("financial_gl_opening_evidence")
          .select("id,opening_line_id,source_kind,source_reference,source_document_sha256,supported_amount,prepared_by_user_id,review_status,reviewed_by_user_id")
          .eq("tenant_id",access.tenantId).eq("site_id",input.siteId)
          .eq("opening_id",batch.id).order("id",{ascending:true}),
      ]);
      if(linesResult.error || evidenceResult.error ||
        !linesResult.data || !evidenceResult.data)
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر التحقق من سطور الافتتاحية وأدلتها؛ لن نعرض بيانات جزئية."});
      const ids=evidenceResult.data.map(e=>e.id);
      const {data:custodies,error:custodyError}=ids.length
        ? await admin.from("financial_gl_opening_document_custody")
          .select("evidence_id,document_sha256,byte_size")
          .eq("tenant_id",access.tenantId).eq("site_id",input.siteId)
          .eq("opening_id",batch.id).in("evidence_id",ids)
        : {data:[],error:null};
      if(custodyError || !custodies)
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر تحميل حالة حفظ مستندات الافتتاحية."});
      const custodyById=new Map(custodies.map(v=>[Number(v.evidence_id),v]));
      return {
        opening:{id:Number(batch.id),asOfDate:batch.as_of_date,
          status:batch.status as "draft"|"posted",
          createdByCurrentUser:Number(batch.created_by_user_id)===ctx.user.id},
        lines:linesResult.data.map(l=>({
          id:Number(l.id),accountCode:l.account_code,side:l.side,
          amount:Number(l.amount),evidenceReference:l.evidence_reference,
        })),
        evidence:evidenceResult.data.map(e=>({
          id:Number(e.id),openingLineId:Number(e.opening_line_id),
          sourceKind:e.source_kind,sourceReference:e.source_reference,
          sha256:e.source_document_sha256,
          supportedAmount:Number(e.supported_amount),
          reviewStatus:e.review_status,
          preparedByCurrentUser:Number(e.prepared_by_user_id)===ctx.user.id,
          reviewedByCurrentUser:Number(e.reviewed_by_user_id)===ctx.user.id,
          custodyRecorded:custodyById.has(Number(e.id)) &&
            custodyById.get(Number(e.id))?.document_sha256===e.source_document_sha256,
        })),
        accountingCertification:"NOT_CERTIFIED" as const,
      };
    }),
    financialGLOpeningEvidenceUpload: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      openingId:z.number().int().positive(),
      lineId:z.number().int().positive(),
      sourceKind:z.enum([
        "company_account_statement","subscriber_receivable_statement",
        "inventory_valuation_statement","supplier_statement",
        "payroll_liability_statement","tax_statement","equity_confirmation",
        "fixed_asset_register","other_external_statement",
      ]),
      sourceReference:z.string().trim().min(12).max(250),
      sourceAsOfDate:z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
      side:z.enum(["debit","credit"]),
      amount:z.number().positive().finite().refine(v=>hasAtMostTwoDecimalPlaces(v)),
      mimeType:z.enum(["application/pdf","image/jpeg","image/png","image/webp"]),
      fileBase64:z.string().min(4).max(7_000_000),
    })).mutation(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageExpenses");
      let parsed:ReturnType<typeof parseOpeningDocumentBase64>;
      try{
        parsed=parseOpeningDocumentBase64(input.fileBase64,input.mimeType);
      }catch(error){
        if(error instanceof InvalidFinancialOpeningDocument)
          throw new TRPCError({code:"BAD_REQUEST",message:"الملف غير صالح أو تجاوز 5 ميغابايت؛ يسمح فقط PDF والصور المعتمدة."});
        throw error;
      }
      const {data:id,error:evidenceError}=await supabaseAdmin().rpc(
        "powerhub_financial_gl_opening_evidence_submit",{
          p_tenant_id:access.tenantId,p_site_id:input.siteId,
          p_opening_id:input.openingId,p_line_id:input.lineId,
          p_source_kind:input.sourceKind,p_source_reference:input.sourceReference,
          p_document_sha256:parsed.sha256,p_source_as_of_date:input.sourceAsOfDate,
          p_side:input.side,p_amount:input.amount,p_actor_id:ctx.user.id,
        });
      const evidenceId=Number(id);
      if(evidenceError || !Number.isSafeInteger(evidenceId) || evidenceId<=0)
        throw new TRPCError({code:"BAD_REQUEST",message:"تعذر ربط الملف بسطر الافتتاحية؛ تحقق من مطابقة القيمة والتاريخ والصلاحيات."});
      const admin=supabaseAdmin();
      const {data:existing,error:readError}=await admin
        .from("financial_gl_opening_document_custody")
        .select("evidence_id,tenant_id,site_id,opening_id,opening_line_id,storage_key,document_sha256,mime_type,byte_size")
        .eq("evidence_id",evidenceId).maybeSingle();
      if(readError) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
        message:"تعذر التحقق من السجل السابق لحيازة ملف الافتتاحية."});
      if(existing){
        if(Number(existing.tenant_id)!==access.tenantId ||
          Number(existing.site_id)!==input.siteId ||
          Number(existing.opening_id)!==input.openingId ||
          Number(existing.opening_line_id)!==input.lineId ||
          existing.mime_type!==input.mimeType ||
          Number(existing.byte_size)!==parsed.byteSize ||
          !openingDocumentHashMatches(existing.document_sha256,parsed.sha256))
          throw new TRPCError({code:"CONFLICT",message:"يوجد مستند مختلف مرتبط بدليل الافتتاحية؛ لا يجوز استبداله."});
        const downloaded=await admin.storage.from(
          process.env.SUPABASE_STORAGE_BUCKET ?? "powerhub-private"
        ).download(existing.storage_key);
        if(downloaded.error || !downloaded.data)
          throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"سجل حيازة المستند موجود ولكن ملفه غير متاح للتحقق."});
        const verified=openingDocumentDetails(
          Buffer.from(await downloaded.data.arrayBuffer()),input.mimeType);
        if(verified.byteSize!==parsed.byteSize ||
          !openingDocumentHashMatches(verified.sha256,parsed.sha256))
          throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"بصمة الملف المحفوظ لا تطابق سجل الحيازة."});
        return {evidenceId,sha256:parsed.sha256,byteSize:parsed.byteSize,
          custodyRecorded:true,alreadyRecorded:true,accountingCertification:"NOT_CERTIFIED" as const};
      }
      const fileKey='financial-opening-evidence/'+access.tenantId+'/'+
        input.siteId+'/'+input.openingId+'/'+input.lineId+'/'+
        randomUUID()+'.'+FINANCIAL_OPENING_MIME_EXTENSIONS[input.mimeType as FinancialOpeningMime];
      let uploaded:{key:string};
      try{
        uploaded=await storagePutPrivate(fileKey,parsed.bytes,input.mimeType);
      }catch{
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر حفظ المستند في التخزين الخاص؛ يظل الدليل بانتظار الحيازة."});
      }
      const {error:insertError}=await admin.from("financial_gl_opening_document_custody")
        .insert({evidence_id:evidenceId,tenant_id:access.tenantId,
          site_id:input.siteId,opening_id:input.openingId,
          opening_line_id:input.lineId,storage_key:uploaded.key,
          document_sha256:parsed.sha256,mime_type:input.mimeType,
          byte_size:parsed.byteSize,recorded_by_user_id:ctx.user.id});
      if(insertError){
        // A32: a network timeout may have happened AFTER PostgreSQL committed
        // the immutable custody row. Re-read and re-hash the stored bytes before
        // reporting failure. Do not delete an object whose commit is uncertain.
        const {data:committed,error:recoveryError}=await admin
          .from("financial_gl_opening_document_custody")
          .select("evidence_id,tenant_id,site_id,opening_id,opening_line_id,storage_key,document_sha256,mime_type,byte_size")
          .eq("evidence_id",evidenceId).maybeSingle();
        if(!recoveryError && committed &&
          Number(committed.tenant_id)===access.tenantId &&
          Number(committed.site_id)===input.siteId &&
          Number(committed.opening_id)===input.openingId &&
          Number(committed.opening_line_id)===input.lineId &&
          committed.mime_type===input.mimeType &&
          Number(committed.byte_size)===parsed.byteSize &&
          openingDocumentHashMatches(committed.document_sha256,parsed.sha256)){
          const {data:storedBytes,error:storedError}=await admin.storage
            .from(process.env.SUPABASE_STORAGE_BUCKET ?? "powerhub-private")
            .download(committed.storage_key);
          if(!storedError && storedBytes){
            try {
              const storedProof=openingDocumentDetails(
                Buffer.from(await storedBytes.arrayBuffer()),committed.mime_type);
              if(storedProof.byteSize===parsed.byteSize &&
                openingDocumentHashMatches(storedProof.sha256,parsed.sha256)){
                return {evidenceId,sha256:parsed.sha256,byteSize:parsed.byteSize,
                  custodyRecorded:true,alreadyRecorded:true,
                  recoveredAfterAmbiguousWrite:true,
                  accountingCertification:"NOT_CERTIFIED" as const};
              }
            } catch {
              // A corrupt or missing object must never result in success.
            }
          }
        }
        console.error("[PowerHub] opening document custody write not confirmed",{
          code:insertError.code,evidenceId,recoveryError:recoveryError?.code});
        throw new TRPCError({code:recoveryError?"INTERNAL_SERVER_ERROR":"CONFLICT",
          message:"تعذر تأكيد سجل الحيازة أو بصمة الملف المحفوظ. لم تُعتمد الأدلة؛ تحقق من الحالة قبل إعادة المحاولة."});
      }
      return {evidenceId,sha256:parsed.sha256,byteSize:parsed.byteSize,
        custodyRecorded:true,alreadyRecorded:false,
        recoveredAfterAmbiguousWrite:false,
        accountingCertification:"NOT_CERTIFIED" as const};
    }),
    financialGLOpeningEvidenceFileUrl: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),evidenceId:z.number().int().positive(),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      const admin=supabaseAdmin();
      const {data,error}=await admin.from("financial_gl_opening_document_custody")
        .select("storage_key").eq("tenant_id",access.tenantId)
        .eq("site_id",input.siteId).eq("evidence_id",input.evidenceId)
        .maybeSingle();
      if(error || !data) throw new TRPCError({code:"NOT_FOUND",
        message:"لا يوجد ملف محفوظ ضمن نطاق هذا الفرع."});
      return {url:await storageGetSignedUrl(data.storage_key)};
    }),
    financialGLOpeningEvidenceReview: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      evidenceId:z.number().int().positive(),
      accept:z.boolean(),
      note:z.string().trim().min(12).max(1000),
    })).mutation(async({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageExpenses");
      const admin=supabaseAdmin();
      const {data:evidence,error:readError}=await admin.from("financial_gl_opening_evidence")
        .select("id,tenant_id,site_id,opening_id,opening_line_id,source_document_sha256,review_status")
        .eq("id",input.evidenceId).eq("tenant_id",access.tenantId)
        .eq("site_id",input.siteId).maybeSingle();
      if(readError || !evidence)
        throw new TRPCError({code:"NOT_FOUND",message:"دليل الافتتاحية غير متاح في هذا الفرع."});
      if(input.accept){
        const {data:custody,error:custodyError}=await admin
          .from("financial_gl_opening_document_custody")
          .select("evidence_id,tenant_id,site_id,opening_id,opening_line_id,storage_key,document_sha256,mime_type,byte_size")
          .eq("evidence_id",input.evidenceId).maybeSingle();
        if(custodyError || !custody ||
          Number(custody.tenant_id)!==access.tenantId ||
          Number(custody.site_id)!==input.siteId ||
          Number(custody.opening_id)!==Number(evidence.opening_id) ||
          Number(custody.opening_line_id)!==Number(evidence.opening_line_id) ||
          !openingDocumentHashMatches(custody.document_sha256,evidence.source_document_sha256))
          throw new TRPCError({code:"BAD_REQUEST",message:"لا يمكن اعتماد دليل دون سجل حيازة مطابق للملف الأصلي."});
        const {data:file,error:fileError}=await admin.storage
          .from(process.env.SUPABASE_STORAGE_BUCKET ?? "powerhub-private")
          .download(custody.storage_key);
        if(fileError || !file)
          throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر تنزيل المستند الأصلي للتحقق من بصمته."});
        let proof:{byteSize:number;sha256:string};
        try{
          proof=openingDocumentDetails(Buffer.from(await file.arrayBuffer()),custody.mime_type);
        }catch{
          throw new TRPCError({code:"BAD_REQUEST",message:"محتوى المستند المخزن غير صالح للمراجعة."});
        }
        if(proof.byteSize!==Number(custody.byte_size) ||
          !openingDocumentHashMatches(proof.sha256,custody.document_sha256))
          throw new TRPCError({code:"BAD_REQUEST",message:"فشلت مطابقة البصمة الفعلية لملف الافتتاحية."});
      }
      const {data,error}=await admin.rpc("powerhub_financial_gl_opening_evidence_review",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,
        p_evidence_id:input.evidenceId,p_reviewer_id:ctx.user.id,
        p_accept:input.accept,p_note:input.note,
      });
      if(error || !data || typeof data!=="object" || Array.isArray(data))
        throw new TRPCError({code:"BAD_REQUEST",
          message:"تعذرت المراجعة؛ تحقق من استقلالية المراجع وصلاحياته وحالة المستند."});
      const result=data as Record<string,unknown>;
      if(Number(result.evidenceId)!==input.evidenceId ||
        result.status!==(input.accept?"verified":"rejected"))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"نتيجة مراجعة المستند غير موثوقة."});
      return {...result,documentBytesVerified:input.accept,
        accountingCertification:"NOT_CERTIFIED" as const};
    }),
    financialGLOpeningCreate: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      asOfDate:z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
      evidenceReference:z.string().trim().min(8).max(250),
      description:z.string().trim().min(10).max(1000),
      operationKey:z.string().trim().min(8).max(180),
      lines:z.array(z.object({
        accountCode:z.string().regex(/^\d{3,8}$/),
        side:z.enum(["debit","credit"]),
        amount:z.number().finite().positive().max(100000000000).refine(
          n=>Math.abs(n*100-Math.round(n*100))<0.000001,
          "يجب ألا يتجاوز المبلغ منزلتين عشريتين"),
        evidenceReference:z.string().trim().min(3).max(250),
      })).min(0).max(500).refine(lines => lines.length === 0 || lines.length >= 2,
        "الافتتاحية إما صفرية دون سطور، أو تتضمن سطرين متوازنين على الأقل"),
    })).mutation(async ({ctx,input})=>{
      if ((input.lines.length === 0) !== input.evidenceReference.startsWith("ZERO-OPENING:"))
        throw new TRPCError({code:"BAD_REQUEST",
          message:"الافتتاحية الصفرية تحتاج مرجع ZERO-OPENING: ولا تسمح بأي سطور مالية مصطنعة."});
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageExpenses");
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_gl_opening_create",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,p_user_id:ctx.user.id,
        p_as_of_date:input.asOfDate,p_evidence_reference:input.evidenceReference,
        p_description:input.description,p_operation_key:input.operationKey,
        p_lines:input.lines,
      });
      if(error || !data || typeof data!=="object" || Array.isArray(data))
        throw new TRPCError({code:"BAD_REQUEST",message:"تعذر إنشاء الرصيد الافتتاحي؛ تحقق من المستندات والتوازن والصلاحيات."});
      const result=data as Record<string,unknown>;
      if(!Number.isSafeInteger(Number(result.openingId)) || Number(result.openingId)<=0
        || !["draft","posted"].includes(String(result.status)))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر تأكيد حالة الرصيد الافتتاحي بعد الحفظ."});
      return result;
    }),
    financialGLOpeningPost: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),openingId:z.number().int().positive(),
    })).mutation(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageExpenses");
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_gl_opening_post",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,
        p_opening_id:input.openingId,p_approver_id:ctx.user.id,
      });
      if(error || !data || typeof data!=="object" || Array.isArray(data))
        throw new TRPCError({code:"BAD_REQUEST",
          message:"تعذر اعتماد الرصيد الافتتاحي؛ يتطلب مراجِعاً مختلفاً ومطابقة كاملة."});
      const result=data as Record<string,unknown>;
      if(result.status!=="posted" || !Number.isSafeInteger(Number(result.entryId))
        || Number(result.entryId)<=0)
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر تأكيد ترحيل الرصيد الافتتاحي إلى دفتر الأستاذ."});
      return result;
    }),
    financialGLOpeningVoid: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),openingId:z.number().int().positive(),
      reason:z.string().trim().min(10).max(1000),
    })).mutation(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageExpenses");
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_gl_opening_void",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,
        p_opening_id:input.openingId,p_actor_id:ctx.user.id,p_reason:input.reason,
      });
      if(error || !data || typeof data!=="object" || Array.isArray(data)
        || (data as Record<string,unknown>).status!=="void")
        throw new TRPCError({code:"BAD_REQUEST",
          message:"تعذر إلغاء المسودة الافتتاحية؛ القيد المعتمد غير قابل للحذف."});
      return data;
    }),
    financialServiceMonthAllocation: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      const {data,error}=await supabaseAdmin().rpc(
        "powerhub_financial_service_month_allocation",{
          p_tenant_id:access.tenantId,p_site_id:input.siteId,
          p_period:input.period,p_as_of:new Date().toISOString(),
        });
      if(error || !data || typeof data!=="object" || Array.isArray(data))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر توزيع إيراد الخدمة على الأشهر؛ لم تُعرض نتيجة ناقصة."});
      const result=data as Record<string,unknown>;
      if(result.tenantId!==access.tenantId || result.siteId!==input.siteId
        || result.period!==input.period
        || result.recognitionPolicyVersion!=="gaza-invoice-service-calendar-days-v1"
        || result.isBilledServiceAllocation!==true
        || result.isEarnedRevenueCertified!==false
        || result.accountingCertification!=="NOT_CERTIFIED"
        || result.isCompleteAccrualStatement!==false
        || !Number.isSafeInteger(Number(result.monthlyServiceAllocationExTaxMinor)))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"نتيجة توزيع الخدمة غير متسقة أو غير مسموح بعرضها."});
      return result;
    }),
    // B1: on-demand, site-only statements. Distinct from cashflow and final P&L.
    // B2: site and central-site permissions are independently enforced.
    // B3 preliminary rollup: check each active site, never leak unauthorized branches.
    // B5 / single-branch first: tenant-scoped branch complexity for financial UX.
    // A platform admin's global visible-site count is never a tenant scope.
    financialGLSiteScope: protectedProcedure.input(siteScoped).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      const {data,error,count}=await supabaseAdmin().from("sites")
        .select("id",{count:"exact"}).eq("tenant_id",access.tenantId)
        .eq("status","active").order("id",{ascending:true}).limit(31);
      if(error || !data || typeof count!=="number" ||
         !Number.isSafeInteger(count) || count<1 || count>30 ||
         data.length!==count || !data.some(site=>Number(site.id)===input.siteId))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر تأكيد عدد الفروع التابعة للاشتراك؛ أُخفيت أدوات التجميع حتى إعادة التحقق."});
      return {siteId:input.siteId,activeSiteCount:count,
        hasMultipleActiveSites:count>1};
    }),
    financialGLTenantRollup: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      await requireTenantMultiBranchEntitlement(access.tenantId);
      const {data:sites,error:sitesError}=await supabaseAdmin().from("sites")
        .select("id").eq("tenant_id",access.tenantId).eq("status","active").limit(31);
      if(sitesError || !sites || sites.length===0 || sites.length>30)
        throw new TRPCError({code:"BAD_REQUEST",message:"تعذر تأكيد نطاق الفروع قبل تجميع الأرقام."});
      for(const site of sites){
        const member=await requireSupabaseSiteRole(ctx.user.id,Number(site.id),
          ["owner","manager","accountant","viewer"],"viewFinancialReports");
        if(member.tenantId!==access.tenantId)
          throw new TRPCError({code:"FORBIDDEN",message:"فرع غير مخوّل ضمن التقرير."});
      }
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_gl_tenant_rollup",{
        p_tenant_id:access.tenantId,p_period:input.period,
      });
      if(error || !data || typeof data!=="object" || Array.isArray(data))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر حساب التجميع الأولي."});
      const v=data as Record<string,unknown>;
      const position=v.positionBeforeEliminations as Record<string,unknown>|undefined;
      if(v.tenantId!==access.tenantId || v.period!==input.period ||
       v.status!=="PRELIMINARY_MULTI_SITE_ROLLUP" ||
       v.accountingCertification!=="NOT_CERTIFIED" ||
       v.isConsolidatedFinancialStatements!==false ||
       v.isFinalProfit!==false || v.isFinalBalanceSheet!==false ||
       v.companyAccountsIncluded!==false ||
       v.interSiteTransferEliminationStatus!=="NOT_INDEPENDENTLY_RECONCILED" ||
       !Array.isArray(v.sites) || v.sites.length!==sites.length ||
       v.siteCount!==sites.length || !position || Number(position.equationDifference)!==0)
       throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"بيانات التجميع الأولي غير متسقة."});
      // B3.9 independently reconcile operational transfer pairs with both GL
      // journals. This preview does NOT post eliminations or certify statements.
      const {data:postingProof,error:postingError}=await supabaseAdmin().rpc(
        "powerhub_financial_gl_inter_site_posting_audit",{
          p_tenant_id:access.tenantId,p_period:input.period,
        });
      if(postingError||!postingProof||typeof postingProof!=="object"
        ||Array.isArray(postingProof))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر التحقق المستقل من قيود التحويل بين الفروع."});
      const proof=postingProof as Record<string,unknown>;
      if(proof.tenantId!==access.tenantId||proof.period!==input.period
         ||proof.accountingCertification!=="NOT_CERTIFIED"
         ||proof.isConsolidatedFinancialStatements!==false
         ||proof.isFinalFinancialAcceptance!==false
         ||proof.doesNotPostEliminationGL!==true
         ||!Number.isSafeInteger(Number(proof.sourceCount))
         ||!Number.isSafeInteger(Number(proof.invalidPairCount))
         ||!Number.isSafeInteger(Number(proof.matchedPairCount))
         ||!Number.isSafeInteger(Number(proof.pendingPairCount))
         ||!Number.isSafeInteger(Number(proof.orphanGLEntryCount))
         ||!["NO_INTER_SITE_SOURCE_OBSERVED","SOURCE_AWAITS_DUAL_SITE_GL",
             "MATCHED_DUE_FROM_TO_PRELIMINARY_ONLY","BLOCKED_INTEGRITY"].includes(String(proof.status)))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"دليل الاستبعاد بين الفروع غير متسق، لم تُعرض نتائج غير متحقق منها."});
      return {...v,interSiteGLProof:proof} as Record<string,unknown>;
    }),
    // B2: management workspace. A server-side, tenant-scoped snapshot only.
    // ALL active branches must be report-visible before revealing policy details.
    financialGLCentralPolicyWorkspace: protectedProcedure.input(z.object({
      centralSiteId:z.number().int().positive(),
      period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.centralSiteId,
        ["owner","manager","accountant"],"manageExpenses");
      await requireTenantMultiBranchEntitlement(access.tenantId);
      const [branches,policies,entries]=await Promise.all([
        supabaseAdmin().from("sites").select("id,name").eq("tenant_id",access.tenantId)
          .eq("status","active").order("id",{ascending:true}).limit(51),
        supabaseAdmin().from("financial_gl_central_allocation_policies")
          .select("id,status,prepared_by,approved_by,source_entry_ids,weights,evidence_reference,created_at,approved_at")
          .eq("tenant_id",access.tenantId).eq("central_site_id",input.centralSiteId)
          .eq("period",input.period).limit(2),
        supabaseAdmin().from("financial_gl_entries")
          .select("id,source_id,period,source_type")
          .eq("tenant_id",access.tenantId).eq("site_id",input.centralSiteId)
          .eq("period",input.period).eq("source_type","expense")
          .is("reverses_entry_id",null).order("id",{ascending:false}).limit(101),
      ]);
      if(branches.error || policies.error || entries.error ||
        !branches.data || !policies.data || !entries.data ||
        branches.data.length===0 || branches.data.length>50 ||
        policies.data.length>1)
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر تأكيد الفروع أو مصادر المصروف والسياسة الحالية."});
      for(const branch of branches.data){
        const allowed=await requireSupabaseSiteRole(ctx.user.id,Number(branch.id),
          ["owner","manager","accountant","viewer"],"viewFinancialReports");
        if(allowed.tenantId!==access.tenantId)
          throw new TRPCError({code:"FORBIDDEN",
            message:"لا يُسمح بإعداد توزيع مالي يتضمن فروعًا خارج نطاق صلاحياتك."});
      }
      const current=policies.data[0];
      if(current && (!Array.isArray(current.weights) ||
        !Array.isArray(current.source_entry_ids) ||
        !["draft","approved"].includes(current.status)))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"بيانات سياسة التوزيع غير متسقة."});
      let currentPool:number|null=null;
      if(current){
        const {data,error}=await supabaseAdmin().rpc("powerhub_financial_gl_central_pool_check",{
          pt:access.tenantId,ps:input.centralSiteId,pp:input.period,
          ids:current.source_entry_ids,weights:current.weights,
        });
        const pool=Number(data);
        if(error || data==null || !Number.isFinite(pool) || pool<=0)
          throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
            message:"لم تعد مصادر التكلفة المسجلة مطابقة؛ أوقف الاعتماد لحين مراجعتها."});
        currentPool=pool;
      }
      const policy=current ? {
        id:Number(current.id),status:current.status,
        preparedBy:Number(current.prepared_by),
        approvedBy:current.approved_by==null?null:Number(current.approved_by),
        sourceEntryIds:current.source_entry_ids.map(Number),
        weights:(current.weights as Array<{siteId:number;basisPoints:number}>)
          .map(w=>({siteId:Number(w.siteId),basisPoints:Number(w.basisPoints)})),
        evidenceReference:String(current.evidence_reference),
        createdAt:String(current.created_at),approvedAt:current.approved_at,
        centralCostPool:currentPool,
      }:null;
      return {
        tenantId:access.tenantId,centralSiteId:input.centralSiteId,period:input.period,
        accountingCertification:"NOT_CERTIFIED" as const,
        currentUserId:ctx.user.id,
        policy,
        canApprove:policy?.status==="draft" && policy.preparedBy!==ctx.user.id,
        sites:branches.data.map(b=>({id:Number(b.id),name:String(b.name)})),
        sourceCandidates:entries.data.slice(0,100).map(e=>({
          id:Number(e.id),sourceId:String(e.source_id),sourceType:String(e.source_type),
        })),
        sourceCandidatesTruncated:entries.data.length>100,
      };
    }),
    financialGLCentralPolicyPreview: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),centralSiteId:z.number().int().positive(),
      period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      await requireTenantMultiBranchEntitlement(access.tenantId);
      const central=await requireSupabaseSiteRole(ctx.user.id,input.centralSiteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      if(central.tenantId!==access.tenantId) throw new TRPCError({code:"FORBIDDEN",
        message:"لا يسمح بعرض تكلفة مركزية من اشتراك مختلف."});
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_gl_central_policy_preview",{
        pt:access.tenantId,ps:input.siteId,pp:input.period,central_site:input.centralSiteId,
      });
      if(error || !data || typeof data!=="object" || Array.isArray(data))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر احتساب التوزيع الإداري."});
      const value=data as Record<string,unknown>;
      if(value.tenantId!==access.tenantId || value.siteId!==input.siteId || value.period!==input.period
        || value.accountingCertification!=="NOT_CERTIFIED"
        || value.doesNotPostGL!==true || value.isFinalBranchProfit!==false
        || !["NOT_CONFIGURED","DRAFT_NOT_APPROVED","MANAGEMENT_ALLOCATION_APPROVED"].includes(String(value.status)))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"نتيجة التوزيع الإداري غير موثوقة."});
      return value;
    }),
    financialGLCentralPolicyPrepare: protectedProcedure.input(z.object({
      centralSiteId:z.number().int().positive(),
      period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
      evidenceReference:z.string().trim().min(8).max(250),
      operationKey:z.string().trim().min(8).max(180),
      sourceEntryIds:z.array(z.number().int().positive()).min(1).max(100),
      weights:z.array(z.object({siteId:z.number().int().positive(),
        basisPoints:z.number().int().min(1).max(10000)})).min(2).max(50),
    })).mutation(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.centralSiteId,
        ["owner","manager","accountant"],"manageExpenses");
      await requireTenantMultiBranchEntitlement(access.tenantId);
      for(const weight of input.weights){
        const target=await requireSupabaseSiteRole(ctx.user.id,weight.siteId,
          ["owner","manager","accountant"],"viewFinancialReports");
        if(target.tenantId!==access.tenantId)throw new TRPCError({code:"FORBIDDEN",
          message:"لا يمكن تخصيص تكلفة لفرع خارج الاشتراك أو دون إذن."});
      }
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_gl_central_policy_prepare",{
        pt:access.tenantId,ps:input.centralSiteId,pp:input.period,actor:ctx.user.id,
        evidence:input.evidenceReference,opkey:input.operationKey,
        ids:input.sourceEntryIds,weights:input.weights,
      });
      if(error || !data || typeof data!=="object" || Array.isArray(data))
        throw new TRPCError({code:"BAD_REQUEST",message:"لم يتم إنشاء سياسة توزيع، تحقق من الأدلة ومجموع النسب."});
      const v=data as Record<string,unknown>;
      if(!Number.isSafeInteger(Number(v.policyId)) || !["draft","approved"].includes(String(v.status))
        || v.accountingCertification!=="NOT_CERTIFIED")
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر تأكيد إنشاء سياسة التوزيع."});
      return v;
    }),
    financialGLCentralPolicyApprove: protectedProcedure.input(z.object({
      centralSiteId:z.number().int().positive(),policyId:z.number().int().positive(),
    })).mutation(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.centralSiteId,
        ["owner","manager","accountant"],"manageExpenses");
      await requireTenantMultiBranchEntitlement(access.tenantId);
      // Authorization is independent of the central-site privilege. A manager
      // must not approve allocations involving branches they cannot inspect.
      const {data:rows,error:policyError}=await supabaseAdmin()
        .from("financial_gl_central_allocation_policies")
        .select("weights").eq("id",input.policyId).eq("tenant_id",access.tenantId)
        .eq("central_site_id",input.centralSiteId).limit(2);
      if(policyError || !rows || rows.length!==1 || !Array.isArray(rows[0].weights))
        throw new TRPCError({code:"BAD_REQUEST",message:"تعذر تأكيد سياسة التوزيع المحددة."});
      for(const weight of rows[0].weights as Array<{siteId:number}>){
        const targetSite=Number(weight.siteId);
        if(!Number.isSafeInteger(targetSite) || targetSite<=0)
          throw new TRPCError({code:"BAD_REQUEST",message:"تحتوي السياسة على فرع غير صالح."});
        const target=await requireSupabaseSiteRole(ctx.user.id,targetSite,
          ["owner","manager","accountant","viewer"],"viewFinancialReports");
        if(target.tenantId!==access.tenantId)
          throw new TRPCError({code:"FORBIDDEN",message:"ليست لديك صلاحية مراجعة أحد الفروع المستفيدة."});
      }
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_gl_central_policy_approve",{
        pt:access.tenantId,ps:input.centralSiteId,policy_id:input.policyId,actor:ctx.user.id,
      });
      if(error || !data || typeof data!=="object" || Array.isArray(data))
        throw new TRPCError({code:"BAD_REQUEST",message:"تعذر اعتماد السياسة؛ يجب أن يكون المعتمد مختلفًا عن معدّها."});
      const v=data as Record<string,unknown>;
      if(Number(v.policyId)!==input.policyId || v.status!=="approved"
        || v.accountingCertification!=="NOT_CERTIFIED")
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"لم يؤكد الخادم اعتماد سياسة التوزيع."});
      return v;
    }),
    // B4.2: verify every linked company-account transaction against its source and GL.
    // Only post-verification synthetic fixture exclusion; no booking or certification.
    financialGLCompanyMovementAudit: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      const {data,error}=await measureB5Stage("financialRpc", () => supabaseAdmin().rpc("powerhub_financial_gl_company_movement_audit",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,p_period:input.period,
      }));
      if(error || !data || typeof data!=="object" || Array.isArray(data))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر تدقيق حركات حسابات الشركة؛ لم تُعتمد أي نتيجة جزئية."});
      const v=data as Record<string,unknown>;
      if(v.tenantId!==access.tenantId || v.siteId!==input.siteId ||
        v.period!==input.period || v.accountingCertification!=="NOT_CERTIFIED" ||
        v.isApproved!==false || v.isFinalBalanceSheet!==false ||
        !["LINKED_ACCOUNT_MOVEMENTS_MATCH_NOT_CERTIFIED","BLOCKED_ACCOUNT_MOVEMENT_AUDIT"].includes(String(v.status)) ||
        !Number.isSafeInteger(Number(v.linkedMovementCount)) ||
        !Number.isSafeInteger(Number(v.mismatchCount)) ||
        !Number.isSafeInteger(Number(v.orphanOperationalSourceCount)) ||
        !Number.isSafeInteger(Number(v.unlinkedNonFixtureMovementCount)) ||
        !Number.isSafeInteger(Number(v.aggregateUnresolvedCount)) ||
        !Number.isSafeInteger(Number(v.fixtureExcludedCount)) ||
        !Array.isArray(v.mismatchExamples) || v.mismatchExamples.length>20 ||
        !Array.isArray(v.accountBalancesLinkedOnly) || !Array.isArray(v.limitations) ||
        (v.status==="LINKED_ACCOUNT_MOVEMENTS_MATCH_NOT_CERTIFIED" &&
          (Number(v.mismatchCount)!==0 || Number(v.orphanOperationalSourceCount)!==0 ||
           Number(v.unlinkedNonFixtureMovementCount)!==0 || Number(v.aggregateUnresolvedCount)!==0)))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"نتيجة مطابقة حسابات الشركة غير متسقة مع نطاق الفرع أو أدلة GL."});
      return v;
    }),
    // B4.1: document-level GL source audit; no endorsement, no client RPC exposure.
    financialGLSubledgerDocumentAudit: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_gl_subledger_document_audit",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,p_period:input.period,
      });
      if(error || !data || typeof data!=="object" || Array.isArray(data))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر تدقيق مصادر المستندات المالية؛ لا توجد نتيجة معتمدة."});
      if(!isBoundGLDocumentAudit(data,{tenantId:access.tenantId,siteId:input.siteId,period:input.period}))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"نتيجة تدقيق المستندات ناقصة أو غير متسقة مع نطاق الفرع."});
      return data;
    }),
    // B4: bounded, on-demand, read-only comparison. No automated certification.
    financialGLSubledgerReconciliation: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      const {data,error}=await measureB5Stage("financialRpc", () => supabaseAdmin().rpc("powerhub_financial_gl_subledger_reconciliation",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,p_period:input.period,
      }));
      if(error || !data || typeof data!=="object" || Array.isArray(data))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذرت مطابقة الدفاتر المساعدة؛ لم يتم إصدار نتيجة معتمدة."});
      const v=data as Record<string,unknown>;
      if(v.tenantId!==access.tenantId || v.siteId!==input.siteId
        || v.period!==input.period || v.accountingCertification!=="NOT_CERTIFIED"
        || v.isFinalBalanceSheet!==false || v.isApproved!==false
        || !Array.isArray(v.checks) || v.checks.length!==5
        || !["MATCHED_NUMERICALLY_NOT_CERTIFIED","BLOCKED_RECONCILIATION"].includes(String(v.status))
        || !Number.isSafeInteger(Number(v.unresolvedCount))
        || !Number.isSafeInteger(Number(v.differenceCount)))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"نتيجة المطابقة ناقصة أو لا تطابق الفرع المطلوب."});
      return v;
    }),

    // Master finance C: server-only complete GL aggregation, on-demand, no cached exports.

    // Phase C: no default dashboard fetch. A complete PostgreSQL aggregation,
    // scoped to one site or all independently authorized sites of an entitled tenant.
    financialGLMonthlyTrend: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      endPeriod:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
      months:z.number().int().min(1).max(12).default(6),
      allSites:z.boolean().default(false),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      let siteIds=[input.siteId];
      if(input.allSites){
        await requireTenantMultiBranchEntitlement(access.tenantId);
        const {data:sites,error:sitesError}=await supabaseAdmin().from("sites")
          .select("id").eq("tenant_id",access.tenantId).eq("status","active")
          .order("id",{ascending:true}).limit(31);
        if(sitesError||!sites||sites.length<2||sites.length>30)
          throw new TRPCError({code:"FORBIDDEN",
            message:"تعذر إثبات أهلية الاشتراك أو نطاق الفروع للمقارنة."});
        siteIds=sites.map(s=>Number(s.id));
        for(const id of siteIds){
          const member=await requireSupabaseSiteRole(ctx.user.id,id,
            ["owner","manager","accountant","viewer"],"viewFinancialReports");
          if(member.tenantId!==access.tenantId)
            throw new TRPCError({code:"FORBIDDEN",
              message:"لا يمكن مقارنة فروع غير مخولة أو من اشتراك آخر."});
        }
      }
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_gl_monthly_trend",{
        p_tenant_id:access.tenantId,p_site_ids:siteIds,
        p_end_period:input.endPeriod,p_months:input.months,
      });
      if(error||!data)throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
        message:"تعذر تكوين الاتجاه المحاسبي الكامل من قاعدة البيانات."});
      try {
        return validateGLTrend(data,{tenantId:access.tenantId,siteIds,
          endPeriod:input.endPeriod,months:input.months,allSites:input.allSites});
      } catch {
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"المقارنة المالية لا تطابق حدود الاشتراك والفترة أو مصدر الأستاذ العام."});
      }
    }),
    financialGLMonthlyComparison: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      currentPeriod:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
      previousPeriod:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_gl_monthly_comparison",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,
        p_current_period:input.currentPeriod,p_previous_period:input.previousPeriod,
      });
      if(error||!data)throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
        message:"تعذر تأكيد مصدر المقارنة المحاسبية؛ لا تُعرض نتيجة جزئية."});
      try{return validateGLMonthlyComparison(data,{tenantId:access.tenantId,siteId:input.siteId,
        currentPeriod:input.currentPeriod,previousPeriod:input.previousPeriod});}
      catch{throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
        message:"نتيجة المقارنة المحاسبية غير متسقة مع الأستاذ العام."});}
    }),
    // A mutation forces a fresh read on every download and rejects a stale snapshot.
    financialGLMonthlyComparisonExport: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      currentPeriod:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
      previousPeriod:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
      expectedFingerprint:z.string().regex(/^[0-9a-f]{32}$/),
    })).mutation(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_gl_monthly_comparison",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,
        p_current_period:input.currentPeriod,p_previous_period:input.previousPeriod,
      });
      if(error||!data)throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
        message:"فشل التحقق من مصدر ملف التصدير؛ لم يُنتج ملف."});
      let result:ReturnType<typeof validateGLMonthlyComparison>;
      try{result=validateGLMonthlyComparison(data,{tenantId:access.tenantId,siteId:input.siteId,
        currentPeriod:input.currentPeriod,previousPeriod:input.previousPeriod},
        input.expectedFingerprint);}
      catch{throw new TRPCError({code:"PRECONDITION_FAILED",
        message:"تغيرت بيانات الأستاذ أو تعذر التحقق من لقطة المصدر؛ حدّث التقرير قبل التصدير."});}
      if(!result.canExport||result.status!=="COMPARABLE_PRELIMINARY")
        throw new TRPCError({code:"PRECONDITION_FAILED",
          message:"يوجد نقص في دليل السياسة أو تغطية المصدر؛ تصدير المقارنة محجوب."});
      return result;
    }),
    financialGLSiteStatements: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      const {data,error}=await measureB5Stage("financialRpc", () => supabaseAdmin().rpc("powerhub_financial_gl_site_statements",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,p_period:input.period,
      }));
      if(error || !data || typeof data!=="object" || Array.isArray(data))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر إعداد القوائم الأولية من الأستاذ العام؛ لن تُعرض نتائج ناقصة."});
      const statement=data as Record<string,unknown>;
      const income=statement.incomeStatement as Record<string,unknown>|undefined;
      const position=statement.balanceSheet as Record<string,unknown>|undefined;
      const branch=statement.branchProfitability as Record<string,unknown>|undefined;
      const consolidation=statement.consolidation as Record<string,unknown>|undefined;
      if(statement.tenantId!==access.tenantId || statement.siteId!==input.siteId
        || statement.period!==input.period || statement.siteScope!=="SITE_ONLY"
        || statement.accountingCertification!=="NOT_CERTIFIED"
        || statement.isFinalProfit!==false || statement.isFinalBalanceSheet!==false
        || statement.isCompleteAccrualStatement!==false
        || statement.isMathematicallyBalanced!==true
        || !Array.isArray(statement.accounts)
        || !Number.isSafeInteger(Number(statement.glEntryCount))
        || !income || income.isFinalProfit!==false
        || !Number.isFinite(Number(income.provisionalNetResult))
        || !position || position.isFinalBalanceSheet!==false
        || Number(position.equationDifference)!==0
        || !branch || branch.isFinalBranchProfit!==false
        || branch.centralCostAllocationStatus!=="NOT_CONFIGURED_OR_APPROVED"
        || !consolidation || consolidation.status!=="NOT_CONSOLIDATED"){
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"القوائم الأولية غير متسقة مع نطاق الفرع أو دفتر الأستاذ؛ لم يُعتمد التقرير."});
      }
      return statement;
    }),
    financialGLTrialBalance: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_gl_trial_balance",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,p_period:input.period,
      });
      if(error || !data || typeof data!=="object" || Array.isArray(data))
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر استخراج ميزان المراجعة؛ لا توجد نتيجة جزئية معتمدة."});
      const trial=data as Record<string,unknown>;
      if(trial.tenantId!==access.tenantId || trial.siteId!==input.siteId
        || trial.throughPeriod!==input.period
        || trial.accountingCertification!=="NOT_CERTIFIED"
        || trial.isFinalBalanceSheet!==false
        || trial.isMathematicallyBalanced!==true
        || Number(trial.difference)!==0
        || !Array.isArray(trial.accounts) || !trial.sourceCoverage)
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"ميزان المراجعة غير متوازن أو لا يطابق بيانات الفرع."});
      return trial;
    }),
    // A21: exact Staging cohort review. Both actors are taken from authenticated
    // sessions, not user-controlled input or inferred from fixture metadata.
    // The read path never grants accounting certification.
    financialGLFixtureStatus: protectedProcedure.input(siteScoped).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageExpenses");
      if(access.tenantId!==1 || input.siteId!==1 ||
        process.env.SUPABASE_URL?.replace(/\/$/,"")!=="https://iyuryuhaylhisjfcrwkz.supabase.co"){
        throw new TRPCError({code:"FORBIDDEN",message:"مراجعة مجموعة الأداء التجريبية متاحة لبيئة Staging المحددة فقط."});
      }
      const {data,error}=await supabaseAdmin()
        .from("financial_gl_staging_fixture_manifests")
        .select("id,status,row_count,sha256,prepared_by_user_id,reviewed_by_user_id,reviewed_at")
        .eq("tenant_id",1).eq("site_id",1).eq("cohort_key","STG-PERF-20261105")
        .maybeSingle();
      if(error) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
        message:"تعذر قراءة سجل مراجعة عزل حركات الأداء."});
      if(!data){
        // The exact Staging cohort was SHA-verified before its rows were frozen.
        // Read the guarded, indexed proof here instead of rehashing 250k rows
        // on every dashboard visit. Human-reviewed manifests retain the full
        // verifier below, and a failed fast proof never excludes any movement.
        const response=await supabaseAdmin().rpc("powerhub_financial_gl_fast_staging_fixture_proof",{
          pt:1,ps:1,
        });
        if(response.error || !response.data || typeof response.data!=="object"
          || Array.isArray(response.data)) throw new TRPCError({
            code:"INTERNAL_SERVER_ERROR",message:"تعذر التحقق من حالة الاستبعاد التقني لمجموعة الأداء."});
        const proof=response.data as Record<string,unknown>;
        const technical=proof.verified===true &&
          proof.verificationMode==="STAGING_PRELAUNCH_TECHNICAL" &&
          proof.humanReviewed===false &&
          Number(proof.quarantinedCount)===250000 &&
          proof.financialCertification==="NOT_CERTIFIED";
        if(technical){
          return {status:"verified" as const,manifestId:null as number|null,
            fixtureCount:250000,manifestSha256:String(proof.sha256),
            canReview:false,verified:true,reason:String(proof.reason),
            preparerIsCurrentUser:false,reviewedAt:null as string|null,
            verificationMode:"technical" as const};
        }
        if(proof.verified===true) throw new TRPCError({
          code:"INTERNAL_SERVER_ERROR",message:"دليل العزل لا يطابق مسار المراجعة المستقلة المتوقع."});
        return {status:"not_prepared" as const,manifestId:null as number|null,
          fixtureCount:250000,manifestSha256:null as string|null,canReview:false,
          verified:false,reason:String(proof.reason??"NO_APPROVED_MANIFEST"),
          preparerIsCurrentUser:false,reviewedAt:null as string|null,
          verificationMode:"none" as const};
      }
      if(data.status!=="pending" && data.status!=="verified") throw new TRPCError({
        code:"INTERNAL_SERVER_ERROR",message:"حالة سجل العزل غير معروفة."});
      let proof:Record<string,unknown>={verified:false,reason:"AWAITING_DIFFERENT_REVIEWER"};
      if(data.status==="verified"){
        const response=await supabaseAdmin().rpc("powerhub_financial_gl_verify_staging_fixture",{
          p_tenant_id:1,p_site_id:1,
        });
        if(response.error || !response.data || typeof response.data!=="object"
          || Array.isArray(response.data)) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر إعادة التحقق من بصمة حركات الأداء."});
        proof=response.data as Record<string,unknown>;
      }
      const id=Number(data.id);
      if(!Number.isSafeInteger(id)||id<=0 || Number(data.row_count)!==250000)
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"سجل العزل لا يطابق المجموعة المعتمدة."});
      return {status:data.status as "pending"|"verified",manifestId:id,
        fixtureCount:Number(data.row_count),
        manifestSha256:String(data.sha256),
        canReview:data.status==="pending" && Number(data.prepared_by_user_id)!==ctx.user.id,
        preparerIsCurrentUser:Number(data.prepared_by_user_id)===ctx.user.id,
        verified:data.status==="verified" && proof.verified===true &&
          Number(proof.quarantinedCount)===250000,
        reason:String(proof.reason??"UNKNOWN"),
        reviewedAt:data.reviewed_at as string|null,
        verificationMode:"human" as const};
    }),
    financialGLFixturePrepare: protectedProcedure.input(siteScoped).mutation(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageExpenses");
      if(access.tenantId!==1 || input.siteId!==1 ||
        process.env.SUPABASE_URL?.replace(/\/$/,"")!=="https://iyuryuhaylhisjfcrwkz.supabase.co"){
        throw new TRPCError({code:"FORBIDDEN",message:"لا يمكن إعداد عزل تجريبي خارج Staging."});
      }
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_gl_fixture_manifest_prepare",{
        p_tenant_id:1,p_site_id:1,p_actor_id:ctx.user.id,
      });
      if(error || !Number.isSafeInteger(Number(data)) || Number(data)<=0)
        throw new TRPCError({code:"BAD_REQUEST",message:"تعذر إعداد سجل العزل؛ راجع الصلاحيات وحالة البيانات."});
      return {manifestId:Number(data),status:"pending_or_existing" as const,
        accountingCertification:"NOT_CERTIFIED" as const};
    }),
    financialGLFixtureReview: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      manifestId:z.number().int().positive(),
      acknowledgedIndependentReview:z.literal(true),
    })).mutation(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageExpenses");
      if(access.tenantId!==1 || input.siteId!==1 ||
        process.env.SUPABASE_URL?.replace(/\/$/,"")!=="https://iyuryuhaylhisjfcrwkz.supabase.co"){
        throw new TRPCError({code:"FORBIDDEN",message:"لا يمكن مراجعة العزل التجريبي خارج Staging."});
      }
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_gl_fixture_manifest_review",{
        p_tenant_id:1,p_site_id:1,p_id:input.manifestId,p_reviewer_id:ctx.user.id,
      });
      if(error || !data || typeof data!=="object" || Array.isArray(data)) {
        throw new TRPCError({code:error?.message?.includes("GL_FIXTURE_SELF_REVIEW")?"FORBIDDEN":"BAD_REQUEST",
          message:error?.message?.includes("GL_FIXTURE_SELF_REVIEW")
            ?"يجب أن يراجع المجموعة شخص مستقل عن مُعد السجل."
            :error?.message?.includes("GL_FIXTURE_REVIEW_CONTENT_MISMATCH")
            ?"تغير محتوى مجموعة الأداء أو بصمتها؛ تم إلغاء الاعتماد بالكامل."
            :"تعذرت المراجعة المستقلة لسجل العزل."});
      }
      const result=data as Record<string,unknown>;
      if(result.status!=="verified" || Number(result.manifestId)!==input.manifestId){
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"لم يؤكد الخادم اعتماد سجل العزل."});
      }
      const proof=await supabaseAdmin().rpc("powerhub_financial_gl_verify_staging_fixture",{
        p_tenant_id:1,p_site_id:1,
      });
      const checked=proof.data as Record<string,unknown>|null;
      if(proof.error || !checked || checked.verified!==true
        || Number(checked.quarantinedCount)!==250000
        || checked.financialCertification!=="NOT_CERTIFIED"){
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تمت المراجعة لكن تعذر إعادة التحقق من مجموعة الأداء. لا تعتبرها معتمدة حتى إعادة الفحص."});
      }
      return {manifestId:input.manifestId,verified:true,
        quarantinedTestMovements:250000,
        accountingCertification:"NOT_CERTIFIED" as const};
    }),
    financialGLSourceCoverage: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_gl_source_coverage",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,p_period:input.period,
      });
      if(error || !data || typeof data!=="object" || Array.isArray(data)){
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر فحص تغطية القيود المالية؛ لم تُعرض نتائج جزئية."});
      }
      const coverage=data as Record<string,unknown>;
      if(coverage.tenantId!==access.tenantId ||
         coverage.siteId!==input.siteId ||
         coverage.period!==input.period ||
         coverage.accountingCertification!=="NOT_CERTIFIED" ||
         coverage.isFinalProfit!==false ||
         coverage.isCompleteAccrualStatement!==false ||
         !coverage.sources || !coverage.opening || !coverage.gl ||
         !Number.isSafeInteger(Number(coverage.unreconciledSourceCount))){
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"نتيجة فحص المطابقة غير مكتملة أو لا تطابق نطاق الفرع."});
      }
      return coverage;
    }),
    accrualJournalList: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      const {data,error}=await supabaseAdmin().from("financial_accrual_journals")
        .select("id,period,debit_account,credit_account,amount,reason,status,created_by_user_id,approved_by_user_id,created_at,approved_at,reverses_journal_id,void_reason,voided_at,voided_by_user_id")
        .eq("tenant_id",access.tenantId).eq("site_id",input.siteId)
        .eq("period",input.period).order("id",{ascending:false}).limit(201);
      if(error||!data||data.length>200)throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
        message:"تعذر تحميل جميع قيود التسوية، أو تجاوزت القيود حد العرض الآمن."});
      // A reversal may be posted in a later month. Query its status in one
      // tenant/site-scoped lookup, not by the current month's journal rows.
      const sourceIds=data.filter(row=>row.status==="posted" && row.reverses_journal_id===null)
        .map(row=>Number(row.id));
      const reversalBySource=new Map<number,{id:number,status:string,period:string}>();
      if(sourceIds.length){
        const {data:reversals,error:reversalError}=await supabaseAdmin()
          .from("financial_accrual_journals")
          .select("id,period,status,reverses_journal_id")
          .eq("tenant_id",access.tenantId).eq("site_id",input.siteId)
          .in("reverses_journal_id",sourceIds)
          .neq("status","void").limit(201);
        if(reversalError || !reversals || reversals.length>200){
          throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
            message:"تعذر التحقق من قيود العكس المرتبطة، ولم تُعرض حالة جزئية."});
        }
        for(const reversal of reversals){
          if(reversal.reverses_journal_id===null)continue;
          reversalBySource.set(Number(reversal.reverses_journal_id),{
            id:Number(reversal.id),status:String(reversal.status),period:String(reversal.period),
          });
        }
      }
      return data.map(row=>({
        id:Number(row.id),period:String(row.period),
        debitAccount:String(row.debit_account),creditAccount:String(row.credit_account),
        amount:Number(row.amount),reason:String(row.reason),status:String(row.status),
        createdByUserId:Number(row.created_by_user_id),
        approvedByUserId:row.approved_by_user_id===null?null:Number(row.approved_by_user_id),
        reversesJournalId:row.reverses_journal_id===null?null:Number(row.reverses_journal_id),
        reversal:reversalBySource.get(Number(row.id))??null,
        createdAt:String(row.created_at),approvedAt:row.approved_at===null?null:String(row.approved_at),
        voidReason:row.void_reason===null?null:String(row.void_reason),
        voidedAt:row.voided_at===null?null:String(row.voided_at),
        voidedByUserId:row.voided_by_user_id===null?null:Number(row.voided_by_user_id),
      }));
    }),
    accrualJournalCreate: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
      debitAccount:z.enum(["1100","4100","2200","5100","2100","5300","1500","5400","1190","6100"]),
      creditAccount:z.enum(["1100","4100","2200","5100","2100","5300","1500","5400","1190","6100"]),
      amount:z.number().positive().max(100000000000),
      reason:z.string().trim().min(10).max(1000),
      operationKey:z.string().trim().min(8).max(180),
    })).mutation(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageExpenses");
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_accrual_journal_create",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,p_user_id:ctx.user.id,
        p_period:input.period,p_debit_account:input.debitAccount,
        p_credit_account:input.creditAccount,p_amount:input.amount,
        p_reason:input.reason,p_operation_key:input.operationKey,
      });
      if(error||!Number.isSafeInteger(Number(data))||Number(data)<=0)
        throw new TRPCError({code:"BAD_REQUEST",
          message:"تعذر حفظ مسودة قيد التسوية؛ تحقق من الحسابات والمبلغ أو مفتاح العملية."});
      // A retry can return an existing posted journal. Never claim it is a
      // newly-created draft: expose the authoritative persisted status.
      const {data:actual,error:lookupError}=await supabaseAdmin()
        .from("financial_accrual_journals").select("status")
        .eq("tenant_id",access.tenantId).eq("site_id",input.siteId)
        .eq("id",Number(data)).single();
      if(lookupError || !actual || !["draft","posted"].includes(actual.status)){
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"حُفظ القيد لكن تعذر التأكد من حالته؛ أعد فتح سجل القيود قبل المحاولة مجدداً."});
      }
      return {id:Number(data),status:actual.status as "draft"|"posted"};
    }),
    accrualJournalPost: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),journalId:z.number().int().positive(),
    })).mutation(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageExpenses");
      // One database transaction: either both accrual approval and GL posting
      // succeed or neither does. Never split this into two RPC calls.
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_accrual_post_and_gl",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,
        p_user_id:ctx.user.id,p_journal_id:input.journalId,
      });
      if(error||!data)throw new TRPCError({code:"BAD_REQUEST",
        message:"تعذر اعتماد القيد؛ يجب أن يعتمده مستخدم مخوّل مختلف عن منشئه."});
      return data;
    }),
    accrualJournalVoid: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),journalId:z.number().int().positive(),
      reason:z.string().trim().min(10).max(1000),
    })).mutation(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageExpenses");
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_accrual_journal_void",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,
        p_journal_id:input.journalId,p_user_id:ctx.user.id,p_reason:input.reason,
      });
      if(error||!data)throw new TRPCError({code:"BAD_REQUEST",
        message:"تعذر إلغاء المسودة؛ القيد المعتمد يحتاج إلى قيد عكس."});
      return data;
    }),
    accrualJournalReverse: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),journalId:z.number().int().positive(),
      period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
      reason:z.string().trim().min(10).max(1000),
      operationKey:z.string().trim().min(8).max(180),
    })).mutation(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant"],"manageExpenses");
      const {data,error}=await supabaseAdmin().rpc("powerhub_financial_accrual_journal_reverse",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,
        p_journal_id:input.journalId,p_user_id:ctx.user.id,p_period:input.period,
        p_reason:input.reason,p_operation_key:input.operationKey,
      });
      if(error||!Number.isSafeInteger(Number(data))||Number(data)<=0)
        throw new TRPCError({code:"BAD_REQUEST",message:"تعذر إنشاء قيد العكس؛ تحقق من الفترة والمراجعة السابقة."});
      return {id:Number(data),status:"draft" as const};
    }),
    payrollAccrualReview: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      period:z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(
        ctx.user.id,input.siteId,["owner","manager","accountant","viewer"],"viewFinancialReports"
      );
      // Scoped to one branch, one payroll month; no unbounded payroll or expense downloads.
      const {data:runs,error:runError}=await supabaseAdmin().from("payroll_runs")
        .select("id,period,status,total_gross,total_deductions,total_net")
        .eq("tenant_id",access.tenantId).eq("site_id",input.siteId)
        .eq("period",input.period).order("id",{ascending:true}).limit(201);
      if(runError || !runs || runs.length>200){
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر التحقق من كشوف الرواتب للفترة؛ لم يُعرض تقرير جزئي."});
      }
      const refs=runs.map(run=>`PAYROLL-${run.id}`);
      let expenses:Array<{
        id:number;reference_no:string|null;amount:number|string;company_account_id:number|null
      }>=[];
      let movements:Array<{
        id:number;reference_no:string|null;amount:number|string;account_id:number;
        related_expense_id:number|null;transaction_type:string
      }>=[];
      if(refs.length){
        const [expenseResult,movementResult]=await Promise.all([
          supabaseAdmin().from("expenses")
            .select("id,reference_no,amount,company_account_id")
            .eq("tenant_id",access.tenantId).eq("site_id",input.siteId)
            .eq("category","payroll").in("reference_no",refs)
            .order("id",{ascending:true}).limit(201),
          supabaseAdmin().from("account_transactions")
            .select("id,reference_no,amount,account_id,related_expense_id,transaction_type")
            .eq("tenant_id",access.tenantId).eq("site_id",input.siteId)
            .in("reference_no",refs).order("id",{ascending:true}).limit(201),
        ]);
        if(expenseResult.error || movementResult.error ||
          !expenseResult.data || !movementResult.data ||
          expenseResult.data.length>200 || movementResult.data.length>200){
          throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
            message:"تعذر مطابقة المصروفات والحركات النقدية للرواتب؛ لم يُعرض تقرير جزئي."});
        }
        expenses=expenseResult.data;
        movements=movementResult.data;
      }
      try {
        return {
          ...reviewFinancialPayrollMonth(input.period,runs,expenses,movements),
          scopeSiteId:input.siteId,
          asOf:new Date().toISOString(),
          // Only payment references belonging to this month's payroll runs are audited.
          // Other months' payout postings and unrelated orphan rows are outside this review.
          coverageNotice:"linked_monthly_payroll_runs_only" as const,
        };
      } catch(error) {
        if(error instanceof InvalidPayrollReview) {
          console.error("[PowerHub] payroll review failed", {reason:error.message});
          throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
            message:"فشلت مطابقة كشوف الرواتب مع المصروفات؛ لا يمكن عرض ملخص مالي غير موثوق."});
        }
        throw error;
      }
    }),
    cashFlowTrend: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      endDate:z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
    })).query(async ({ctx,input}) => {
      const access=await requireSupabaseSiteRole(
        ctx.user.id,input.siteId,["owner","manager","accountant","viewer"],"viewFinancialReports"
      );
      let periods:ReturnType<typeof financialTrendMonths>;
      try { periods=financialTrendMonths(input.endDate); }
      catch { throw new TRPCError({code:"BAD_REQUEST",message:"تاريخ اتجاه التدفق النقدي غير صالح."}); }
      const results: Array<{month:string;startDate:string;endDate:string;externalCashIn:number;externalCashOut:number;netCashFlow:number;transactionCount:number}> = [];
      // At most two indexed aggregate RPCs concurrently; never fetch individual movements.
      for (let offset=0;offset<periods.length;offset+=2) {
        const chunk=periods.slice(offset,offset+2);
        const rows=await Promise.all(chunk.map(async period=>{
          const {start,endExclusive}=reportDateRange(period.startDate,period.endDate);
          const {data,error}=await supabaseAdmin().rpc("powerhub_financial_period_cash_flow",{
            p_tenant_id:access.tenantId,p_site_id:input.siteId,
            p_period_start:start.toISOString(),p_period_end_exclusive:endExclusive.toISOString(),
          });
          if (error || !data || typeof data!=="object" || Array.isArray(data)) {
            throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
              message:String(error?.message??"").includes("GL_CASHFLOW_FIXTURE_REVIEW_REQUIRED")
                ?"أحد أشهر الاتجاه يحتوي حركات أداء تجريبية غير معتمدة؛ لن نعرض اتجاهًا جزئيًا."
                :"تعذر تحميل أحد أشهر التدفق النقدي؛ لن نعرض اتجاهاً جزئياً."});
          }
          const record=data as Record<string,unknown>;
          const number=(key:string)=>{
            const raw=record[key];
            const value=Number(raw);
            if(raw===null || raw===undefined || raw==="" || !Number.isFinite(value)) {
              throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
                message:"استجابة اتجاه التدفق النقدي غير مكتملة."});
            }
            return value;
          };
          if (number("scopeSiteId")!==input.siteId) {
            throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعارض نطاق الفرع في اتجاه التدفق النقدي."});
          }
          const treatment=record.fixtureTreatment;
          if(record.accountingCertification!=="NOT_CERTIFIED"){
            throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
              message:"حالة الاعتماد المحاسبي لاتجاه النقد غير متوقعة."});
          }
          const fixtureExcluded=number("fixtureExcludedMovements");
          if(!["NO_FIXTURE_IN_SCOPED_PERIOD","EXACT_REVIEWED_COHORT_EXCLUDED"].includes(String(treatment))
              || !Number.isSafeInteger(fixtureExcluded) || fixtureExcluded<0
              || (treatment==="NO_FIXTURE_IN_SCOPED_PERIOD" && fixtureExcluded!==0)
              || (treatment==="EXACT_REVIEWED_COHORT_EXCLUDED" && fixtureExcluded===0)) {
            throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
              message:"تقرير الاتجاه النقدي يفتقر إلى إثبات تصنيف حركات الأداء."});
          }
          const externalCashIn=number("externalCashIn");
          const externalCashOut=number("externalCashOut");
          const netCashFlow=number("netCashFlow");
          const transactionCount=number("transactionCount");
          if(Math.abs(externalCashIn-externalCashOut-netCashFlow)>0.011 || transactionCount<0) {
            throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"فشلت مطابقة حركة التدفق النقدي."});
          }
          return {...period,externalCashIn,externalCashOut,netCashFlow,transactionCount};
        }));
        results.push(...rows);
      }
      return {siteId:input.siteId,scopeNotice:"site_attributed_only" as const,months:results};
    }),
    serviceCycleBillingReview: protectedProcedure.input(z.object({
      siteId:z.number().int().positive(),
      startDate:z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
      endDate:z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
    })).query(async ({ctx,input})=>{
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,
        ["owner","manager","accountant","viewer"],"viewFinancialReports");
      const {start,endExclusive}=reportDateRange(input.startDate,input.endDate);
      if(!Number.isFinite(start.getTime()) || !Number.isFinite(endExclusive.getTime()) ||
        start>=endExclusive || start.toISOString().slice(0,10)!==input.startDate ||
        new Date(endExclusive.getTime()-86_400_000).toISOString().slice(0,10)!==input.endDate){
        throw new TRPCError({code:"BAD_REQUEST",message:"نطاق تاريخ دورة الخدمة غير صالح."});
      }
      // A single, tenant/site-scoped aggregate RPC: no invoice row downloads,
      // arbitrary 5,000-invoice limit, or one-year reporting ceiling.
      const {data,error}=await supabaseAdmin().rpc(
        "powerhub_financial_service_cycle_billing_aggregate",{
          p_tenant_id:access.tenantId,p_site_id:input.siteId,
          p_start_date:input.startDate,p_end_date:input.endDate,
          p_as_of:new Date().toISOString(),
        });
      if(error || !data || typeof data!=="object" || Array.isArray(data)){
        console.error("[PowerHub] service-cycle aggregate RPC failed",{
          code:error?.code??"EMPTY_AGGREGATE",
        });
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"تعذر تجميع فوترة دورة الخدمة داخل قاعدة البيانات؛ تحقق من ترحيلها."});
      }
      const snapshot=data as Record<string,unknown>;
      const amountKeys=[
        "billedGross","billedTax","billedExTax","completedCycleBilledGross",
        "ongoingCycleBilledGross","futureCycleBilledGross",
        "issuedOutsideRangeBilledGross",
      ] as const;
      const countKeys=[
        "issuedInvoiceCount","fullyInsideCount","crossBoundaryCount",
        "completedCount","inProgressCount","futureCount",
        "issuedOutsideRangeCount","missingCycleCount",
      ] as const;
      const checkedMoney=(key:string)=>{
        const raw=snapshot[key];const n=Number(raw);
        if(raw===null || raw===undefined || raw==="" || !Number.isFinite(n) || n<0){
          throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
            message:"إجمالي دورة الخدمة غير مكتمل أو غير صالح؛ لا يمكن عرضه."});
        }
        return n;
      };
      const amounts=Object.fromEntries(amountKeys.map(key=>[key,checkedMoney(key)])) as Record<(typeof amountKeys)[number],number>;
      const counts=Object.fromEntries(countKeys.map(key=>{
        const n=checkedMoney(key);
        if(!Number.isSafeInteger(n))throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"عدد الفواتير غير صالح."});
        return [key,n];
      })) as Record<(typeof countKeys)[number],number>;
      if(Number(snapshot.scopeTenantId)!==access.tenantId ||
        Number(snapshot.scopeSiteId)!==input.siteId ||
        Math.abs(amounts.billedGross-amounts.billedTax-amounts.billedExTax)>0.011 ||
        Math.abs(amounts.completedCycleBilledGross+amounts.ongoingCycleBilledGross+
          amounts.futureCycleBilledGross-amounts.billedGross)>0.011 ||
        counts.fullyInsideCount+counts.crossBoundaryCount!==counts.issuedInvoiceCount ||
        counts.completedCount+counts.inProgressCount+counts.futureCount!==counts.issuedInvoiceCount ||
        snapshot.isRecognizedRevenue!==false || snapshot.isCompleteProfitAndLoss!==false ||
        snapshot.isCycleCoverageComplete!==(counts.missingCycleCount===0) ||
        snapshot.coverage!=="invoices_with_service_cycles_intersecting_range"){
        throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
          message:"فشلت مطابقة نطاق ونتائج تقرير دورة الخدمة؛ لن نعرض مجموعاً غير موثوق."});
      }
      return {
        range:{startDate:input.startDate,endDate:input.endDate},
        asOf:String(snapshot.asOf),
        scopeSiteId:input.siteId,scopeTenantId:access.tenantId,
        ...amounts,...counts,
        isCycleCoverageComplete:counts.missingCycleCount===0,
        isRecognizedRevenue:false as const,
        isCompleteProfitAndLoss:false as const,
        coverage:"invoices_with_service_cycles_intersecting_range" as const,
      };
    }),
    range: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      startDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
      endDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
      paymentMethod: z.string().optional(),
    }).refine((input) => input.startDate <= input.endDate, { message: "يجب أن يكون تاريخ البداية قبل تاريخ النهاية." })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"], "viewFinancialReports");
      const { start, endExclusive } = reportDateRange(input.startDate, input.endDate);
      const [allInvoices, paymentRows, expenseRows, inventoryConsumption] = await Promise.all([
        listSupabaseReportInvoices({ tenantId: access.tenantId, siteIds: [input.siteId], start, endExclusive }),
        listSupabaseReportPayments({ tenantId: access.tenantId, siteIds: [input.siteId], start, endExclusive }),
        listSupabaseReportExpenses({ tenantId: access.tenantId, siteIds: [input.siteId], start, endExclusive }),
        financialReportInventoryConsumptionCosts({ tenantId: access.tenantId, siteIds: [input.siteId], start, endExclusive }),
      ]);
      const invoiceRows = allInvoices.filter((invoice) => isIssuedFinancialInvoiceStatus(invoice.status) && invoice.issueDate >= start && invoice.issueDate < endExclusive);
      const completedPayments = paymentRows.filter(({ payment }) => payment.status === "completed" && payment.paidAt >= start && payment.paidAt < endExclusive && (!input.paymentMethod || input.paymentMethod === "all" || payment.paymentMethod === input.paymentMethod));
      const collectorsIds = Array.from(new Set(completedPayments.flatMap(({ payment }) => payment.collectedByUserId === null ? [] : [payment.collectedByUserId])));
      const [collectorRows, subscriberRows] = await Promise.all([
        collectorsIds.length ? supabaseAdmin().from("users").select("id, name, email").in("id", collectorsIds) : Promise.resolve({ data: [], error: null }),
        listSupabaseReportSubscribers({ tenantId: access.tenantId, siteIds: [input.siteId], subscriberIds: invoiceRows.map((invoice) => invoice.subscriberId) }),
      ]);
      if (collectorRows.error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل أسماء المحصلين من Supabase." });
      const collectorsById = new Map((collectorRows.data ?? []).map((collector) => [Number(collector.id), collector.name || collector.email || "محصل غير محدد"]));
      const subscribersById = new Map(subscriberRows.map((subscriber) => [subscriber.id, subscriber]));
      const invoiced = invoiceRows.reduce((sum, invoice) => sum + invoice.totalAmount, 0);
      const outstanding = invoiceRows.reduce((sum, invoice) => sum + invoice.balanceDue, 0);
      const energyKwh = invoiceRows.reduce((sum, invoice) => sum + invoice.consumptionKwh, 0);
      const collected = completedPayments.reduce((sum, row) => sum + Number(row.payment.invoiceAppliedAmount), 0);
      const grossCollected = completedPayments.reduce((sum, row) => sum + Number(row.payment.grossAmount), 0);
      const subscriberCreditCreated = completedPayments.reduce((sum, row) => sum + Number(row.payment.subscriberCreditAmount), 0);
      const periodExpenses = expenseRows.filter((expense) => expense.occurredAt >= start && expense.occurredAt < endExclusive);
      let serviceCycleCoverage: ReturnType<typeof summarizeInvoiceServiceCycleCoverage>;
      let accrualComponents: ReturnType<typeof summarizeAccrualComponents>;
      try {
        serviceCycleCoverage=summarizeInvoiceServiceCycleCoverage(
          input.startDate,input.endDate,
          invoiceRows.map(invoice=>({
            status:invoice.status,issueDate:invoice.issueDate,
            cycleStartAt:invoice.cycleStartAt,cycleEndAt:invoice.cycleEndAt,
            totalAmount:invoice.totalAmount,
          })),
        );
        accrualComponents = summarizeAccrualComponents(
          allInvoices.map(invoice => ({
            status:invoice.status,totalAmount:invoice.totalAmount,taxAmount:invoice.taxAmount,
          })),
          periodExpenses.map(expense=>({
            category:expense.category,expenseClassification:expense.expenseClassification,amount:expense.amount,
          })),
        );
      } catch(error) {
        if(error instanceof InvalidAccrualComponents) {
          console.error("[PowerHub] invalid accrual bridge components",{reason:error.message});
          throw new TRPCError({code:"INTERNAL_SERVER_ERROR",
            message:"تعذر التحقق من مكونات الإيرادات والمصروفات؛ لن نعرض تقديرات غير موثوقة."});
        }
        throw error;
      }

      const directExpenseTotal = periodExpenses.filter((expense) => expense.expenseClassification !== "non_operating").reduce((sum, expense) => sum + expense.amount, 0);
      const nonOperatingExpenseTotal = periodExpenses.filter((expense) => expense.expenseClassification === "non_operating").reduce((sum, expense) => sum + expense.amount, 0);
      const inventoryConsumptionCost = inventoryConsumption.get(input.siteId) ?? 0;
      const expenseTotal = Math.round((directExpenseTotal + inventoryConsumptionCost) * 100) / 100;
      const collectors = Object.values(completedPayments.reduce<Record<string, { name: string; count: number; amount: number; grossAmount: number; subscriberCreditAmount: number }>>((acc, row) => {
        const key = String(row.payment.collectedByUserId ?? 0);
        const entry = acc[key] ?? { name: collectorsById.get(row.payment.collectedByUserId ?? 0) ?? "محصل غير محدد", count: 0, amount: 0, grossAmount: 0, subscriberCreditAmount: 0 };
        entry.count += 1;
        entry.amount += Number(row.payment.invoiceAppliedAmount);
        entry.grossAmount += Number(row.payment.grossAmount);
        entry.subscriberCreditAmount += Number(row.payment.subscriberCreditAmount);
        acc[key] = entry;
        return acc;
      }, {})).sort((a, b) => b.grossAmount - a.grossAmount);
      const topDebtors = invoiceRows.filter((invoice) => invoice.balanceDue > 0).sort((a, b) => b.balanceDue - a.balanceDue).slice(0, 10).map((invoice) => ({
        subscriber: subscribersById.get(invoice.subscriberId)?.fullName ?? "مشترك",
        subscriberNo: subscribersById.get(invoice.subscriberId)?.subscriberNo ?? "—",
        invoiceNo: invoice.invoiceNo,
        balanceDue: invoice.balanceDue,
        dueDate: invoice.dueDate,
      }));
      const paymentDetails = completedPayments.map(({ payment }) => ({
        paymentNo: payment.paymentNo,
        grossAmount: Number(payment.grossAmount),
        invoiceAppliedAmount: Number(payment.invoiceAppliedAmount),
        subscriberCreditAmount: Number(payment.subscriberCreditAmount),
        paymentMethod: payment.paymentMethod,
        paidAt: payment.paidAt, transferFromAccount: payment.transferFromAccount, transferFromType: payment.transferFromType,
        transferToAccount: payment.transferToAccount, transferToType: payment.transferToType,
      }));
      return {
        range: { startDate: input.startDate, endDate: input.endDate },
        summary: { invoiced, collected, grossCollected, subscriberCreditCreated, outstanding, energyKwh,
          directExpenseTotal, nonOperatingExpenseTotal, inventoryConsumptionCost, expenseTotal,
          allExpenseTotal: expenseTotal + nonOperatingExpenseTotal, operatingProfit: collected - expenseTotal },
        accrualComponents,serviceCycleCoverage,
        collectors, topDebtors, paymentDetails,
      };
    }),
    allBranchesRange: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      startDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
      endDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
    }).refine((input) => input.startDate <= input.endDate, { message: "يجب أن يكون تاريخ البداية قبل تاريخ النهاية." })).query(async ({ ctx, input }) => {
      const { tenantId } = await requireSupabaseAllBranchesRole(ctx.user.id, input.siteId, ["manager", "accountant", "viewer"], "viewFinancialReports");
      await requireTenantMultiBranchEntitlement(tenantId);
      const { start, endExclusive } = reportDateRange(input.startDate, input.endDate);
      const { data: siteRows, error: sitesError } = await supabaseAdmin().from("sites").select("id, name").eq("tenant_id", tenantId).neq("status", "archived");
      if (sitesError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل أفرع المستأجر من Supabase." });
      const branchRows = (siteRows ?? []).map((site) => ({ id: Number(site.id), name: site.name }));
      const branchIds = branchRows.map((branch) => branch.id);
      if (!branchIds.length) return { range: { startDate: input.startDate, endDate: input.endDate }, scope: { branchCount: 0 }, summary: { invoiced: 0, collected: 0, grossCollected: 0, subscriberCreditCreated: 0, outstanding: 0, energyKwh: 0, directExpenseTotal: 0, nonOperatingExpenseTotal: 0, inventoryConsumptionCost: 0, expenseTotal: 0, allExpenseTotal: 0, operatingProfit: 0 }, collectors: [], topDebtors: [], branchSummaries: [], paymentDetails: [] };
      const [allInvoices, paymentRows, expenseRows, inventoryConsumption] = await Promise.all([
        listSupabaseReportInvoices({ tenantId, siteIds: branchIds, start, endExclusive }),
        listSupabaseReportPayments({ tenantId, siteIds: branchIds, start, endExclusive }),
        listSupabaseReportExpenses({ tenantId, siteIds: branchIds, start, endExclusive }),
        financialReportInventoryConsumptionCosts({ tenantId, siteIds: branchIds, start, endExclusive }),
      ]);
      const invoiceRows = allInvoices.filter((invoice) => isIssuedFinancialInvoiceStatus(invoice.status) && invoice.issueDate >= start && invoice.issueDate < endExclusive);
      const completedPayments = paymentRows.filter(({ payment }) => payment.status === "completed" && payment.paidAt >= start && payment.paidAt < endExclusive);
      const subscribers = await listSupabaseReportSubscribers({ tenantId, siteIds: branchIds, subscriberIds: invoiceRows.map((invoice) => invoice.subscriberId) });
      const subscribersById = new Map(subscribers.map((subscriber) => [subscriber.id, subscriber]));
      const branchNameById = new Map(branchRows.map((branch) => [branch.id, branch.name]));
      const branchSummaryById = new Map(branchRows.map((branch) => [branch.id, {
        siteId: branch.id, branchName: branch.name, invoiced: 0, collected: 0, grossCollected: 0,
        subscriberCreditCreated: 0, outstanding: 0, energyKwh: 0, directExpenseTotal: 0, nonOperatingExpenseTotal: 0, inventoryConsumptionCost: 0, expenseTotal: 0, allExpenseTotal: 0, operatingProfit: 0,
      }]));
      invoiceRows.forEach((invoice) => {
        const summary = branchSummaryById.get(invoice.siteId);
        if (!summary) return;
        summary.invoiced += invoice.totalAmount;
        summary.outstanding += invoice.balanceDue;
        summary.energyKwh += invoice.consumptionKwh;
      });
      completedPayments.forEach(({ payment }) => {
        const summary = branchSummaryById.get(payment.siteId);
        if (summary) {
          summary.collected += Number(payment.invoiceAppliedAmount);
          summary.grossCollected += Number(payment.grossAmount);
          summary.subscriberCreditCreated += Number(payment.subscriberCreditAmount);
        }
      });
      expenseRows.filter((expense) => expense.occurredAt >= start && expense.occurredAt < endExclusive).forEach((expense) => {
        const summary = branchSummaryById.get(expense.siteId);
        if (summary) {
          if (expense.expenseClassification === "non_operating") summary.nonOperatingExpenseTotal += expense.amount;
          else summary.directExpenseTotal += expense.amount;
        }
      });
      const branchSummaries = Array.from(branchSummaryById.values()).map((summary) => {
        const inventoryConsumptionCost = inventoryConsumption.get(summary.siteId) ?? 0;
        const expenseTotal = Math.round((summary.directExpenseTotal + inventoryConsumptionCost) * 100) / 100;
        return { ...summary, inventoryConsumptionCost, expenseTotal,
          allExpenseTotal: expenseTotal + summary.nonOperatingExpenseTotal,
          operatingProfit: summary.collected - expenseTotal };
      });
      const summary = branchSummaries.reduce((total, branch) => ({
        invoiced: total.invoiced + branch.invoiced, collected: total.collected + branch.collected,
        grossCollected: total.grossCollected + branch.grossCollected,
        subscriberCreditCreated: total.subscriberCreditCreated + branch.subscriberCreditCreated,
        outstanding: total.outstanding + branch.outstanding, energyKwh: total.energyKwh + branch.energyKwh,
        directExpenseTotal: total.directExpenseTotal + branch.directExpenseTotal,
        nonOperatingExpenseTotal: total.nonOperatingExpenseTotal + branch.nonOperatingExpenseTotal,
        allExpenseTotal: total.allExpenseTotal + branch.allExpenseTotal,
        inventoryConsumptionCost: total.inventoryConsumptionCost + branch.inventoryConsumptionCost,
        expenseTotal: total.expenseTotal + branch.expenseTotal, operatingProfit: total.operatingProfit + branch.operatingProfit,
      }), { invoiced: 0, collected: 0, grossCollected: 0, subscriberCreditCreated: 0, outstanding: 0, energyKwh: 0,
        directExpenseTotal: 0, nonOperatingExpenseTotal: 0, inventoryConsumptionCost: 0, expenseTotal: 0, allExpenseTotal: 0, operatingProfit: 0 });
      const collectors = Object.values(completedPayments.reduce<Record<string, { name: string; count: number; amount: number; grossAmount: number; subscriberCreditAmount: number }>>((acc, row) => {
        const key = String(row.payment.collectedByUserId ?? 0);
        const entry = acc[key] ?? { name: "محصل غير محدد", count: 0, amount: 0, grossAmount: 0, subscriberCreditAmount: 0 };
        entry.count += 1;
        entry.amount += Number(row.payment.invoiceAppliedAmount);
        entry.grossAmount += Number(row.payment.grossAmount);
        entry.subscriberCreditAmount += Number(row.payment.subscriberCreditAmount);
        acc[key] = entry;
        return acc;
      }, {})).sort((a, b) => b.grossAmount - a.grossAmount);
      const topDebtors = invoiceRows.filter((invoice) => invoice.balanceDue > 0).sort((a, b) => b.balanceDue - a.balanceDue).slice(0, 10).map((invoice) => ({
        branchName: branchNameById.get(invoice.siteId) ?? "فرع غير محدد",
        subscriber: subscribersById.get(invoice.subscriberId)?.fullName ?? "مشترك",
        subscriberNo: subscribersById.get(invoice.subscriberId)?.subscriberNo ?? "—",
        invoiceNo: invoice.invoiceNo, balanceDue: invoice.balanceDue, dueDate: invoice.dueDate,
      }));
      const paymentDetails = completedPayments.map(({ payment }) => ({
        siteId: payment.siteId, paymentNo: payment.paymentNo,
        grossAmount: Number(payment.grossAmount),
        invoiceAppliedAmount: Number(payment.invoiceAppliedAmount),
        subscriberCreditAmount: Number(payment.subscriberCreditAmount),
        paymentMethod: payment.paymentMethod, paidAt: payment.paidAt,
        transferFromAccount: payment.transferFromAccount, transferFromType: payment.transferFromType,
        transferToAccount: payment.transferToAccount, transferToType: payment.transferToType,
      }));
      return { range: { startDate: input.startDate, endDate: input.endDate }, scope: { branchCount: branchIds.length }, summary, collectors, topDebtors, branchSummaries, paymentDetails };
    }),
    monthly: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), billingPeriod: z.string().regex(/^\d{4}-\d{2}$/) })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"]);
      const start = new Date(`${input.billingPeriod}-01T00:00:00.000Z`);
      if (Number.isNaN(start.getTime()) || start.toISOString().slice(0, 7) !== input.billingPeriod) throw new TRPCError({ code: "BAD_REQUEST", message: "فترة التقرير الشهري غير صالحة." });
      const endExclusive = new Date(Date.UTC(start.getUTCFullYear(), start.getUTCMonth() + 1, 1));
      const [allInvoices, periodPayments, periodExpenses] = await Promise.all([
        listSupabaseReportInvoices({ tenantId: access.tenantId, siteIds: [input.siteId], billingPeriod: input.billingPeriod }),
        listSupabaseReportPayments({ tenantId: access.tenantId, siteIds: [input.siteId], start, endExclusive }),
        listSupabaseReportExpenses({ tenantId: access.tenantId, siteIds: [input.siteId], start, endExclusive }),
      ]);
      const invoiceRows = allInvoices.filter((invoice) => invoice.billingPeriod === input.billingPeriod && invoice.status !== "cancelled");
      const collectorIds = Array.from(new Set(periodPayments.flatMap(({ payment }) => payment.collectedByUserId === null ? [] : [payment.collectedByUserId])));
      const [collectorRows, subscriberRows] = await Promise.all([
        collectorIds.length ? supabaseAdmin().from("users").select("id, name, email").in("id", collectorIds) : Promise.resolve({ data: [], error: null }),
        listSupabaseReportSubscribers({ tenantId: access.tenantId, siteIds: [input.siteId], subscriberIds: invoiceRows.map((invoice) => invoice.subscriberId) }),
      ]);
      if (collectorRows.error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل أسماء المحصلين من Supabase." });
      const collectorsById = new Map((collectorRows.data ?? []).map((collector) => [Number(collector.id), collector.name || collector.email || "محصل غير محدد"]));
      const subscribersById = new Map(subscriberRows.map((subscriber) => [subscriber.id, subscriber]));
      const invoiced = invoiceRows.reduce((sum, invoice) => sum + invoice.totalAmount, 0);
      const outstanding = invoiceRows.reduce((sum, invoice) => sum + invoice.balanceDue, 0);
      const energyKwh = invoiceRows.reduce((sum, invoice) => sum + invoice.consumptionKwh, 0);
      const completedPayments = periodPayments.filter((row) => row.payment.status === "completed");
      const collected = completedPayments.reduce((sum, row) => sum + Number(row.payment.invoiceAppliedAmount), 0);
      const grossCollected = completedPayments.reduce((sum, row) => sum + Number(row.payment.grossAmount), 0);
      const subscriberCreditCreated = completedPayments.reduce((sum, row) => sum + Number(row.payment.subscriberCreditAmount), 0);
      const expenseTotal = periodExpenses.reduce((sum, row) => sum + row.amount, 0);
      const collectors = Object.values(completedPayments.reduce<Record<string, { name: string; count: number; amount: number; grossAmount: number; subscriberCreditAmount: number }>>((acc, row) => {
        const key = String(row.payment.collectedByUserId ?? 0);
        const entry = acc[key] ?? { name: collectorsById.get(row.payment.collectedByUserId ?? 0) ?? "محصل غير محدد", count: 0, amount: 0, grossAmount: 0, subscriberCreditAmount: 0 };
        entry.count += 1;
        entry.amount += Number(row.payment.invoiceAppliedAmount);
        entry.grossAmount += Number(row.payment.grossAmount);
        entry.subscriberCreditAmount += Number(row.payment.subscriberCreditAmount);
        acc[key] = entry;
        return acc;
      }, {})).sort((a, b) => b.grossAmount - a.grossAmount);
      const topDebtors = invoiceRows.filter((invoice) => invoice.balanceDue > 0).sort((a, b) => b.balanceDue - a.balanceDue).slice(0, 10).map((invoice) => ({
        subscriber: subscribersById.get(invoice.subscriberId)?.fullName ?? "مشترك",
        subscriberNo: subscribersById.get(invoice.subscriberId)?.subscriberNo ?? "—",
        invoiceNo: invoice.invoiceNo, balanceDue: invoice.balanceDue, dueDate: invoice.dueDate,
      }));
      return { summary: { invoiced, collected, grossCollected, subscriberCreditCreated, outstanding, energyKwh, expenseTotal, operatingProfit: collected - expenseTotal }, collectors, topDebtors };
    }),
  }),

  reportBranding: router({
    get: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await resolveSupabaseSiteAccess(ctx.user.id, input.siteId);
      const { data: profile, error } = await supabaseAdmin().from("tenant_owner_profiles")
        .select("company_name, report_logo_key")
        .eq("tenant_id", access.tenantId)
        .maybeSingle();
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل هوية التقارير من Supabase." });
      const logoUrl = profile?.report_logo_key ? (await storageGet(profile.report_logo_key)).url : null;
      return { companyName: profile?.company_name ?? null, reportLogoKey: profile?.report_logo_key ?? null, logoUrl };
    }),
    update: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      companyName: z.string().trim().min(2).max(180).optional(),
      logoData: z.string().min(20).max(4_500_000).optional(),
      logoMime: z.enum(["image/png", "image/jpeg", "image/webp"]).optional(),
    }).refine((input) => Boolean(input.companyName || (input.logoData && input.logoMime)), { message: "أدخل اسم الشركة أو اختر شعاراً صالحاً للتحديث." }).refine((input) => !input.logoData || Boolean(input.logoMime), { message: "تعذر التعرف إلى نوع ملف الشعار." })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      let reportLogoKey: string | undefined;
      if (input.logoData && input.logoMime) {
        const bytes = Buffer.from(input.logoData, "base64");
        if (!bytes.length || bytes.length > 3 * 1024 * 1024) throw new TRPCError({ code: "BAD_REQUEST", message: "يجب ألا يتجاوز حجم شعار التقرير 3 ميغابايت." });
        const extension = input.logoMime === "image/png" ? "png" : input.logoMime === "image/jpeg" ? "jpg" : "webp";
        const uploaded = await storagePut(`tenant-report-branding/${access.tenantId}/logo-${Date.now()}.${extension}`, bytes, input.logoMime);
        reportLogoKey = uploaded.key;
      }
      const { data, error } = await supabaseAdmin().rpc("powerhub_update_report_branding", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_company_name: input.companyName ?? null, p_report_logo_key: reportLogoKey ?? null,
      });
      const profile = (data as Array<{ company_name: string | null; report_logo_key: string | null }> | null)?.[0];
      if (!error && profile) {
        const logoUrl = profile.report_logo_key ? (await storageGet(profile.report_logo_key)).url : null;
        return { companyName: profile.company_name, reportLogoKey: profile.report_logo_key, logoUrl };
      }
      if (reportLogoKey) await storageRemove(reportLogoKey).catch(() => undefined);
      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (errorText.includes("SITE_OUT_OF_SCOPE")) throw new TRPCError({ code: "FORBIDDEN", message: "الفرع غير تابع لمساحة الشركة." });
      if (errorText.includes("OWNER_PROFILE_NOT_FOUND")) throw new TRPCError({ code: "NOT_FOUND", message: "ملف مالك المولد غير موجود." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر حفظ هوية التقارير في Supabase." });
    }),
  }),

  notifications: router({
    list: protectedProcedure.input(siteScoped.extend({ eventType: z.enum(["invoice_issued", "payment_reminder", "payment_received", "service_alert", "subscriber_reference"]).optional(), channel: z.enum(["sms", "whatsapp"]).optional(), statuses: z.array(z.enum(["pending", "processing", "submitted", "delivered", "read", "failed", "needs_review"])).max(7).optional(), invoiceIds: z.array(z.number().int().positive()).max(200).optional() })).query(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"]);
      if (input.invoiceIds && input.invoiceIds.length === 0) return [];
      let notificationQuery = supabaseAdmin().from("notification_messages").select("id, tenant_id, invoice_id, subscriber_id, channel, event_type, recipient, status, provider_message_id, payload, attempts, last_error, scheduled_at, created_at, updated_at")
        .eq("tenant_id", scope.tenantId).order("created_at", { ascending: false }).limit(500);
      if (input.eventType) notificationQuery = notificationQuery.eq("event_type", input.eventType);
      if (input.invoiceIds) notificationQuery = notificationQuery.in("invoice_id", input.invoiceIds);
      if (input.channel) notificationQuery = notificationQuery.eq("channel", input.channel);
      if (input.statuses?.length) notificationQuery = notificationQuery.in("status", input.statuses);
      const { data: notificationRows, error: notificationsError } = await notificationQuery;
      if (notificationsError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل سجل الإشعارات من Supabase." });
      const subscriberIds = Array.from(new Set((notificationRows ?? []).map((row) => Number(row.subscriber_id)).filter(Number.isInteger)));
      const { data: subscriberRows, error: subscribersError } = subscriberIds.length
        ? await supabaseAdmin().from("subscribers").select("id, tenant_id, site_id, full_name, subscriber_no, phone").eq("tenant_id", scope.tenantId).eq("site_id", input.siteId).in("id", subscriberIds)
        : { data: [], error: null };
      if (subscribersError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل مشتركين سجل الإشعارات من Supabase." });
      const subscribersById = new Map((subscriberRows ?? []).map((row) => [Number(row.id), { id: Number(row.id), tenantId: Number(row.tenant_id), siteId: Number(row.site_id), fullName: row.full_name, subscriberNo: row.subscriber_no, phone: row.phone }]));
      const invoiceIds = Array.from(new Set((notificationRows ?? []).flatMap((row) => row.invoice_id === null ? [] : [Number(row.invoice_id)]).filter(Number.isInteger)));
      const { data: invoiceRows, error: invoicesError } = invoiceIds.length
        ? await supabaseAdmin().from("invoices").select("id, invoice_no, site_id").eq("site_id", input.siteId).in("id", invoiceIds)
        : { data: [], error: null };
      if (invoicesError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل فواتير سجل الإشعارات من Supabase." });
      const invoiceNoById = new Map((invoiceRows ?? []).map((row) => [Number(row.id), row.invoice_no]));
      return (notificationRows ?? []).flatMap((row) => {
        const subscriber = subscribersById.get(Number(row.subscriber_id));
        if (!subscriber) return [];
        return [{ notification: { id: Number(row.id), tenantId: Number(row.tenant_id), invoiceId: row.invoice_id === null ? null : Number(row.invoice_id), subscriberId: Number(row.subscriber_id), channel: row.channel, eventType: row.event_type, recipient: row.recipient, status: row.status, providerMessageId: row.provider_message_id, payload: row.payload, attempts: row.attempts, lastError: row.last_error, scheduledAt: row.scheduled_at ? new Date(row.scheduled_at) : null, createdAt: new Date(row.created_at), updatedAt: new Date(row.updated_at) }, subscriber, invoiceNo: row.invoice_id === null ? null : invoiceNoById.get(Number(row.invoice_id)) ?? null }];
      });
    }),
    countDueInvoiceNotifications: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "manageMessaging");
      const now = new Date().toISOString();
      const { count, error } = await supabaseAdmin().from("notification_messages")
        .select("id, subscribers!inner(site_id)", { count: "exact", head: true })
        .eq("tenant_id", scope.tenantId)
        .eq("subscribers.site_id", input.siteId)
        .eq("channel", "sms")
        .eq("event_type", "invoice_issued")
        .eq("status", "pending")
        .or(`scheduled_at.is.null,scheduled_at.lte.${now}`);
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر حساب رسائل الفواتير المستحقة للإرسال." });
      return { count: count ?? 0 };
    }),
    listFailedSms: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "manageMessaging");
      let query = supabaseAdmin().from("notification_messages")
        .select("id, tenant_id, invoice_id, subscriber_id, channel, event_type, recipient, status, provider_message_id, payload, attempts, last_error, created_at, updated_at, subscribers!inner(site_id)")
        .eq("tenant_id", scope.tenantId)
        .eq("subscribers.site_id", input.siteId)
        .eq("channel", "sms")
        .in("status", ["failed", "needs_review"])
        .order("created_at", { ascending: false })
        .limit(500);
      const { data, error } = await query;
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل رسائل SMS الفاشلة من Supabase." });
      const subscriberIds = Array.from(new Set((data ?? []).map((row) => Number(row.subscriber_id)).filter(Number.isInteger)));
      const invoiceIds = Array.from(new Set((data ?? []).map((row) => row.invoice_id === null ? null : Number(row.invoice_id)).filter((id): id is number => Number.isInteger(id))));
      const [subscribersResult, invoicesResult] = await Promise.all([
        subscriberIds.length ? supabaseAdmin().from("subscribers").select("id, full_name, subscriber_no, phone").eq("tenant_id", scope.tenantId).eq("site_id", input.siteId).in("id", subscriberIds) : Promise.resolve({ data: [], error: null }),
        invoiceIds.length ? supabaseAdmin().from("invoices").select("id, invoice_no").eq("tenant_id", scope.tenantId).eq("site_id", input.siteId).in("id", invoiceIds) : Promise.resolve({ data: [], error: null }),
      ]);
      if (subscribersResult.error || invoicesResult.error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل تفاصيل الرسائل الفاشلة." });
      const subscriberById = new Map((subscribersResult.data ?? []).map((row) => [Number(row.id), row]));
      const invoiceById = new Map((invoicesResult.data ?? []).map((row) => [Number(row.id), row]));
      return (data ?? []).flatMap((row) => {
        const subscriber = subscriberById.get(Number(row.subscriber_id));
        if (!subscriber) return [];
        const invoice = row.invoice_id === null ? null : invoiceById.get(Number(row.invoice_id));
        const payload = row.payload && typeof row.payload === "object" && !Array.isArray(row.payload) ? row.payload as Record<string, unknown> : {};
        const queuedBy = typeof payload.queuedBy === "string" ? payload.queuedBy : null;
        const source = queuedBy === "invoice_issue" ? "automatic" : "manual";
        return [{
          notification: {
            id: Number(row.id), eventType: row.event_type, status: row.status, recipient: row.recipient,
            attempts: Number(row.attempts), lastError: row.last_error, providerMessageId: row.provider_message_id,
            createdAt: new Date(row.created_at), updatedAt: new Date(row.updated_at),
          },
          source, subscriber: { id: Number(subscriber.id), name: subscriber.full_name, subscriberNo: subscriber.subscriber_no, phone: subscriber.phone },
          invoice: invoice ? { id: Number(invoice.id), invoiceNo: invoice.invoice_no } : null,
        }];
      });
    }),
    retryFailedSmsBatch: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), notificationIds: z.array(z.number().int().positive()).min(1).max(100) })).mutation(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "manageMessaging");
      const ids = Array.from(new Set(input.notificationIds));
      const { data: rows, error } = await supabaseAdmin().from("notification_messages")
        .select("id, subscriber_id, status, channel").eq("tenant_id", scope.tenantId).in("id", ids);
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل الرسائل المحددة لإعادة الإرسال." });
      const eligible = new Map((rows ?? []).filter((row) => row.channel === "sms" && row.status === "failed").map((row) => [Number(row.id), Number(row.subscriber_id)]));
      const subscriberIds = Array.from(new Set(Array.from(eligible.values())));
      const { data: subscribers, error: subscribersError } = subscriberIds.length
        ? await supabaseAdmin().from("subscribers").select("id").eq("tenant_id", scope.tenantId).eq("site_id", input.siteId).in("id", subscriberIds)
        : { data: [], error: null };
      if (subscribersError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من نطاق الرسائل المحددة." });
      const scopedSubscribers = new Set((subscribers ?? []).map((row) => Number(row.id)));
      const results: Array<{ notificationId: number; status: "submitted" | "failed" | "skipped" | "needs_review"; error?: string; reviewPersistenceState?: "persisted" | "not_persisted" | "unknown" }> = [];
      for (const id of ids) {
        const subscriberId = eligible.get(id);
        if (!subscriberId || !scopedSubscribers.has(subscriberId)) {
          results.push({ notificationId: id, status: "skipped", error: "الرسالة ليست فاشلة أو خارج نطاق الفرع." });
          continue;
        }
        try {
          const result = await processNotificationById(id, ctx.user.id);
          results.push({ notificationId: id, status: result.status, error: result.error, reviewPersistenceState: result.reviewPersistenceState });
        } catch (error) {
          results.push({ notificationId: id, status: "failed", error: error instanceof Error ? error.message : "تعذر إعادة الإرسال." });
        }
      }
      await writeSupabaseAudit({
        userId: ctx.user.id, tenantId: scope.tenantId, siteId: input.siteId,
        entityType: "notification_batch", entityId: ids.join(","),
        action: "retry_failed_sms_batch",
        metadata: { requested: ids.length, eligible: eligible.size, submitted: results.filter((r) => r.status === "submitted").length, failed: results.filter((r) => r.status === "failed").length, skipped: results.filter((r) => r.status === "skipped").length, needsReview: results.filter((r) => r.status === "needs_review").length, reviewPersistenceFailed: countUnconfirmedNeedsReviewPersistence(results) },
      });
      return { requested: ids.length, submitted: results.filter((r) => r.status === "submitted").length, failed: results.filter((r) => r.status === "failed").length, skipped: results.filter((r) => r.status === "skipped").length, needsReview: results.filter((r) => r.status === "needs_review").length, reviewPersistenceFailed: countUnconfirmedNeedsReviewPersistence(results), results };
    }),
    resolveSmsNeedsReview: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), notificationId: z.number().int().positive(), resolution: z.enum(["submitted","failed"]), reason: z.string().max(2000).optional() })).mutation(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "manageMessaging");
      const { data: rows, error } = await supabaseAdmin().from("notification_messages")
        .select("id, subscriber_id, status, channel")
        .eq("tenant_id", scope.tenantId).eq("id", input.notificationId).limit(1);
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل الرسالة للمراجعة." });
      const row = rows?.[0];
      if (!row || row.channel !== "sms" || row.status !== "needs_review") {
        throw new TRPCError({ code: "PRECONDITION_FAILED", message: "الرسالة ليست بانتظار المراجعة." });
      }
      const { data: subscribers, error: subscriberError } = await supabaseAdmin().from("subscribers")
        .select("id").eq("tenant_id", scope.tenantId).eq("site_id", input.siteId).eq("id", Number(row.subscriber_id)).limit(1);
      if (subscriberError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من نطاق الرسالة." });
      if (!subscribers?.length) throw new TRPCError({ code: "NOT_FOUND", message: "الرسالة خارج نطاق الفرع." });
      const { data, error: rpcError } = await supabaseAdmin().rpc("powerhub_resolve_sms_needs_review", {
        p_user_id: ctx.user.id,
        p_notification_id: input.notificationId,
        p_resolution: input.resolution,
        p_reason: input.reason ?? null,
      });
      if (rpcError) throw new TRPCError({ code: "PRECONDITION_FAILED", message: rpcError.message.includes("MESSAGING_PERMISSION_REQUIRED") ? "لا تملك صلاحية مراجعة رسائل SMS." : "تعذر تثبيت نتيجة مراجعة الرسالة." });
      return data?.[0] ?? { notification_id: input.notificationId, status: input.resolution };
    }),
    listBulkInvoiceSends: protectedProcedure.input(bulkInvoiceSendLogInput).query(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "manageMessaging");
      const start = input.from ? new Date(`${input.from}T00:00:00.000Z`) : undefined;
      const endExclusive = input.to ? new Date(`${input.to}T00:00:00.000Z`) : undefined;
      if (endExclusive) endExclusive.setUTCDate(endExclusive.getUTCDate() + 1);
      let auditQuery = supabaseAdmin().from("audit_logs").select("id, action, metadata, user_id, created_at")
        .eq("tenant_id", scope.tenantId).eq("site_id", input.siteId).eq("entity_type", "notification_batch")
        .in("action", [...bulkInvoiceSendAuditActions]).order("created_at", { ascending: false }).limit(20);
      if (start) auditQuery = auditQuery.gte("created_at", start.toISOString());
      if (endExclusive) auditQuery = auditQuery.lt("created_at", endExclusive.toISOString());
      const { data: auditRows, error: auditError } = await auditQuery;
      if (auditError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل سجل الإرسال الجماعي من Supabase." });
      const executorIds = Array.from(new Set((auditRows ?? []).flatMap((row) => row.user_id === null ? [] : [Number(row.user_id)])));
      const { data: usersRows, error: usersError } = executorIds.length
        ? await supabaseAdmin().from("users").select("id, name, email").in("id", executorIds)
        : { data: [], error: null };
      if (usersError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل منفذي عمليات الإرسال من Supabase." });
      const usersById = new Map((usersRows ?? []).map((row) => [Number(row.id), row]));
      return (auditRows ?? []).map((row) => {
        const executor = row.user_id === null ? null : usersById.get(Number(row.user_id));
        return { id: Number(row.id), action: row.action, createdAt: new Date(row.created_at), metadata: row.metadata, executorId: row.user_id === null ? null : Number(row.user_id), executorName: executor?.name ?? null, executorEmail: executor?.email ?? null };
      });
    }),
    bulkInvoiceSendDetails: protectedProcedure.input(bulkInvoiceSendDetailsInput).query(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "manageMessaging");
      const admin = supabaseAdmin();
      const { data: operationRow, error: operationError } = await admin.from("audit_logs").select("id, action, entity_id, metadata, created_at")
        .eq("id", input.auditLogId).eq("tenant_id", scope.tenantId).eq("site_id", input.siteId).eq("entity_type", "notification_batch")
        .in("action", [...bulkInvoiceSendAuditActions]).maybeSingle();
      if (operationError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل عملية الإرسال الجماعي من Supabase." });
      const operation = operationRow ? { id: Number(operationRow.id), action: operationRow.action, entityId: operationRow.entity_id, metadata: operationRow.metadata, createdAt: new Date(operationRow.created_at) } : null;
      if (!operation) throw new TRPCError({ code: "NOT_FOUND", message: "عملية الإرسال الجماعي لا تتبع للفرع المحدد." });
      const metadata = operation.metadata && typeof operation.metadata === "object" && !Array.isArray(operation.metadata) ? operation.metadata as Record<string, unknown> : {};
      const notificationIds = Array.isArray(metadata.notificationIds) ? metadata.notificationIds.filter((value): value is number => typeof value === "number" && Number.isInteger(value) && value > 0) : operation.action === "send_deferred_invoice_notifications" ? operation.entityId.split(",").map(Number).filter((value: number) => Number.isInteger(value) && value > 0) : [];
      const invoiceIds = notificationIds.length ? [] : operation.entityId.split(",").map(Number).filter((value: number) => Number.isInteger(value) && value > 0);
      if (!notificationIds.length && !invoiceIds.length) return { operation, items: [] as Array<never> };
      let notificationQuery = admin.from("notification_messages").select("id, tenant_id, invoice_id, subscriber_id, channel, status, last_error, recipient")
        .eq("tenant_id", scope.tenantId);
      notificationQuery = notificationIds.length ? notificationQuery.in("id", notificationIds) : notificationQuery.in("invoice_id", invoiceIds);
      const { data: notificationRows, error: notificationsError } = await notificationQuery;
      if (notificationsError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل إشعارات عملية الإرسال من Supabase." });
      const detailInvoiceIds = Array.from(new Set((notificationRows ?? []).flatMap((row) => row.invoice_id === null ? [] : [Number(row.invoice_id)])));
      const { data: invoiceRows, error: invoicesError } = detailInvoiceIds.length
        ? await admin.from("invoices").select("id, site_id, invoice_no, total_amount").eq("site_id", input.siteId).in("id", detailInvoiceIds)
        : { data: [], error: null };
      if (invoicesError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل فواتير عملية الإرسال من Supabase." });
      const invoicesById = new Map((invoiceRows ?? []).map((row) => [Number(row.id), row]));
      const subscriberIds = Array.from(new Set((notificationRows ?? []).map((row) => Number(row.subscriber_id)).filter(Number.isInteger)));
      const { data: subscriberRows, error: subscribersError } = subscriberIds.length
        ? await admin.from("subscribers").select("id, tenant_id, site_id, full_name").eq("tenant_id", scope.tenantId).eq("site_id", input.siteId).in("id", subscriberIds)
        : { data: [], error: null };
      if (subscribersError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل مشتركي عملية الإرسال من Supabase." });
      const subscribersById = new Map((subscriberRows ?? []).map((row) => [Number(row.id), row]));
      const items = (notificationRows ?? []).flatMap((row) => {
        const invoice = row.invoice_id === null ? null : invoicesById.get(Number(row.invoice_id));
        const subscriber = subscribersById.get(Number(row.subscriber_id));
        if (!invoice || !subscriber) return [];
        return [{ notificationId: Number(row.id), status: row.status, channel: row.channel, lastError: row.last_error, recipient: row.recipient, invoiceId: Number(invoice.id), invoiceNo: invoice.invoice_no, totalAmount: String(invoice.total_amount), subscriberName: subscriber.full_name }];
      });
      return { operation, items };
    }),
    sendPendingSms: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), invoiceIds: z.array(z.number().int().positive()).min(1).max(50).optional(), includeFailed: z.boolean().default(false) })).mutation(({ ctx, input }) =>
      sendPendingInvoiceSmsRuntime(ctx.user.id, input)
    ),
    retry: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), notificationId: z.number().int().positive() })).mutation(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "manageMessaging");
      const row = await supabaseAdmin().from("notification_messages").select("id, status, subscriber_id").eq("id", input.notificationId).eq("tenant_id", scope.tenantId).maybeSingle();
      if (row.error || !row.data) throw new TRPCError({ code: "NOT_FOUND", message: "الرسالة لا تتبع للفرع المحدد." });
      const subscriber = await supabaseAdmin().from("subscribers").select("id").eq("id", Number(row.data.subscriber_id)).eq("tenant_id", scope.tenantId).eq("site_id", input.siteId).maybeSingle();
      if (subscriber.error || !subscriber.data) throw new TRPCError({ code: "NOT_FOUND", message: "الرسالة لا تتبع للفرع المحدد." });
      if (row.data.status !== "failed") throw new TRPCError({ code: "PRECONDITION_FAILED", message: "لا يمكن إعادة إرسال رسالة لم تفشل." });
      return processNotificationById(Number(row.data.id), ctx.user.id);
    }),
    retryFailedInvoiceNotification: protectedProcedure.input(retryFailedInvoiceNotificationInput).mutation(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "manageMessaging");
      const row = await supabaseAdmin().from("notification_messages").select("id, status, event_type, subscriber_id").eq("id", input.notificationId).eq("tenant_id", scope.tenantId).maybeSingle();
      if (row.error || !row.data) throw new TRPCError({ code: "NOT_FOUND", message: "رسالة الفاتورة غير موجودة ضمن الفرع المحدد." });
      if (row.data.event_type !== "invoice_issued") throw new TRPCError({ code: "BAD_REQUEST", message: "هذه ليست رسالة فاتورة." });
      const subscriber = await supabaseAdmin().from("subscribers").select("id").eq("id", Number(row.data.subscriber_id)).eq("tenant_id", scope.tenantId).eq("site_id", input.siteId).maybeSingle();
      if (subscriber.error || !subscriber.data) throw new TRPCError({ code: "NOT_FOUND", message: "رسالة الفاتورة لا تتبع للفرع المحدد." });
      if (row.data.status !== "failed") throw new TRPCError({ code: "PRECONDITION_FAILED", message: "لا يمكن إعادة إرسال رسالة فاتورة لم تفشل." });
      return processNotificationById(Number(row.data.id), ctx.user.id);
    }),
    retryFailedInvoiceNotifications: protectedProcedure.input(retryFailedInvoiceNotificationsInput).mutation(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "manageMessaging");
      const ids = Array.from(new Set(input.notificationIds));
      const { data: rows, error } = await supabaseAdmin().from("notification_messages").select("id, status, event_type, subscriber_id, channel").eq("tenant_id", scope.tenantId).in("id", ids);
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل الرسائل لإعادة الإرسال." });
      const validIds = new Set((rows ?? []).filter((row) => row.channel === "sms" && row.event_type === "invoice_issued" && row.status === "failed").map((row) => Number(row.id)));
      const subscriberIds = Array.from(new Set((rows ?? []).map((row) => Number(row.subscriber_id)).filter(Number.isInteger)));
      const { data: subscribers } = subscriberIds.length ? await supabaseAdmin().from("subscribers").select("id").eq("tenant_id", scope.tenantId).eq("site_id", input.siteId).in("id", subscriberIds) : { data: [] };
      const scopedSubscribers = new Set((subscribers ?? []).map((row) => Number(row.id)));
      const eligibleIds = ids.filter((id) => validIds.has(id) && scopedSubscribers.has(Number((rows ?? []).find((row) => Number(row.id) === id)?.subscriber_id)));
      const result = await processScopedFailedInvoiceSmsRetries(eligibleIds, ctx.user.id);
      return { requested: ids.length, eligible: eligibleIds.length, ...result };
    }),
    retryPaymentReceipt: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), notificationId: z.number().int().positive() })).mutation(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "manageMessaging");
      const { data: row, error } = await supabaseAdmin().from("notification_messages").select("id, status, event_type, subscriber_id").eq("id", input.notificationId).eq("tenant_id", scope.tenantId).maybeSingle();
      if (error || !row) throw new TRPCError({ code: "NOT_FOUND", message: "إشعار إيصال الدفع غير موجود." });
      if (row.event_type !== "payment_received") throw new TRPCError({ code: "BAD_REQUEST", message: "الإشعار المحدد ليس إيصال دفع." });
      const { data: subscriber } = await supabaseAdmin().from("subscribers").select("id").eq("id", Number(row.subscriber_id)).eq("tenant_id", scope.tenantId).eq("site_id", input.siteId).maybeSingle();
      if (!subscriber) throw new TRPCError({ code: "NOT_FOUND", message: "إشعار إيصال الدفع لا يتبع للفرع المحدد." });
      if (row.status !== "failed") throw new TRPCError({ code: "PRECONDITION_FAILED", message: "لا يمكن إعادة إرسال إيصال لم يفشل." });
      return processNotificationById(Number(row.id), ctx.user.id);
    }),
    sendDeferredInvoices: protectedProcedure.input(sendDeferredInvoiceNotificationsInput).mutation(({ ctx, input }) =>
      sendPendingInvoiceSmsRuntime(ctx.user.id, { siteId: input.siteId, invoiceIds: input.invoiceIds, includeFailed: false, dueOnly: true })
    ),
    sendBulkInvoiceSms: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), invoiceIds: z.array(z.number().int().positive()).min(1).max(5000) })).mutation(({ ctx, input }) =>
      sendPendingInvoiceSmsRuntime(ctx.user.id, { siteId: input.siteId, invoiceIds: input.invoiceIds, includeFailed: false, dueOnly: true })
    ),
    sendAllEligibleInvoiceSms: protectedProcedure.input(siteScoped).mutation(({ ctx, input }) =>
      sendPendingInvoiceSmsRuntime(ctx.user.id, { siteId: input.siteId, includeFailed: false, dueOnly: true, queueMissing: true })
    ),
    sendPaymentReminderSms: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), invoiceId: z.number().int().positive() })).mutation(async ({ ctx, input }) => {
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "manageMessaging");
      const admin = supabaseAdmin();
      const { data: invoice, error: invoiceError } = await admin.from("invoices")
        .select("id, subscriber_id, invoice_no, billing_period, total_amount, balance_due, due_date, status, previous_reading, current_reading, consumption_kwh")
        .eq("id", input.invoiceId).eq("tenant_id", scope.tenantId).eq("site_id", input.siteId).maybeSingle();
      if (invoiceError || !invoice) throw new TRPCError({ code: "NOT_FOUND", message: "الفاتورة لا تتبع للفرع المحدد." });
      if (["draft", "cancelled", "paid"].includes(String(invoice.status)) || Number(invoice.balance_due ?? 0) <= 0) {
        throw new TRPCError({ code: "PRECONDITION_FAILED", message: "لا يمكن تذكير المشترك بهذه الفاتورة؛ لا يوجد مبلغ مستحق غير مدفوع." });
      }
      const { data: subscriber, error: subscriberError } = await admin.from("subscribers")
        .select("id, full_name, subscriber_no, phone").eq("id", Number(invoice.subscriber_id))
        .eq("tenant_id", scope.tenantId).eq("site_id", input.siteId).maybeSingle();
      if (subscriberError || !subscriber?.phone) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "لا يوجد رقم هاتف صالح للمشترك ضمن الفرع المحدد." });
      let recipient: string;
      try { recipient = normalizeInternationalPhone(subscriber.phone); }
      catch (error) { throw new TRPCError({ code: "PRECONDITION_FAILED", message: error instanceof Error ? `عدّل رقم هاتف المشترك قبل الإرسال. ${error.message}` : "عدّل رقم هاتف المشترك إلى صيغة دولية قبل الإرسال." }); }

      const { data: template, error: templateError } = await admin.from("powerhub_message_templates")
        .select("id,body").eq("tenant_id", scope.tenantId).eq("channel", "sms")
        .eq("event_type", "invoice_overdue").eq("is_active", true)
        .order("updated_at", { ascending: false }).limit(1).maybeSingle();
      if (templateError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل قالب التذكير بالسداد من مركز الرسائل." });
      if (!template?.body?.trim()) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "لا يتوفر قالب للتذكير بالسداد أعده في مركز الرسائل." });

      const { data: policy, error: policyError } = await admin.from("site_billing_policies")
        .select("automatic_fraction_discount_enabled,fraction_carry_enabled")
        .eq("tenant_id", scope.tenantId).eq("site_id", input.siteId).maybeSingle();
      if (policyError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل سياسة تسوية الكسور لتنسيق مبلغ التذكير." });
      const settlementDisplayEnabled = Boolean(policy?.automatic_fraction_discount_enabled || policy?.fraction_carry_enabled);

      const { data: outstandingInvoices, error: outstandingError } = await admin.from("invoices")
        .select("balance_due").eq("tenant_id", scope.tenantId).eq("site_id", input.siteId)
        .eq("subscriber_id", Number(subscriber.id)).in("status", ["issued", "partially_paid", "overdue"]).gt("balance_due", 0);
      if (outstandingError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر حساب الرصيد الإجمالي للمشترك." });
      const totalBalanceMinor = (outstandingInvoices ?? []).reduce((sum: bigint, row: any) => sum + decimalAmountToMinorUnits(String(row.balance_due ?? "0")), 0n);
      const totalBalance = formatPolicyAwareMessageAmount(minorUnitsToAmountString(totalBalanceMinor), settlementDisplayEnabled);
      const values = {
        subscriber_name: subscriber.full_name ?? "",
        subscriber_no: String(subscriber.subscriber_no ?? ""),
        invoice_no: String(invoice.invoice_no),
        billing_period: String(invoice.billing_period),
        total_amount: formatPolicyAwareMessageAmount(String(invoice.total_amount ?? "0"), settlementDisplayEnabled),
        balance_due: formatPolicyAwareMessageAmount(String(invoice.balance_due ?? "0"), settlementDisplayEnabled),
        previous_reading: invoice.previous_reading == null ? "" : String(invoice.previous_reading),
        current_reading: invoice.current_reading == null ? "" : String(invoice.current_reading),
        consumption_kwh: invoice.consumption_kwh == null ? "" : String(invoice.consumption_kwh),
        total_balance: totalBalance,
        due_date: String(invoice.due_date ?? ""),
        invoice_link: template.body.includes("{{invoice_link}}") ? "{{invoice_link}}" : "",
        portal_link: template.body.includes("{{portal_link}}") ? "{{portal_link}}" : "",
      };
      const renderedText = renderInvoiceMessageTemplate(template.body, values, settlementDisplayEnabled);
      const localDate = new Intl.DateTimeFormat("en-CA", { timeZone: "Asia/Gaza", year: "numeric", month: "2-digit", day: "2-digit" }).format(new Date());
      const { data: queueRows, error: queueError } = await admin.rpc("powerhub_queue_payment_sms", {
        p_user_id: ctx.user.id, p_tenant_id: scope.tenantId, p_site_id: input.siteId,
        p_event_type: "payment_reminder", p_invoice_id: Number(invoice.id), p_payment_id: null,
        p_operation_key: `payment_reminder:${invoice.id}:${localDate}`, p_rendered_text: renderedText,
      });
      if (queueError || !(queueRows as Array<{ notification_id: number }> | null)?.[0]) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "تعذر تجهيز تذكير SMS للفواتير المستحقة." });
      const notificationId = Number((queueRows as Array<{ notification_id: number }>)[0].notification_id);
      const dispatch = await processNotificationById(notificationId, ctx.user.id);
      return { notificationIds: [notificationId], channels: ["sms"], recipient, ...dispatch };
    }),
    sendPaymentReceiptSms: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), paymentId: z.number().int().positive(), channel: z.enum(["sms", "whatsapp"]).optional() })).mutation(async ({ ctx, input }) => {
      if (input.channel && input.channel !== "sms") throw new TRPCError({ code: "FORBIDDEN", message: "قناة WhatsApp غير مفعلة في هذا الإصدار؛ استخدم SMS فقط." });
      const scope = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "manageMessaging");
      const admin = supabaseAdmin();
      const { data: payment, error: paymentError } = await admin.from("payments").select("id, invoice_id, subscriber_id, payment_no, amount, payment_purpose").eq("id", input.paymentId).eq("tenant_id", scope.tenantId).eq("site_id", input.siteId).eq("status", "completed").maybeSingle();
      if (paymentError || !payment?.invoice_id || !payment.subscriber_id) throw new TRPCError({ code: "NOT_FOUND", message: "لا تتوفر دفعة مكتملة ضمن الفرع المحدد." });
      // Outgoing deposit refunds are not incoming collection receipts, even if linked to an invoice.
      if (payment.payment_purpose === "security_deposit_refund") throw new TRPCError({ code: "PRECONDITION_FAILED", message: "رد التأمين ليس دفعة تحصيل واردة ولا يجوز إرسال إيصال تحصيل عنه." });
      const [{ data: invoice, error: invoiceError }, { data: subscriber, error: subscriberError }, { data: template }] = await Promise.all([
        admin.from("invoices").select("id, invoice_no, balance_due").eq("id", Number(payment.invoice_id)).eq("tenant_id", scope.tenantId).eq("site_id", input.siteId).maybeSingle(),
        admin.from("subscribers").select("id, full_name, phone").eq("id", Number(payment.subscriber_id)).eq("tenant_id", scope.tenantId).eq("site_id", input.siteId).maybeSingle(),
        admin.from("tenant_payment_receipt_message_templates").select("body").eq("tenant_id", scope.tenantId).eq("channel", "sms").eq("is_active", true).order("updated_at", { ascending: false }).limit(1).maybeSingle(),
      ]);
      if (invoiceError || !invoice || subscriberError || !subscriber?.phone) throw new TRPCError({ code: "NOT_FOUND", message: "لا تتوفر فاتورة ومشترك برقم هاتف ضمن الفرع المحدد." });
      let recipient: string;
      try { recipient = normalizeInternationalPhone(subscriber.phone); } catch (error) { throw new TRPCError({ code: "PRECONDITION_FAILED", message: error instanceof Error ? `عدّل رقم هاتف المشترك قبل الإرسال. ${error.message}` : "عدّل رقم هاتف المشترك إلى صيغة دولية قبل الإرسال." }); }
      const { data: billingPolicy, error: billingPolicyError } = await admin.from("site_billing_policies")
        .select("automatic_fraction_discount_enabled,fraction_carry_enabled")
        .eq("tenant_id", scope.tenantId).eq("site_id", input.siteId).maybeSingle();
      if (billingPolicyError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل سياسة تسوية الكسور لتنسيق مبلغ الإيصال." });
      const settlementDisplayEnabled = Boolean(billingPolicy?.automatic_fraction_discount_enabled || billingPolicy?.fraction_carry_enabled);
      const receipt = { subscriberName: subscriber.full_name, paymentNo: String(payment.payment_no), paymentAmount: Number(payment.amount), invoiceNo: String(invoice.invoice_no), balanceDue: Number(invoice.balance_due) };
      const renderedText = renderPaymentReceiptTemplate(template?.body ?? defaultPaymentReceiptSmsTemplate, receipt, settlementDisplayEnabled) || renderPaymentReceiptMessage(receipt, settlementDisplayEnabled);
      const { data: queueRows, error: queueError } = await admin.rpc("powerhub_queue_payment_sms", { p_user_id: ctx.user.id, p_tenant_id: scope.tenantId, p_site_id: input.siteId, p_event_type: "payment_received", p_invoice_id: Number(invoice.id), p_payment_id: Number(payment.id), p_operation_key: `payment_receipt:${payment.id}`, p_rendered_text: renderedText });
      if (queueError || !(queueRows as Array<{ notification_id: number }> | null)?.[0]) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "تعذر تجهيز إيصال التحصيل عبر SMS." });
      const notificationId = Number((queueRows as Array<{ notification_id: number }>)[0].notification_id);
      const dispatch = await processNotificationById(notificationId, ctx.user.id);
      return { notificationId, recipient, channel: "sms" as const, ...dispatch };
    }),
  }),

  companyAccounts: router({
    list: protectedProcedure.input(siteScoped.extend({
      branchId: z.number().int().positive().optional(),
      fromDate: z.string().optional(),
      toDate: z.string().optional(),
    })).query(async ({ ctx, input }) => {
      const from = input.fromDate ? new Date(input.fromDate) : null;
      const to = input.toDate ? new Date(input.toDate) : null;
      if (from && Number.isNaN(from.getTime())) throw new TRPCError({ code: "BAD_REQUEST", message: "تاريخ البداية غير صحيح." });
      if (to && Number.isNaN(to.getTime())) throw new TRPCError({ code: "BAD_REQUEST", message: "تاريخ النهاية غير صحيح." });
      if (from && to && from > to) throw new TRPCError({ code: "BAD_REQUEST", message: "تاريخ البداية يجب أن يسبق تاريخ النهاية." });
      const access = await requireSupabaseSiteAnyCapability(ctx.user.id, input.siteId, ["manageExpenses", "viewFinancialReports"]);
      const effectiveBranchId = await resolveCompanyAccountBranchScope(ctx.user.id, input.siteId, access, input.branchId);
      return listSupabaseCompanyAccounts({ tenantId: access.tenantId, branchId: effectiveBranchId, includeAllSiteLinks: access.role === "owner" });
    }),
    history: protectedProcedure.input(siteScoped.extend({
      accountId: z.number().int().positive(),
      branchId: z.number().int().positive().optional(),
      fromDate: z.string().optional(),
      toDate: z.string().optional(),
      movementFromDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/).optional(),
      movementToDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/).optional(),
      transactionType: z.enum(["collection", "deposit", "withdrawal", "transfer_in", "transfer_out"]).optional(),
      search: z.string().trim().max(120).optional(),
      cursor: z.string().max(300).optional(),
      limit: z.number().int().min(1).max(200).default(10),
    })).query(async ({ ctx, input }) => {
      const from = input.fromDate ? new Date(input.fromDate) : null;
      const to = input.toDate ? new Date(input.toDate) : null;
      if (from && Number.isNaN(from.getTime())) throw new TRPCError({ code: "BAD_REQUEST", message: "تاريخ البداية غير صحيح." });
      if (to && Number.isNaN(to.getTime())) throw new TRPCError({ code: "BAD_REQUEST", message: "تاريخ النهاية غير صحيح." });
      if (from && to && from > to) throw new TRPCError({ code: "BAD_REQUEST", message: "تاريخ البداية يجب أن يسبق تاريخ النهاية." });
      if (input.movementFromDate && input.movementToDate && input.movementFromDate > input.movementToDate) {
        throw new TRPCError({ code: "BAD_REQUEST", message: "بداية فترة الحركات يجب أن تسبق نهايتها." });
      }

      const access = await requireSupabaseSiteAnyCapability(ctx.user.id, input.siteId, ["manageExpenses", "viewFinancialReports"]);
      const effectiveBranchId = await resolveCompanyAccountBranchScope(ctx.user.id, input.siteId, access, input.branchId);
      if (effectiveBranchId !== undefined) {
        await requireCompanyAccountSiteScope(access, effectiveBranchId, [input.accountId]);
      }
      return listSupabaseCompanyAccountHistoryPage({
        tenantId: access.tenantId,
        accountId: input.accountId,
        branchId: effectiveBranchId,
        from,
        to,
        movementFrom: input.movementFromDate ?? null,
        movementTo: input.movementToDate ?? null,
        transactionType: input.transactionType ?? null,
        search: input.search ?? null,
        cursor: input.cursor,
        limit: input.limit,
      });
    }),
    create: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), name: z.string().trim().min(2).max(120), accountType: z.enum(["cash", "jawwal_pay", "palpay", "bank_of_palestine", "other"]), phoneNumber: z.string().trim().regex(/^\+?[0-9]{7,20}$/, "أدخل رقم جوال صحيحاً."), openingBalance: z.number().nonnegative().default(0), color: z.string().trim().max(20).optional(), siteIds: z.array(z.number().int().positive()).min(1) })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseAccessibleSiteIds(ctx.user.id, input.siteId, input.siteIds, ["owner", "manager"], "manageExpenses");
      const { data, error } = await supabaseAdmin().rpc("powerhub_create_company_account", { p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_name: input.name, p_account_type: input.accountType, p_phone_number: input.phoneNumber, p_opening_balance: input.openingBalance, p_color: input.color ?? "#64748b", p_site_ids: input.siteIds });
      if (!error && data?.[0]) return { id: Number((data[0] as { account_id: number | string }).account_id) };
      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (errorText.includes("ACCOUNT_SITE_OUT_OF_SCOPE")) throw new TRPCError({ code: "FORBIDDEN", message: "أحد الفروع المحددة لا يتبع مساحة الشركة." });
      if (error?.code === "23505") throw new TRPCError({ code: "CONFLICT", message: "يوجد حساب من النوع والرقم نفسيهما ضمن مساحة الشركة." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر إنشاء حساب الشركة في Supabase." });
    }),
    updatePaymentDocumentationVisibility: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), accountId: z.number().int().positive(), allow: z.boolean() })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager"], "manageExpenses");
      await requireCompanyAccountSiteScope(access, input.siteId, [input.accountId]);
      const { data, error } = await supabaseAdmin().rpc("powerhub_update_company_account_payment_visibility", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_account_id: input.accountId, p_allow: input.allow,
      });
      if (error) {
        const message = error.message ?? "";
        if (message.includes("ACCOUNT_SITE_OUT_OF_SCOPE")) throw new TRPCError({ code: "FORBIDDEN", message: "الحساب غير مرتبط بالفرع المحدد." });
        if (message.includes("ACCOUNT_NOT_FOUND")) throw new TRPCError({ code: "NOT_FOUND", message: "حساب الدفع غير موجود ضمن مساحة الشركة." });
        if (message.includes("ACCOUNT_INACTIVE")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "لا يمكن إظهار حساب دفع غير نشط في توثيق الدفع." });
        if (message.includes("PAYMENT_DOCUMENTATION_TENANT_DISABLED")) throw new TRPCError({ code: "PRECONDITION_FAILED", message: "فعّل توثيق الدفع الإلكتروني من الإعدادات أولاً، ثم أظهر حساب الاستلام المطلوب." });
        if (message.includes("COMPANY_ACCOUNT_PAYMENT_VISIBILITY_FORBIDDEN")) throw new TRPCError({ code: "FORBIDDEN", message: "لا تملك صلاحية تعديل ظهور حساب الدفع في توثيق الدفع." });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحديث إعداد ظهور الحساب في توثيق الدفع." });
      }
      const row = (data as Array<{ account_id: number | string; allow_payment_documentation: boolean }> | null)?.[0];
      if (!row) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "لم تُعد دالة إعداد الحساب استجابة صالحة." });
      return { accountId: Number(row.account_id), allowPaymentDocumentation: Boolean(row.allow_payment_documentation) };
    }),
    updatePhone: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), accountId: z.number().int().positive(), phoneNumber: z.string().trim().regex(/^\+?[0-9]{7,20}$/, "أدخل رقم جوال صحيحاً بصيغة دولية أو محلية.") })).mutation(async ({ ctx, input }) => { const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,["owner","manager","accountant"],"manageExpenses"); await requireCompanyAccountSiteScope(access,input.siteId,[input.accountId]); const {data,error}=await supabaseAdmin().rpc("powerhub_update_company_account_phone",{p_tenant_id:access.tenantId,p_site_id:input.siteId,p_user_id:ctx.user.id,p_account_id:input.accountId,p_phone_number:input.phoneNumber}); if(error) throw new TRPCError({code:error.message.includes("NOT_FOUND")?"NOT_FOUND":error.message.includes("OUT_OF_SCOPE")?"FORBIDDEN":error.message.includes("CONFLICT")?"CONFLICT":"BAD_REQUEST",message:error.message.includes("CONFLICT")?"يوجد حساب من النوع والرقم نفسيهما ضمن مساحة الشركة.":"تعذر تحديث رقم الحساب."}); if(!Number((data as Array<{account_id:number}>|null)?.[0]?.account_id)) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"لم تُعد دالة الحساب استجابة صالحة."}); return {success:true}; }),
    updateOpeningBalance: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), accountId: z.number().int().positive(), openingBalance: z.number().nonnegative() })).mutation(async ({ ctx, input }) => {
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,["owner","manager"],"manageExpenses"); await requireCompanyAccountSiteScope(access,input.siteId,[input.accountId]); const {data,error}=await supabaseAdmin().rpc("powerhub_update_company_account_opening_balance",{p_tenant_id:access.tenantId,p_site_id:input.siteId,p_user_id:ctx.user.id,p_account_id:input.accountId,p_opening_balance:input.openingBalance}); if(error) throw new TRPCError({code:error.message.includes("NOT_FOUND")?"NOT_FOUND":error.message.includes("MOVEMENTS")?"CONFLICT":"BAD_REQUEST",message:error.message.includes("MOVEMENTS")?"لا يمكن تعديل الرصيد الافتتاحي بعد تسجيل حركات على الحساب.":"تعذر تحديث الرصيد الافتتاحي."}); if(!Number((data as Array<{account_id:number}>|null)?.[0]?.account_id)) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"لم تُعد دالة الحساب استجابة صالحة."}); return {success:true};
    }),
    updateSites: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), accountId: z.number().int().positive(), siteIds: z.array(z.number().int().positive()).min(1) })).mutation(async ({ ctx, input }) => {
      const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,["owner","manager"],"manageExpenses"); await requireCompanyAccountSiteScope(access,input.siteId,[input.accountId]); await requireSupabaseAccessibleSiteIds(ctx.user.id,input.siteId,input.siteIds,["owner","manager"],"manageExpenses"); const {data,error}=await supabaseAdmin().rpc("powerhub_update_company_account_sites",{p_tenant_id:access.tenantId,p_site_id:input.siteId,p_user_id:ctx.user.id,p_account_id:input.accountId,p_site_ids:input.siteIds}); if(error) throw new TRPCError({code:error.message.includes("OUT_OF_SCOPE")?"FORBIDDEN":error.message.includes("NOT_FOUND")?"NOT_FOUND":"BAD_REQUEST",message:error.message.includes("OUT_OF_SCOPE")?"أحد الفروع المحددة لا يتبع مساحة الشركة.":"تعذر تحديث الفروع المرتبطة بالحساب."}); if(!Number((data as Array<{account_id:number}>|null)?.[0]?.account_id)) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"لم تُعد دالة الحساب استجابة صالحة."}); return {success:true};
    }),
    addMovement: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), accountId: z.number().int().positive(), transactionType: z.enum(["deposit", "withdrawal"]), amount: z.number().positive(), description: z.string().trim().min(2).max(255), referenceNo: z.string().trim().max(120).optional(), operationKey: z.string().uuid() })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "manageExpenses");
      await requireCompanyAccountSiteScope(access, input.siteId, [input.accountId]);
      const { data, error } = await supabaseAdmin().rpc("powerhub_add_account_movement_idempotent", { p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_account_id: input.accountId, p_transaction_type: input.transactionType, p_amount: input.amount, p_description: input.description, p_reference_no: input.referenceNo ?? null, p_operation_key: input.operationKey });
      if (!error && data?.[0]) return { id: Number((data[0] as { transaction_id: number | string }).transaction_id), replayed: Boolean((data[0] as { replayed?: boolean }).replayed) };
      const errorText = String(error?.code ?? "") + " " + String(error?.message ?? "");
      if (errorText.includes("IDEMPOTENCY_KEY_REUSED")) throw new TRPCError({ code: "CONFLICT", message: "مفتاح العملية مستخدم لطلب مختلف؛ أعد المحاولة من جديد." });
      if (errorText.includes("ACCOUNT_NOT_FOUND")) throw new TRPCError({ code: "NOT_FOUND", message: "الحساب غير موجود ضمن مساحة الشركة." });
      if (errorText.includes("ACCOUNT_SITE_OUT_OF_SCOPE")) throw new TRPCError({ code: "FORBIDDEN", message: "الحساب غير مربوط بالفرع المحدد." });
      if (errorText.includes("INSUFFICIENT_ACCOUNT_BALANCE")) throw new TRPCError({ code: "BAD_REQUEST", message: "لا يمكن سحب مبلغ أكبر من الرصيد المتاح في الحساب." });
      if (errorText.includes("FINANCIAL_PERIOD_LOCKED")) throw new TRPCError({ code: "FORBIDDEN", message: "الفترة المالية مقفلة؛ لا يمكن تعديل أو إضافة بيانات مالية داخلها." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تسجيل حركة الحساب في Supabase." });
    }),
    transfer: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), fromAccountId: z.number().int().positive(), toAccountId: z.number().int().positive(), amount: z.number().positive(), description: z.string().trim().min(2).max(255), operationKey: z.string().uuid() })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "manageExpenses");
      await requireCompanyAccountSiteScope(access, input.siteId, [input.fromAccountId, input.toAccountId]);
      const { data, error } = await supabaseAdmin().rpc("powerhub_transfer_company_accounts_idempotent", { p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_from_account_id: input.fromAccountId, p_to_account_id: input.toAccountId, p_amount: input.amount, p_description: input.description, p_operation_key: input.operationKey });
      if (!error && data?.[0]) return { success: true, replayed: Boolean((data[0] as { replayed?: boolean }).replayed) };
      const errorText = String(error?.code ?? "") + " " + String(error?.message ?? "");
      if (errorText.includes("IDEMPOTENCY_KEY_REUSED")) throw new TRPCError({ code: "CONFLICT", message: "مفتاح العملية مستخدم لطلب مختلف؛ أعد المحاولة من جديد." });
      if (errorText.includes("SAME_TRANSFER_ACCOUNT")) throw new TRPCError({ code: "BAD_REQUEST", message: "لا يمكن التحويل إلى الحساب نفسه." });
      if (errorText.includes("ACCOUNT_NOT_FOUND")) throw new TRPCError({ code: "NOT_FOUND", message: "حساب التحويل غير موجود ضمن مساحة الشركة." });
      if (errorText.includes("ACCOUNT_SITE_OUT_OF_SCOPE")) throw new TRPCError({ code: "FORBIDDEN", message: "حساب التحويل غير مربوط بالفرع المحدد." });
      if (errorText.includes("INSUFFICIENT_ACCOUNT_BALANCE")) throw new TRPCError({ code: "BAD_REQUEST", message: "لا يمكن تحويل مبلغ أكبر من الرصيد المتاح في الحساب المصدر." });
      if (errorText.includes("FINANCIAL_PERIOD_LOCKED")) throw new TRPCError({ code: "FORBIDDEN", message: "الفترة المالية مقفلة؛ لا يمكن تعديل أو إضافة بيانات مالية داخلها." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تنفيذ التحويل في Supabase." });
    }),
  }),
  hr: router({
    replayOfflineOperation: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      operationKey: z.string().uuid(),
      operationType: z.enum(["employee_create", "employee_update", "attendance_upsert", "payroll_draft"]),
      payload: z.record(z.string(), z.unknown()),
    })).mutation(async ({ ctx, input }) => {
      let access: Awaited<ReturnType<typeof requireSupabaseSiteRole>>;
      let payload: Record<string, unknown>;
      try {
        if (input.operationType === "employee_create") {
          access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
          payload = z.object({
            fullName: z.string().trim().min(2).max(180),
            identityNo: z.string().max(80).nullable().optional(),
            phone: z.string().max(40).nullable().optional(),
            jobTitle: z.enum(["accountant", "collector", "technician", "worker", "supervisor", "other"]),
            employmentStatus: z.enum(["active", "suspended", "ended"]).default("active"),
            contractType: z.enum(["daily", "monthly", "collection_percentage"]),
            baseWage: z.number().min(0).max(100000000),
            hireDate: z.string().nullable().optional(),
            notes: z.string().max(2000).nullable().optional(),
            linkedUserId: z.number().int().positive().nullable().optional(),
          }).strict().parse(input.payload);
        } else if (input.operationType === "employee_update") {
          access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
          payload = z.object({
            employeeId: z.number().int().positive(),
            expectedVersion: z.number().int().positive(),
            patch: z.object({
              fullName: z.string().trim().min(2).max(180).optional(),
              identityNo: z.string().max(80).nullable().optional(),
              phone: z.string().max(40).nullable().optional(),
              jobTitle: z.enum(["accountant", "collector", "technician", "worker", "supervisor", "other"]).optional(),
              employmentStatus: z.enum(["active", "suspended", "ended"]).optional(),
              contractType: z.enum(["daily", "monthly", "collection_percentage"]).optional(),
              baseWage: z.number().min(0).max(100000000).optional(),
              hireDate: z.string().nullable().optional(),
              notes: z.string().max(2000).nullable().optional(),
            }).strict().refine((patch) => Object.keys(patch).length > 0, "لا توجد حقول لتعديلها."),
          }).strict().parse(input.payload);
        } else if (input.operationType === "attendance_upsert") {
          access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "accountant"], "managePayroll");
          payload = z.object({
            employeeId: z.number().int().positive(),
            workDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
            expectedVersion: z.number().int().positive().nullable(),
            regularHours: z.number().min(0).max(24),
            overtimeHours: z.number().min(0).max(24),
            absentDays: z.number().min(0).max(1),
            notes: z.string().max(500).nullable().optional(),
          }).strict().parse(input.payload);
        } else {
          access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "accountant"], "managePayroll");
          payload = z.object({
            period: z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/),
            items: z.array(z.object({
              employeeId: z.number().int().positive(),
              extraAmount: z.number().min(0).max(100000000),
              advanceDeduction: z.number().min(0).max(100000000),
              otherDeduction: z.number().min(0).max(100000000),
              notes: z.string().max(500).optional(),
            }).strict()).min(1).max(500),
          }).strict().parse(input.payload);
        }
      } catch (error) {
        if (error instanceof TRPCError) throw error;
        if (error instanceof z.ZodError) throw new TRPCError({ code: "BAD_REQUEST", message: "بيانات عملية الموارد البشرية دون اتصال غير صالحة." });
        throw error;
      }

      const { data, error } = await supabaseAdmin().rpc("powerhub_hr_replay_offline_operation", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id,
        p_operation_key: input.operationKey, p_operation_type: input.operationType, p_payload: payload,
      });
      const result = (data as Array<{
        entity_id: number | string | null; total_net: number | string | null;
        entity_updated_at: string | null; entity_version: number | string | null; replayed: boolean;
      }> | null)?.[0];
      if (!error && result) return {
        entityId: result.entity_id === null ? null : Number(result.entity_id),
        totalNet: result.total_net === null ? null : Number(result.total_net),
        updatedAt: result.entity_updated_at ? new Date(result.entity_updated_at) : null,
        versionNo: result.entity_version === null ? null : Number(result.entity_version),
        replayed: Boolean(result.replayed),
      };

      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (errorText.includes("SITE_OUT_OF_SCOPE")) throw new TRPCError({ code: "FORBIDDEN", message: "الفرع غير تابع لمساحة الشركة." });
      if (errorText.includes("EMPLOYEE_VERSION_CONFLICT")) throw new TRPCError({ code: "CONFLICT", message: "تغيّرت بيانات الموظف على الخادم؛ أعد تحميل النسخة الحالية وراجع التعديل قبل الإرسال." });
      if (errorText.includes("ATTENDANCE_VERSION_CONFLICT")) throw new TRPCError({ code: "CONFLICT", message: "تغيّر سجل الحضور على الخادم؛ يلزم مراجعته قبل إعادة الإرسال." });
      if (errorText.includes("IDEMPOTENCY_KEY_REUSED")) throw new TRPCError({ code: "CONFLICT", message: "مفتاح العملية مستخدم لبيانات مختلفة؛ أُوقفت إعادة الإرسال لحماية السجل." });
      if (errorText.includes("EMPLOYEE_OUT_OF_SCOPE") || errorText.includes("EMPLOYEE_OUT_OF_SCOPE_OR_INACTIVE")) throw new TRPCError({ code: "NOT_FOUND", message: "الموظف غير موجود أو غير نشط ضمن الفرع." });
      if (errorText.includes("LINKED_USER_OUT_OF_SCOPE")) throw new TRPCError({ code: "FORBIDDEN", message: "حساب الدخول المحدد ليس ضمن مساحة الشركة." });
      if (errorText.includes("INVALID_EMPLOYEE_INPUT") || errorText.includes("INVALID_EMPLOYEE_PATCH") ||
          errorText.includes("INVALID_ATTENDANCE_INPUT") || errorText.includes("INVALID_HR_OFFLINE_OPERATION") ||
          errorText.includes("INVALID_HR_OFFLINE_ATTENDANCE") || errorText.includes("INVALID_HR_OFFLINE_EMPLOYEE_UPDATE") ||
          errorText.includes("INVALID_PAYROLL_DRAFT_INPUT") || errorText.includes("DUPLICATE_PAYROLL_EMPLOYEE") ||
          errorText.includes("NEGATIVE_PAYROLL_NET")) {
        throw new TRPCError({ code: "BAD_REQUEST", message: "بيانات العملية غير مقبولة من الخادم؛ راجع القيم قبل إعادة المحاولة." });
      }
      if (errorText.includes("PAYROLL_PERIOD_ALREADY_EXISTS")) throw new TRPCError({ code: "CONFLICT", message: "يوجد كشف رواتب لهذه الفترة بالفعل؛ راجعه قبل إنشاء كشف آخر." });
      if (errorText.includes("FINANCIAL_PERIOD_LOCKED")) throw new TRPCError({ code: "FORBIDDEN", message: "الفترة المالية مقفلة؛ لا يمكن تثبيت مسودة الرواتب." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر مزامنة عملية الموارد البشرية. بقيت المسودة المحلية محفوظة للمراجعة." });
    }),
    offlineDirectory: protectedProcedure.input(z.object({ siteId: z.number().int().positive() })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "accountant"], "managePayroll");
      const { data, error } = await supabaseAdmin().from("employees")
        .select("id, tenant_id, site_id, full_name, job_title, employment_status, contract_type, created_at, hr_sync_version")
        .eq("tenant_id", access.tenantId).or(`site_id.eq.${input.siteId},site_id.is.null`)
        .order("created_at", { ascending: false }).order("id", { ascending: false }).limit(500);
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل دليل الموظفين الآمن." });
      return (data ?? []).map((employee) => ({
        id: Number(employee.id), tenantId: Number(employee.tenant_id),
        siteId: employee.site_id === null ? null : Number(employee.site_id),
        fullName: employee.full_name, jobTitle: employee.job_title,
        employmentStatus: employee.employment_status, contractType: employee.contract_type,
        createdAt: new Date(employee.created_at), versionNo: Number(employee.hr_sync_version),
      }));
    }),
    offlineAttendance: protectedProcedure.input(z.object({ siteId: z.number().int().positive() })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "managePayroll");
      const { data, error } = await supabaseAdmin().from("employee_attendance")
        .select("id, tenant_id, employee_id, site_id, work_date, regular_hours, overtime_hours, absent_days, created_at, updated_at, hr_sync_version")
        .eq("tenant_id", access.tenantId).eq("site_id", input.siteId)
        .order("work_date", { ascending: false }).order("id", { ascending: false }).limit(1000);
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل سجل الحضور الآمن." });
      const employeeIds = Array.from(new Set((data ?? []).map((row) => Number(row.employee_id))));
      const { data: people, error: peopleError } = employeeIds.length
        ? await supabaseAdmin().from("employees").select("id, tenant_id, site_id, full_name, job_title, employment_status")
            .eq("tenant_id", access.tenantId).in("id", employeeIds).or(`site_id.eq.${input.siteId},site_id.is.null`)
        : { data: [], error: null };
      if (peopleError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل أسماء موظفي سجل الحضور." });
      const peopleById = new Map((people ?? []).map((employee) => [Number(employee.id), employee]));
      return (data ?? []).flatMap((attendance) => {
        const employee = peopleById.get(Number(attendance.employee_id));
        if (!employee) return [];
        return [{
          id: Number(attendance.id), tenantId: Number(attendance.tenant_id), siteId: Number(attendance.site_id),
          attendance: {
            id: Number(attendance.id), tenantId: Number(attendance.tenant_id),
            employeeId: Number(attendance.employee_id), siteId: Number(attendance.site_id),
            workDate: new Date(`${attendance.work_date}T00:00:00.000Z`),
            regularHours: String(attendance.regular_hours), overtimeHours: String(attendance.overtime_hours),
            absentDays: String(attendance.absent_days), notes: null, createdByUserId: null,
            createdAt: new Date(attendance.created_at), updatedAt: new Date(attendance.updated_at), versionNo: Number(attendance.hr_sync_version),
          },
          employee: {
            id: Number(employee.id), tenantId: Number(employee.tenant_id),
            siteId: employee.site_id === null ? null : Number(employee.site_id),
            fullName: employee.full_name, jobTitle: employee.job_title,
            employmentStatus: employee.employment_status,
          },
        }];
      });
    }),
    listAttendance: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), fromDate: z.string().optional(), toDate: z.string().optional(), employeeId: z.number().int().positive().optional() })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "managePayroll");
      let query = supabaseAdmin().from("employee_attendance").select("id, tenant_id, employee_id, site_id, work_date, regular_hours, overtime_hours, absent_days, notes, created_by_user_id, created_at, updated_at").eq("tenant_id", access.tenantId).eq("site_id", input.siteId);
      if (input.employeeId) query = query.eq("employee_id", input.employeeId);
      if (input.fromDate) query = query.gte("work_date", input.fromDate);
      if (input.toDate) query = query.lte("work_date", input.toDate);
      const { data, error } = await query.order("work_date", { ascending: false }).limit(1000);
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل سجل الحضور من Supabase." });
      const employeeIds = Array.from(new Set((data ?? []).map((row) => Number(row.employee_id))));
      const { data: people, error: peopleError } = employeeIds.length ? await supabaseAdmin().from("employees").select("id, tenant_id, site_id, linked_user_id, full_name, identity_no, phone, job_title, employment_status, contract_type, base_wage, hire_date, notes, created_at, updated_at").eq("tenant_id", access.tenantId).in("id", employeeIds) : { data: [], error: null };
      if (peopleError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل موظفي سجل الحضور من Supabase." });
      const peopleById = new Map((people ?? []).map((employee) => [Number(employee.id), employee]));
      return (data ?? []).flatMap((attendance) => {
        const employee = peopleById.get(Number(attendance.employee_id));
        return employee ? [{
          attendance: { id: Number(attendance.id), tenantId: Number(attendance.tenant_id), employeeId: Number(attendance.employee_id), siteId: Number(attendance.site_id), workDate: new Date(attendance.work_date), regularHours: String(attendance.regular_hours), overtimeHours: String(attendance.overtime_hours), absentDays: String(attendance.absent_days), notes: attendance.notes, createdByUserId: Number(attendance.created_by_user_id), createdAt: new Date(attendance.created_at), updatedAt: new Date(attendance.updated_at) },
          employee: { id: Number(employee.id), tenantId: Number(employee.tenant_id), siteId: employee.site_id === null ? null : Number(employee.site_id), linkedUserId: employee.linked_user_id === null ? null : Number(employee.linked_user_id), fullName: employee.full_name, identityNo: employee.identity_no, phone: employee.phone, jobTitle: employee.job_title, employmentStatus: employee.employment_status, contractType: employee.contract_type, baseWage: String(employee.base_wage), hireDate: employee.hire_date ? new Date(employee.hire_date) : null, notes: employee.notes, createdAt: new Date(employee.created_at), updatedAt: new Date(employee.updated_at) },
        }] : [];
      });
    }),
    upsertAttendance: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), employeeId: z.number().int().positive(), workDate: z.string(), regularHours: z.number().min(0).max(24).default(0), overtimeHours: z.number().min(0).max(24).default(0), absentDays: z.number().min(0).max(1).default(0), notes: z.string().trim().max(500).optional() })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "accountant"], "managePayroll");
      const workDate = new Date(input.workDate);
      if (Number.isNaN(workDate.getTime())) throw new TRPCError({ code: "BAD_REQUEST", message: "تاريخ الحضور غير صحيح." });
      const { data, error } = await supabaseAdmin().rpc("powerhub_upsert_employee_attendance", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_employee_id: input.employeeId,
        p_work_date: input.workDate, p_regular_hours: input.regularHours, p_overtime_hours: input.overtimeHours,
        p_absent_days: input.absentDays, p_notes: input.notes ?? null,
      });
      const result = (data as Array<{ attendance_id: number | string; mutation: string }> | null)?.[0];
      if (!error && result?.attendance_id) return { success: true };
      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (errorText.includes("EMPLOYEE_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "الموظف غير موجود ضمن الفرع." });
      if (errorText.includes("INVALID_ATTENDANCE_INPUT")) throw new TRPCError({ code: "BAD_REQUEST", message: "بيانات الحضور غير صحيحة." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر حفظ سجل الحضور في Supabase." });
    }),
    overview: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), period: z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/).optional() })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "accountant"], "managePayroll");
      const [employeesResult, payrollResult] = await Promise.all([
        supabaseAdmin().from("employees").select("employment_status, base_wage").eq("tenant_id", access.tenantId).or(`site_id.eq.${input.siteId},site_id.is.null`),
        input.period
          ? supabaseAdmin().from("payroll_runs").select("total_net, total_gross, total_deductions").eq("tenant_id", access.tenantId).eq("site_id", input.siteId).eq("period", input.period)
          : supabaseAdmin().from("payroll_runs").select("total_net, total_gross, total_deductions").eq("tenant_id", access.tenantId).eq("site_id", input.siteId),
      ]);
      if (employeesResult.error || payrollResult.error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل ملخص الموارد البشرية من Supabase." });
      const employeeSummary = new Map<string, { status: string; count: number; wages: number }>();
      for (const employee of employeesResult.data ?? []) {
        const row = employeeSummary.get(employee.employment_status) ?? { status: employee.employment_status, count: 0, wages: 0 };
        row.count += 1; row.wages += Number(employee.base_wage ?? 0); employeeSummary.set(employee.employment_status, row);
      }
      const payroll = (payrollResult.data ?? []).reduce((total, run) => ({ totalNet: total.totalNet + Number(run.total_net ?? 0), totalGross: total.totalGross + Number(run.total_gross ?? 0), totalDeductions: total.totalDeductions + Number(run.total_deductions ?? 0), count: total.count + 1 }), { totalNet: 0, totalGross: 0, totalDeductions: 0, count: 0 });
      return { employees: Array.from(employeeSummary.values()), payroll };
    }),
    listEmployees: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), search: z.string().trim().max(120).optional(), employmentStatus: z.enum(["active", "suspended", "ended"]).optional(), jobTitle: z.enum(["accountant", "collector", "technician", "worker", "supervisor", "other"]).optional() })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "accountant"], "managePayroll");
      let query = supabaseAdmin().from("employees")
        .select("id, tenant_id, site_id, linked_user_id, full_name, identity_no, phone, job_title, employment_status, contract_type, base_wage, hire_date, notes, created_at, updated_at")
        .eq("tenant_id", access.tenantId).or(`site_id.eq.${input.siteId},site_id.is.null`);
      if (input.employmentStatus) query = query.eq("employment_status", input.employmentStatus);
      if (input.jobTitle) query = query.eq("job_title", input.jobTitle);
      const { data, error } = await query.order("created_at", { ascending: false }).limit(500);
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل الموظفين من Supabase." });
      const search = input.search?.toLocaleLowerCase("ar") ?? "";
      return (data ?? []).filter((employee) => !search || employee.full_name.toLocaleLowerCase("ar").includes(search) || employee.phone?.toLocaleLowerCase("ar").includes(search)).map((employee) => ({
        id: Number(employee.id), tenantId: Number(employee.tenant_id), siteId: employee.site_id === null ? null : Number(employee.site_id), linkedUserId: employee.linked_user_id === null ? null : Number(employee.linked_user_id),
        fullName: employee.full_name, identityNo: employee.identity_no, phone: employee.phone, jobTitle: employee.job_title, employmentStatus: employee.employment_status,
        contractType: employee.contract_type, baseWage: String(employee.base_wage), hireDate: employee.hire_date ? new Date(employee.hire_date) : null, notes: employee.notes,
        createdAt: new Date(employee.created_at), updatedAt: new Date(employee.updated_at),
      }));
    }),
    createEmployee: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), fullName: z.string().trim().min(2).max(180), identityNo: z.string().trim().max(80).optional(), phone: z.string().trim().max(40).optional(), jobTitle: z.enum(["accountant", "collector", "technician", "worker", "supervisor", "other"]), employmentStatus: z.enum(["active", "suspended", "ended"]).default("active"), contractType: z.enum(["daily", "monthly", "collection_percentage"]), baseWage: z.number().min(0).max(100000000), hireDate: z.string().optional(), notes: z.string().trim().max(2000).optional(), linkedUserId: z.number().int().positive().optional() })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      const hireDate = input.hireDate ? new Date(input.hireDate) : null;
      if (input.hireDate && Number.isNaN(hireDate?.getTime())) throw new TRPCError({ code: "BAD_REQUEST", message: "تاريخ التعيين غير صحيح." });
      const { data, error } = await supabaseAdmin().rpc("powerhub_create_employee", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_full_name: input.fullName,
        p_identity_no: input.identityNo ?? null, p_phone: input.phone ?? null, p_job_title: input.jobTitle,
        p_employment_status: input.employmentStatus, p_contract_type: input.contractType, p_base_wage: input.baseWage,
        p_hire_date: input.hireDate ?? null, p_notes: input.notes ?? null, p_linked_user_id: input.linkedUserId ?? null,
      });
      const result = (data as Array<{ employee_id: number | string }> | null)?.[0];
      if (!error && result?.employee_id) return { id: Number(result.employee_id) };
      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (errorText.includes("SITE_OUT_OF_SCOPE")) throw new TRPCError({ code: "FORBIDDEN", message: "الفرع غير تابع لمساحة الشركة." });
      if (errorText.includes("LINKED_USER_OUT_OF_SCOPE")) throw new TRPCError({ code: "FORBIDDEN", message: "حساب الدخول المحدد ليس ضمن مساحة الشركة." });
      if (errorText.includes("INVALID_EMPLOYEE_INPUT")) throw new TRPCError({ code: "BAD_REQUEST", message: "بيانات الموظف غير صحيحة." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر إنشاء الموظف في Supabase." });
    }),
    listAdjustments: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), employeeId: z.number().int().positive().optional(), status: z.enum(["open", "settled", "cancelled"]).optional() })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "manageExpenses");
      let query = supabaseAdmin().from("employee_adjustments")
        .select("id, tenant_id, employee_id, site_id, adjustment_type, amount, remaining_amount, reason, status, created_by_user_id, created_at, updated_at")
        .eq("tenant_id", access.tenantId).or(`site_id.eq.${input.siteId},site_id.is.null`);
      if (input.employeeId) query = query.eq("employee_id", input.employeeId);
      if (input.status) query = query.eq("status", input.status);
      const { data, error } = await query.order("created_at", { ascending: false }).limit(500);
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل السلف والخصومات من Supabase." });
      const canReadPayrollEmployeeDetails = access.permissions.includes("managePayroll");
      const employeeIds = Array.from(new Set((data ?? []).map((adjustment) => Number(adjustment.employee_id))));
      const { data: people, error: peopleError } = employeeIds.length ? await supabaseAdmin().from("employees").select("id, tenant_id, site_id, linked_user_id, full_name, identity_no, phone, job_title, employment_status, contract_type, base_wage, hire_date, notes, created_at, updated_at").eq("tenant_id", access.tenantId).in("id", employeeIds) : { data: [], error: null };
      if (peopleError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل موظفي السلف والخصومات من Supabase." });
      const peopleById = new Map((people ?? []).map((employee) => [Number(employee.id), employee]));
      return (data ?? []).flatMap((adjustment) => {
        const employee = peopleById.get(Number(adjustment.employee_id));
        if (!employee) return [];
        const employeeSummary = {
          id: Number(employee.id),
          tenantId: Number(employee.tenant_id),
          siteId: employee.site_id === null ? null : Number(employee.site_id),
          fullName: employee.full_name,
          jobTitle: employee.job_title,
          employmentStatus: employee.employment_status,
        };
        const payrollEmployeeDetails = canReadPayrollEmployeeDetails ? {
          linkedUserId: employee.linked_user_id === null ? null : Number(employee.linked_user_id),
          identityNo: employee.identity_no,
          phone: employee.phone,
          contractType: employee.contract_type,
          baseWage: String(employee.base_wage),
          hireDate: employee.hire_date ? new Date(employee.hire_date) : null,
          notes: employee.notes,
          createdAt: new Date(employee.created_at),
          updatedAt: new Date(employee.updated_at),
        } : {};
        return [{
          adjustment: { id: Number(adjustment.id), tenantId: Number(adjustment.tenant_id), employeeId: Number(adjustment.employee_id), siteId: adjustment.site_id === null ? null : Number(adjustment.site_id), adjustmentType: adjustment.adjustment_type, amount: String(adjustment.amount), remainingAmount: String(adjustment.remaining_amount), reason: adjustment.reason, status: adjustment.status, createdByUserId: Number(adjustment.created_by_user_id), createdAt: new Date(adjustment.created_at), updatedAt: new Date(adjustment.updated_at) },
          employee: { ...employeeSummary, ...payrollEmployeeDetails },
        }];
      });
    }),
    createAdjustment: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), employeeId: z.number().int().positive(), adjustmentType: z.enum(["advance", "deduction"]), amount: z.number().positive().max(100000000), reason: z.string().trim().min(3).max(255) })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "accountant"], "manageExpenses");
      if (input.adjustmentType === "advance") throw new TRPCError({ code: "BAD_REQUEST", message: "لا تسجل السلفة كقيد يدوي؛ استخدم «السلف والديون» لتسجيل الصرف وربطه بحساب الشركة." });
      const { data, error } = await supabaseAdmin().rpc("powerhub_create_employee_adjustment", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_employee_id: input.employeeId,
        p_adjustment_type: input.adjustmentType, p_amount: input.amount, p_reason: input.reason,
      });
      const result = (data as Array<{ adjustment_id: number | string }> | null)?.[0];
      if (!error && result?.adjustment_id) return { id: Number(result.adjustment_id) };
      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (errorText.includes("EMPLOYEE_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "الموظف غير موجود ضمن نطاقك." });
      if (errorText.includes("USE_EMPLOYEE_ADVANCE_RPC")) throw new TRPCError({ code: "BAD_REQUEST", message: "استخدم شاشة السلف والديون لتسجيل صرف السلفة بشكل صحيح." });
      if (errorText.includes("INVALID_EMPLOYEE_ADJUSTMENT_INPUT")) throw new TRPCError({ code: "BAD_REQUEST", message: "بيانات السلفة أو الخصم غير صحيحة." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر حفظ السلفة أو الخصم في Supabase." });
    }),
    offlineCompanyAccountOptions: protectedProcedure.input(z.object({ siteId: z.number().int().positive() })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "manageExpenses");
      const [accountsResult, linksResult] = await Promise.all([
        supabaseAdmin().from("company_accounts")
          .select("id,name,account_type,is_active")
          .eq("tenant_id", access.tenantId).eq("is_active", true).order("id", { ascending: true }),
        supabaseAdmin().from("company_account_sites")
          .select("account_id,site_id")
          .eq("tenant_id", access.tenantId).eq("site_id", input.siteId),
      ]);
      if (accountsResult.error || linksResult.error) {
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل خيارات حسابات الصرف الآمنة." });
      }
      const linkedIds = new Set((linksResult.data ?? []).map((link) => Number(link.account_id)));
      // Minimized UI-only options: no balance, transaction history, phone, references or account movements.
      return (accountsResult.data ?? []).filter((account) => linkedIds.has(Number(account.id))).map((account) => ({
        id: Number(account.id),
        name: account.name,
        accountType: account.account_type,
        isActive: Boolean(account.is_active),
      }));
    }),
    offlineEmployeeAdvances: protectedProcedure.input(z.object({ siteId: z.number().int().positive() })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "manageExpenses");
      const { data, error } = await supabaseAdmin().from("employee_adjustments")
        .select("id,tenant_id,employee_id,site_id,adjustment_type,advance_kind,monthly_deduction,amount,remaining_amount,status,created_at,updated_at")
        .eq("tenant_id", access.tenantId).eq("site_id", input.siteId).eq("adjustment_type", "advance")
        .order("created_at", { ascending: false }).limit(500);
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل ملخص السلف الآمن." });
      const employeeIds = Array.from(new Set((data ?? []).map((row) => Number(row.employee_id))));
      const adjustmentIds = Array.from(new Set((data ?? []).map((row) => Number(row.id))));
      const [peopleResult, repaymentResult] = await Promise.all([
        employeeIds.length ? supabaseAdmin().from("employees")
          .select("id,tenant_id,site_id,full_name,job_title,employment_status")
          .eq("tenant_id", access.tenantId).in("id", employeeIds)
          .or(`site_id.eq.${input.siteId},site_id.is.null`) : Promise.resolve({ data: [], error: null }),
        adjustmentIds.length ? supabaseAdmin().from("employee_adjustment_repayments")
          .select("id,tenant_id,adjustment_id,repayment_method,amount,company_account_id,payroll_run_id,payment_date,reference_no,created_at")
          .eq("tenant_id", access.tenantId).in("adjustment_id", adjustmentIds)
          .order("payment_date", { ascending: false }).limit(2000) : Promise.resolve({ data: [], error: null }),
      ]);
      if (peopleResult.error || repaymentResult.error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل ملخص السلف أو السداد." });
      const people = new Map((peopleResult.data ?? []).map((row) => [Number(row.id), row]));
      const repayments = new Map<number, Array<Record<string, unknown>>>();
      for (const payment of repaymentResult.data ?? []) {
        const key = Number(payment.adjustment_id);
        const rows = repayments.get(key) ?? [];
        rows.push({
          id: Number(payment.id), amount: String(payment.amount), repaymentMethod: payment.repayment_method,
          companyAccountId: payment.company_account_id === null ? null : Number(payment.company_account_id),
          accountTransactionId: null, payrollRunId: payment.payroll_run_id === null ? null : Number(payment.payroll_run_id),
          paymentDate: payment.payment_date, referenceNo: null, notes: null, createdByUserId: null,
          createdAt: new Date(payment.created_at),
        });
        repayments.set(key, rows);
      }
      return (data ?? []).flatMap((row) => {
        const person = people.get(Number(row.employee_id));
        if (!person) return [];
        return [{
          adjustment: {
            id: Number(row.id), tenantId: Number(row.tenant_id), employeeId: Number(row.employee_id),
            siteId: Number(row.site_id), adjustmentType: "advance", advanceKind: row.advance_kind,
            monthlyDeduction: row.monthly_deduction === null ? null : String(row.monthly_deduction),
            amount: String(row.amount), remainingAmount: String(row.remaining_amount), reason: null,
            status: row.status, createdByUserId: null, createdAt: new Date(row.created_at), updatedAt: new Date(row.updated_at),
          },
          employee: {
            id: Number(person.id), tenantId: Number(person.tenant_id),
            siteId: person.site_id === null ? null : Number(person.site_id), fullName: person.full_name,
            jobTitle: person.job_title, employmentStatus: person.employment_status,
          },
          repayments: repayments.get(Number(row.id)) ?? [],
        }];
      });
    }),
    listEmployeeAdvances: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(),
      status: z.enum(["open", "settled", "cancelled"]).optional(),
      advanceKind: z.enum(["salary_advance", "employee_loan"]).optional(),
      employeeId: z.number().int().positive().optional(),
    })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "manageExpenses");
      let query = supabaseAdmin().from("employee_adjustments")
        .select("id,tenant_id,employee_id,site_id,adjustment_type,advance_kind,monthly_deduction,amount,remaining_amount,reason,status,disbursement_account_id,disbursement_transaction_id,disbursed_at,created_by_user_id,created_at,updated_at")
        .eq("tenant_id", access.tenantId).eq("site_id", input.siteId).eq("adjustment_type", "advance");
      if (input.status) query = query.eq("status", input.status);
      if (input.advanceKind) query = query.eq("advance_kind", input.advanceKind);
      if (input.employeeId) query = query.eq("employee_id", input.employeeId);
      const { data, error } = await query.order("created_at", { ascending: false }).limit(500);
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل سجل السلف والديون." });
      const ids = Array.from(new Set((data ?? []).map((row) => Number(row.employee_id))));
      const adjustmentIds = Array.from(new Set((data ?? []).map((row) => Number(row.id))));
      const [peopleResult, repaymentResult] = await Promise.all([
        ids.length ? supabaseAdmin().from("employees").select("id,tenant_id,site_id,linked_user_id,full_name,identity_no,phone,job_title,employment_status,contract_type,base_wage,hire_date,notes,created_at,updated_at").eq("tenant_id", access.tenantId).in("id", ids) : Promise.resolve({ data: [], error: null }),
        adjustmentIds.length ? supabaseAdmin().from("employee_adjustment_repayments").select("id,tenant_id,adjustment_id,repayment_method,amount,company_account_id,account_transaction_id,payroll_run_id,payment_date,reference_no,notes,operation_key,created_by_user_id,created_at").eq("tenant_id", access.tenantId).in("adjustment_id", adjustmentIds).order("payment_date", { ascending: false }).limit(2000) : Promise.resolve({ data: [], error: null }),
      ]);
      if (peopleResult.error || repaymentResult.error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل تفاصيل الموظفين أو سداد السلف." });
      const people = new Map((peopleResult.data ?? []).map((person) => [Number(person.id), person]));
      type EmployeeAdvanceRepayment = {
        id: number; amount: string; repaymentMethod: string; companyAccountId: number | null;
        accountTransactionId: number | null; payrollRunId: number | null; paymentDate: string;
        referenceNo: string | null; notes: string | null; createdByUserId: number; createdAt: Date;
      };
      const repaymentsByAdjustment = new Map<number, EmployeeAdvanceRepayment[]>();
      for (const payment of repaymentResult.data ?? []) {
        const adjustmentId = Number(payment.adjustment_id);
        const entries = repaymentsByAdjustment.get(adjustmentId) ?? [];
        entries.push({
          id: Number(payment.id), amount: String(payment.amount), repaymentMethod: payment.repayment_method,
          companyAccountId: payment.company_account_id === null ? null : Number(payment.company_account_id),
          accountTransactionId: payment.account_transaction_id === null ? null : Number(payment.account_transaction_id),
          payrollRunId: payment.payroll_run_id === null ? null : Number(payment.payroll_run_id),
          paymentDate: payment.payment_date, referenceNo: payment.reference_no, notes: payment.notes,
          createdByUserId: Number(payment.created_by_user_id), createdAt: new Date(payment.created_at),
        });
        repaymentsByAdjustment.set(adjustmentId, entries);
      }
      return (data ?? []).flatMap((row) => {
        const employee = people.get(Number(row.employee_id));
        if (!employee) return [];
        return [{
          adjustment: {
            id: Number(row.id), tenantId: Number(row.tenant_id), employeeId: Number(row.employee_id),
            siteId: row.site_id === null ? null : Number(row.site_id), adjustmentType: row.adjustment_type,
            advanceKind: row.advance_kind, monthlyDeduction: row.monthly_deduction === null ? null : String(row.monthly_deduction),
            amount: String(row.amount), remainingAmount: String(row.remaining_amount), reason: row.reason, status: row.status,
            disbursementAccountId: row.disbursement_account_id === null ? null : Number(row.disbursement_account_id),
            disbursementTransactionId: row.disbursement_transaction_id === null ? null : Number(row.disbursement_transaction_id),
            disbursedAt: row.disbursed_at ? new Date(row.disbursed_at) : null,
            createdByUserId: Number(row.created_by_user_id), createdAt: new Date(row.created_at), updatedAt: new Date(row.updated_at),
          },
          employee: {
            id: Number(employee.id), fullName: employee.full_name, phone: employee.phone,
            jobTitle: employee.job_title, employmentStatus: employee.employment_status,
          },
          repayments: repaymentsByAdjustment.get(Number(row.id)) ?? [],
        }];
      });
    }),
    issueEmployeeAdvance: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(), employeeId: z.number().int().positive(),
      advanceKind: z.enum(["salary_advance", "employee_loan"]),
      amount: z.number().positive().max(100000000),
      monthlyDeduction: z.number().positive().max(100000000).optional(),
      accountId: z.number().int().positive(),
      paymentDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
      reason: z.string().trim().min(3).max(255),
      operationKey: z.string().uuid(),
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "accountant"], "manageExpenses");
      if (input.advanceKind === "employee_loan" && (!input.monthlyDeduction || input.monthlyDeduction > input.amount)) {
        throw new TRPCError({ code: "BAD_REQUEST", message: "حدد قسطًا شهريًا موجبًا لا يتجاوز أصل الدين." });
      }
      if (input.advanceKind === "salary_advance" && input.monthlyDeduction !== undefined) {
        throw new TRPCError({ code: "BAD_REQUEST", message: "السلفة على الراتب تُسترد تلقائيًا من أقرب كشف راتب؛ لا يلزم قسط يدوي." });
      }
      const { data, error } = await supabaseAdmin().rpc("powerhub_issue_employee_advance", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id,
        p_employee_id: input.employeeId, p_advance_kind: input.advanceKind, p_amount: input.amount,
        p_monthly_deduction: input.monthlyDeduction ?? null, p_account_id: input.accountId,
        p_payment_date: input.paymentDate, p_reason: input.reason.trim(), p_operation_key: input.operationKey,
      });
      const result = (data as Array<{ adjustment_id: number | string; account_transaction_id: number | string; remaining_amount: number | string; replayed: boolean }> | null)?.[0];
      if (!error && result?.adjustment_id) return { id: Number(result.adjustment_id), accountTransactionId: Number(result.account_transaction_id), remainingAmount: Number(result.remaining_amount), replayed: Boolean(result.replayed) };
      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (errorText.includes("EMPLOYEE_OUT_OF_SCOPE") || errorText.includes("EMPLOYEE_INACTIVE")) throw new TRPCError({ code: "NOT_FOUND", message: "الموظف غير نشط أو غير تابع للفرع المحدد." });
      if (errorText.includes("COMPANY_ACCOUNT_NOT_FOUND") || errorText.includes("COMPANY_ACCOUNT_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "حساب الصرف غير متاح لهذا الفرع." });
      if (errorText.includes("INSUFFICIENT_ACCOUNT_BALANCE")) throw new TRPCError({ code: "BAD_REQUEST", message: "رصيد حساب الصرف لا يكفي للمبلغ المطلوب." });
      if (errorText.includes("FINANCIAL_PERIOD_LOCKED")) throw new TRPCError({ code: "FORBIDDEN", message: "الفترة المالية مقفلة؛ لا يمكن صرف السلفة خلالها." });
      if (errorText.includes("IDEMPOTENCY_KEY_REUSED")) throw new TRPCError({ code: "CONFLICT", message: "مفتاح العملية مستخدم لبيانات مختلفة. أنشئ محاولة جديدة بعد مراجعة السجل." });
      if (errorText.includes("INVALID_EMPLOYEE_ADVANCE_INPUT")) throw new TRPCError({ code: "BAD_REQUEST", message: "بيانات السلفة أو الدين غير صحيحة." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تسجيل وصرف السلفة في Supabase." });
    }),
    repayEmployeeAdvance: protectedProcedure.input(z.object({
      siteId: z.number().int().positive(), adjustmentId: z.number().int().positive(),
      accountId: z.number().int().positive(), amount: z.number().positive().max(100000000),
      paymentDate: z.string().regex(/^\d{4}-\d{2}-\d{2}$/),
      referenceNo: z.string().trim().max(100).optional(), notes: z.string().trim().max(500).optional(),
      operationKey: z.string().uuid(),
    })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "accountant"], "manageExpenses");
      const { data, error } = await supabaseAdmin().rpc("powerhub_repay_employee_advance", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id,
        p_adjustment_id: input.adjustmentId, p_account_id: input.accountId, p_amount: input.amount,
        p_payment_date: input.paymentDate, p_reference_no: input.referenceNo?.trim() || null,
        p_notes: input.notes?.trim() || null, p_operation_key: input.operationKey,
      });
      const result = (data as Array<{ repayment_id: number | string; adjustment_id: number | string; remaining_amount: number | string; account_transaction_id: number | string; replayed: boolean }> | null)?.[0];
      if (!error && result?.repayment_id) return { id: Number(result.repayment_id), adjustmentId: Number(result.adjustment_id), remainingAmount: Number(result.remaining_amount), accountTransactionId: Number(result.account_transaction_id), replayed: Boolean(result.replayed) };
      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (errorText.includes("ADVANCE_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "السلفة أو الدين غير موجود ضمن الفرع." });
      if (errorText.includes("REPAYMENT_EXCEEDS_REMAINING")) throw new TRPCError({ code: "BAD_REQUEST", message: "مبلغ السداد أكبر من الرصيد المتبقي." });
      if (errorText.includes("ADVANCE_BALANCE_RESERVED")) throw new TRPCError({ code: "CONFLICT", message: "لا يمكن سداد هذا المبلغ الآن؛ يوجد جزء من الرصيد محجوز في كشف راتب مفتوح. راجع الكشف أو ألغِه قبل المتابعة." });
      if (errorText.includes("COMPANY_ACCOUNT_NOT_FOUND") || errorText.includes("COMPANY_ACCOUNT_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "حساب الإيداع غير متاح لهذا الفرع." });
      if (errorText.includes("FINANCIAL_PERIOD_LOCKED")) throw new TRPCError({ code: "FORBIDDEN", message: "الفترة المالية مقفلة؛ لا يمكن تسجيل السداد خلالها." });
      if (errorText.includes("IDEMPOTENCY_KEY_REUSED")) throw new TRPCError({ code: "CONFLICT", message: "مفتاح السداد مستخدم لبيانات مختلفة. راجع السجل قبل إعادة المحاولة." });
      if (errorText.includes("INVALID_ADVANCE_REPAYMENT")) throw new TRPCError({ code: "BAD_REQUEST", message: "بيانات السداد غير صحيحة." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تسجيل سداد السلفة أو الدين." });
    }),
    getPayrollDetails: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), payrollRunId: z.number().int().positive() })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "accountant"], "managePayroll");
      const { data: run, error: runError } = await supabaseAdmin().from("payroll_runs").select("id").eq("tenant_id", access.tenantId).eq("site_id", input.siteId).eq("id", input.payrollRunId).maybeSingle();
      if (runError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من كشف الراتب في Supabase." });
      if (!run) return [];
      const { data: items, error: itemsError } = await supabaseAdmin().from("payroll_items").select("id, payroll_run_id, employee_id, base_amount, extra_amount, advance_deduction, other_deduction, net_amount, notes").eq("payroll_run_id", input.payrollRunId).limit(500);
      if (itemsError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل بنود كشف الراتب من Supabase." });
      const employeeIds = Array.from(new Set((items ?? []).map((item) => Number(item.employee_id))));
      const { data: people, error: peopleError } = employeeIds.length ? await supabaseAdmin().from("employees").select("id, full_name, job_title").eq("tenant_id", access.tenantId).in("id", employeeIds) : { data: [], error: null };
      if (peopleError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل موظفي كشف الراتب من Supabase." });
      const peopleById = new Map((people ?? []).map((employee) => [Number(employee.id), employee]));
      return (items ?? []).flatMap((item) => {
        const employee = peopleById.get(Number(item.employee_id));
        return employee ? [{ item: { id: Number(item.id), payrollRunId: Number(item.payroll_run_id), employeeId: Number(item.employee_id), baseAmount: String(item.base_amount), extraAmount: String(item.extra_amount), advanceDeduction: String(item.advance_deduction), otherDeduction: String(item.other_deduction), netAmount: String(item.net_amount), notes: item.notes }, employee: { id: Number(employee.id), fullName: employee.full_name, jobTitle: employee.job_title } }] : [];
      }).sort((left, right) => left.employee.fullName.localeCompare(right.employee.fullName, "ar"));
    }),
    offlinePayrollRuns: protectedProcedure.input(z.object({ siteId: z.number().int().positive() })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "accountant"], "managePayroll");
      const { data, error } = await supabaseAdmin().from("payroll_runs")
        .select("id,tenant_id,site_id,period,status,total_gross,total_deductions,total_net,paid_at,created_at,updated_at")
        .eq("tenant_id", access.tenantId).or(`site_id.eq.${input.siteId},site_id.is.null`)
        .order("period", { ascending: false }).limit(120);
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل ملخص كشوف الرواتب الآمن." });
      return (data ?? []).map((row) => ({
        id: Number(row.id), tenantId: Number(row.tenant_id), siteId: row.site_id === null ? null : Number(row.site_id),
        period: row.period, status: row.status, totalGross: String(row.total_gross),
        totalDeductions: String(row.total_deductions), totalNet: String(row.total_net),
        paidAt: row.paid_at ? new Date(row.paid_at) : null, createdAt: new Date(row.created_at), updatedAt: new Date(row.updated_at),
      }));
    }),
    listPayrollRuns: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), period: z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/).optional() })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "accountant"], "managePayroll");
      let query = supabaseAdmin().from("payroll_runs").select("id, tenant_id, site_id, period, status, total_gross, total_deductions, total_net, paid_from_account_id, approved_by_user_id, paid_at, created_by_user_id, created_at, updated_at").eq("tenant_id", access.tenantId).or(`site_id.eq.${input.siteId},site_id.is.null`);
      if (input.period) query = query.eq("period", input.period);
      const { data, error } = await query.order("period", { ascending: false }).limit(120);
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل كشوف الرواتب من Supabase." });
      return (data ?? []).map((run) => ({
        id: Number(run.id), tenantId: Number(run.tenant_id), siteId: run.site_id === null ? null : Number(run.site_id), period: run.period, status: run.status,
        totalGross: String(run.total_gross), totalDeductions: String(run.total_deductions), totalNet: String(run.total_net), paidFromAccountId: run.paid_from_account_id === null ? null : Number(run.paid_from_account_id), approvedByUserId: run.approved_by_user_id === null ? null : Number(run.approved_by_user_id), paidAt: run.paid_at ? new Date(run.paid_at) : null, createdByUserId: Number(run.created_by_user_id), createdAt: new Date(run.created_at), updatedAt: new Date(run.updated_at),
      }));
    }),
    createPayrollDraft: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), period: z.string().regex(/^\d{4}-(0[1-9]|1[0-2])$/), items: z.array(z.object({ employeeId: z.number().int().positive(), extraAmount: z.number().min(0).default(0), advanceDeduction: z.number().min(0).default(0), otherDeduction: z.number().min(0).default(0), notes: z.string().trim().max(500).optional() })).min(1) })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "accountant"], "managePayroll");
      const { data, error } = await supabaseAdmin().rpc("powerhub_create_payroll_draft", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_period: input.period,
        p_items: input.items.map((item) => ({ employee_id: item.employeeId, extra_amount: item.extraAmount, advance_deduction: item.advanceDeduction, other_deduction: item.otherDeduction, notes: item.notes ?? null })),
      });
      const result = (data as Array<{ payroll_run_id: number | string; total_net: number | string }> | null)?.[0];
      if (!error && result?.payroll_run_id) return { id: Number(result.payroll_run_id), totalNet: Number(result.total_net) };
      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (errorText.includes("SITE_OUT_OF_SCOPE")) throw new TRPCError({ code: "FORBIDDEN", message: "الفرع غير تابع لمساحة الشركة." });
      if (errorText.includes("FINANCIAL_PERIOD_LOCKED")) throw new TRPCError({ code: "FORBIDDEN", message: "الفترة المالية مقفلة؛ لا يمكن إنشاء مسودة رواتب ضمنها." });
      if (errorText.includes("EMPLOYEE_OUT_OF_SCOPE_OR_INACTIVE")) throw new TRPCError({ code: "BAD_REQUEST", message: "توجد موظفة أو موظف غير نشط أو خارج الفرع المحدد." });
      if (errorText.includes("NEGATIVE_PAYROLL_NET")) throw new TRPCError({ code: "BAD_REQUEST", message: "لا يمكن أن يكون صافي راتب الموظف سالباً." });
      if (errorText.includes("PAYROLL_ADVANCE_DISBURSEMENT_OR_ALLOCATION_INVALID")) throw new TRPCError({ code: "CONFLICT", message: "لا يمكن احتساب خصم سلفة لم يُثبت صرفها أو لا تتطابق مع حركة الصرف والمبلغ. راجع سجل سلف الموظف قبل إنشاء الكشف." });
      if (errorText.includes("PAYROLL_PERIOD_ALREADY_EXISTS")) throw new TRPCError({ code: "CONFLICT", message: "يوجد كشف رواتب لهذه الفترة والفرع بالفعل." });
      if (errorText.includes("PAYROLL_OPEN_RUN_EXISTS")) throw new TRPCError({ code: "CONFLICT", message: "يوجد كشف رواتب غير مسدد لهذا الفرع. اعتمده وصرفه أو ألغِ المسودة أولاً لتحرير حجوزات السلف." });
      if (errorText.includes("DUPLICATE_PAYROLL_EMPLOYEE") || errorText.includes("INVALID_PAYROLL_DRAFT_INPUT")) throw new TRPCError({ code: "BAD_REQUEST", message: "بيانات مسودة الرواتب غير صحيحة." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر إنشاء مسودة الرواتب في Supabase." });
    }),
    cancelPayrollDraft: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), payrollRunId: z.number().int().positive() })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "accountant"], "managePayroll");
      const { data, error } = await supabaseAdmin().rpc("powerhub_cancel_payroll_draft", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_payroll_run_id: input.payrollRunId,
      });
      const result = (data as Array<{ payroll_run_id: number | string; cancelled: boolean }> | null)?.[0];
      if (!error && result?.payroll_run_id) return { success: true, replayed: Boolean(result.cancelled) };
      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (errorText.includes("PAYROLL_RUN_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "مسودة الرواتب غير موجودة ضمن الفرع." });
      if (errorText.includes("PAYROLL_RUN_NOT_DRAFT")) throw new TRPCError({ code: "BAD_REQUEST", message: "يمكن إلغاء المسودة فقط قبل الاعتماد؛ لا يمكن إلغاء كشف معتمد أو مصروف." });
      if (errorText.includes("FINANCIAL_PERIOD_LOCKED")) throw new TRPCError({ code: "FORBIDDEN", message: "الفترة المالية مقفلة؛ لا يمكن إلغاء مسودة الرواتب." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر إلغاء مسودة الرواتب في Supabase." });
    }),
    approvePayroll: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), payrollRunId: z.number().int().positive() })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "accountant"], "managePayroll");
      const { data, error } = await supabaseAdmin().rpc("powerhub_approve_payroll", { p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_payroll_run_id: input.payrollRunId });
      const result = (data as Array<{ payroll_run_id: number | string }> | null)?.[0];
      if (!error && result?.payroll_run_id) return { success: true };
      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (errorText.includes("PAYROLL_RUN_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "مسودة الراتب غير موجودة." });
      if (errorText.includes("PAYROLL_APPROVER_SAME_AS_CREATOR")) throw new TRPCError({ code: "FORBIDDEN", message: "لا يجوز اعتماد كشف رواتب أنشأته بنفسك؛ يجب أن يعتمده مسؤول آخر." });
      if (errorText.includes("PAYROLL_APPROVER_OUT_OF_TENANT") || errorText.includes("PAYROLL_APPROVAL_INVALID_SCOPE")) throw new TRPCError({ code: "FORBIDDEN", message: "حساب الاعتماد ليس مخولاً ضمن المستأجر والفرع." });
      if (errorText.includes("PAYROLL_APPROVAL_REPLAY_CONFLICT")) throw new TRPCError({ code: "CONFLICT", message: "سبق اعتماد كشف الرواتب بواسطة مسؤول مختلف، ولا يمكن تغيير جهة الاعتماد." });
      if (errorText.includes("PAYROLL_RUN_NOT_DRAFT")) throw new TRPCError({ code: "BAD_REQUEST", message: "لا يمكن اعتماد مسودة ليست في حالة مسودة." });
      if (errorText.includes("PAYROLL_ADVANCE_DISBURSEMENT_OR_ALLOCATION_INVALID")) throw new TRPCError({ code: "CONFLICT", message: "لا يمكن اعتماد كشف الرواتب: توجد سلفة مخصومة لم يتم إثبات صرفها أو تطابقها مع حركة الحساب. راجع السلف أولاً." });
      if (errorText.includes("FINANCIAL_PERIOD_LOCKED")) throw new TRPCError({ code: "FORBIDDEN", message: "الفترة المالية مقفلة؛ لا يمكن اعتماد كشف الرواتب ضمنها." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر اعتماد كشف الرواتب في Supabase." });
    }),
    payPayroll: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), payrollRunId: z.number().int().positive(), accountId: z.number().int().positive() })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "accountant"], "managePayroll");
      const { data, error } = await supabaseAdmin().rpc("powerhub_pay_payroll", { p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_payroll_run_id: input.payrollRunId, p_account_id: input.accountId });
      const result = (data as Array<{ payroll_run_id: number | string }> | null)?.[0];
      if (!error && result?.payroll_run_id) return { success: true };
      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (errorText.includes("PAYROLL_RUN_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "كشف الراتب غير موجود." });
      if (errorText.includes("PAYROLL_RUN_NOT_APPROVED")) throw new TRPCError({ code: "BAD_REQUEST", message: "يجب اعتماد كشف الراتب قبل صرفه." });
      if (errorText.includes("COMPANY_ACCOUNT_NOT_FOUND")) throw new TRPCError({ code: "NOT_FOUND", message: "حساب الصرف غير موجود ضمن مساحة الشركة." });
      if (errorText.includes("COMPANY_ACCOUNT_OUT_OF_SCOPE")) throw new TRPCError({ code: "FORBIDDEN", message: "حساب الصرف غير مربوط بالفرع المحدد." });
      if (errorText.includes("INSUFFICIENT_ACCOUNT_BALANCE")) throw new TRPCError({ code: "BAD_REQUEST", message: "رصيد حساب الصرف لا يكفي لصرف كشف الرواتب." });
      if (errorText.includes("FINANCIAL_PERIOD_LOCKED")) throw new TRPCError({ code: "FORBIDDEN", message: "الفترة المالية مقفلة؛ لا يمكن صرف الرواتب ضمنها." });
      if (errorText.includes("ADVANCE_ALLOCATION_CONFLICT")) throw new TRPCError({ code: "CONFLICT", message: "تعارض في حجز السلف؛ راجع كشف الرواتب قبل الصرف." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر صرف كشف الرواتب في Supabase." });
    }),
    updateEmployee: protectedProcedure.input(z.object({ siteId: z.number().int().positive(), employeeId: z.number().int().positive(), fullName: z.string().trim().min(2).max(180).optional(), identityNo: z.string().trim().max(80).nullable().optional(), phone: z.string().trim().max(40).nullable().optional(), jobTitle: z.enum(["accountant", "collector", "technician", "worker", "supervisor", "other"]).optional(), employmentStatus: z.enum(["active", "suspended", "ended"]).optional(), contractType: z.enum(["daily", "monthly", "collection_percentage"]).optional(), baseWage: z.number().min(0).max(100000000).optional(), hireDate: z.string().nullable().optional(), notes: z.string().trim().max(2000).nullable().optional() })).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageTeam");
      if (input.hireDate) { const hireDate = new Date(input.hireDate); if (Number.isNaN(hireDate.getTime())) throw new TRPCError({ code: "BAD_REQUEST", message: "تاريخ التعيين غير صحيح." }); }
      const patch = Object.fromEntries(Object.entries({ fullName: input.fullName, identityNo: input.identityNo, phone: input.phone, jobTitle: input.jobTitle, employmentStatus: input.employmentStatus, contractType: input.contractType, baseWage: input.baseWage, hireDate: input.hireDate, notes: input.notes }).filter(([, value]) => value !== undefined));
      const { data, error } = await supabaseAdmin().rpc("powerhub_update_employee", { p_tenant_id: access.tenantId, p_site_id: input.siteId, p_user_id: ctx.user.id, p_employee_id: input.employeeId, p_patch: patch });
      const result = (data as Array<{ employee_id: number | string }> | null)?.[0];
      if (!error && result?.employee_id) return { success: true };
      const errorText = `${error?.code ?? ""} ${error?.message ?? ""}`;
      if (errorText.includes("EMPLOYEE_OUT_OF_SCOPE")) throw new TRPCError({ code: "NOT_FOUND", message: "الموظف غير موجود ضمن نطاقك." });
      if (errorText.includes("INVALID_EMPLOYEE_PATCH") || errorText.includes("invalid input syntax for type date")) throw new TRPCError({ code: "BAD_REQUEST", message: "بيانات تعديل الموظف غير صحيحة." });
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تعديل الموظف في Supabase." });
    }),
  }),
  audit: router({
    list: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"], "viewAudit");
      const { data, error } = await supabaseAdmin().from("audit_logs")
        .select("id, tenant_id, site_id, user_id, actor_platform_role, actor_tenant_role, entity_type, entity_id, action, before_data, after_data, metadata, created_at")
        .eq("tenant_id", access.tenantId)
        .eq("site_id", input.siteId)
        .order("created_at", { ascending: false })
        .limit(100);
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل سجل التدقيق من Supabase." });
      return (data ?? []).map((entry) => ({
        id: Number(entry.id), tenantId: Number(entry.tenant_id), siteId: Number(entry.site_id),
        userId: entry.user_id === null ? null : Number(entry.user_id), actorPlatformRole: entry.actor_platform_role,
        actorTenantRole: entry.actor_tenant_role, entityType: entry.entity_type, entityId: entry.entity_id,
        action: entry.action, beforeData: entry.before_data, afterData: entry.after_data, metadata: entry.metadata,
        createdAt: new Date(entry.created_at),
      }));
    }),
  }),
  mobileSync: router({
    summary: protectedProcedure.input(mobileSyncSummaryInput).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"], "viewAudit");
      const from = input.from ? new Date(input.from) : new Date(Date.now() - 24 * 60 * 60 * 1000);
      const to = input.to ? new Date(input.to) : new Date();
      let query = supabaseAdmin().from("mobile_sync_events")
        .select("user_id, status, synced_count, retryable_count, needs_review_count, occurred_at")
        .eq("tenant_id", access.tenantId).eq("site_id", input.siteId)
        .gte("occurred_at", from.toISOString()).lte("occurred_at", to.toISOString());
      // Keep KPI scope identical to the selected technician filter used by the
      // events list and the reading-details table; otherwise a branch-wide count
      // can show 3 while the detail table is correctly filtered to another user.
      if (input.userId) query = query.eq("user_id", input.userId);
      const { data, error } = await query;
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل ملخص المزامنة الميدانية من Supabase." });
      const rows = data ?? [];
      const lastEventAt = rows.reduce<string | null>((latest, row) => !latest || row.occurred_at > latest ? row.occurred_at : latest, null);
      return {
        cycles: rows.length,
        syncedReadings: rows.reduce((total, row) => total + Number(row.synced_count ?? 0), 0),
        retryableReadings: rows.reduce((total, row) => total + Number(row.retryable_count ?? 0), 0),
        needsReviewReadings: rows.reduce((total, row) => total + Number(row.needs_review_count ?? 0), 0),
        failedEvents: rows.filter((row) => row.status === "failed" || row.status === "needs_review").length,
        activeTechnicians: new Set(rows.map((row) => Number(row.user_id))).size,
        lastEventAt: lastEventAt ? new Date(lastEventAt) : null,
      };
    }),
    list: protectedProcedure.input(siteScoped.extend({ status: z.enum(["success", "partial", "retryable", "needs_review", "failed"]).optional(), userId: z.number().int().positive().optional(), from: z.string().datetime().optional(), to: z.string().datetime().optional(), page: z.number().int().min(1).default(1), pageSize: z.number().int().min(10).max(100).default(25) })).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"], "viewAudit");
      let query = supabaseAdmin().from("mobile_sync_events")
        .select("id, user_id, event_type, status, synced_count, retryable_count, needs_review_count, error_code, error_message, app_version, device_label, occurred_at")
        .eq("tenant_id", access.tenantId).eq("site_id", input.siteId);
      if (input.status) query = query.eq("status", input.status);
      if (input.userId) query = query.eq("user_id", input.userId);
      if (input.from) query = query.gte("occurred_at", input.from);
      if (input.to) query = query.lte("occurred_at", input.to);
      const { data, error } = await query.order("occurred_at", { ascending: false }).range((input.page - 1) * input.pageSize, input.page * input.pageSize - 1);
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل أحداث المزامنة الميدانية من Supabase." });
      const userIds = Array.from(new Set((data ?? []).map((row) => Number(row.user_id))));
      const { data: usersData, error: usersError } = userIds.length ? await supabaseAdmin().from("users").select("id, name, email").in("id", userIds) : { data: [], error: null };
      if (usersError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل منفذي المزامنة من Supabase." });
      const usersById = new Map((usersData ?? []).map((user) => [Number(user.id), user]));
      return (data ?? []).map((row) => {
        const user = usersById.get(Number(row.user_id));
        return {
          id: Number(row.id), eventType: row.event_type as "sync_cycle" | "sync_error", status: row.status as "success" | "partial" | "retryable" | "needs_review" | "failed", syncedCount: Number(row.synced_count), retryableCount: Number(row.retryable_count), needsReviewCount: Number(row.needs_review_count),
          errorCode: row.error_code, errorMessage: row.error_message, appVersion: row.app_version, deviceLabel: row.device_label, occurredAt: new Date(row.occurred_at),
          userId: Number(row.user_id), userName: user?.name ?? null, userEmail: user?.email ?? null,
        };
      });
    }),
    readings: protectedProcedure.input(mobileSyncReadingsInput).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"], "viewAudit");
      let auditQuery = supabaseAdmin().from("audit_logs")
        .select("entity_id, user_id, created_at")
        .eq("tenant_id", access.tenantId).eq("site_id", input.siteId)
        .in("entity_type", ["meter_reading", "subscriber_reading"]).eq("action", "mobile_create");
      if (input.userId) auditQuery = auditQuery.eq("user_id", input.userId);
      if (input.from) auditQuery = auditQuery.gte("created_at", input.from);
      if (input.to) auditQuery = auditQuery.lte("created_at", input.to);
      const { data: auditRows, error: auditError } = await auditQuery.order("created_at", { ascending: false }).order("id", { ascending: false }).range((input.page - 1) * input.pageSize, input.page * input.pageSize - 1);
      if (auditError || !Array.isArray(auditRows)) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل تدقيق القراءات الميدانية من Supabase." });
      const readingIds = mobileSyncPageIds((auditRows ?? []).map((row) => row.entity_id));
      if (!readingIds.length) return [];
      const readingsResult = await supabaseAdmin().from("meter_readings")
        .select("id, version_no, subscriber_id, previous_reading_value, reading_value, reading_at, status")
        .eq("tenant_id", access.tenantId).in("id", readingIds);
      if (readingsResult.error || !Array.isArray(readingsResult.data)) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل تفاصيل القراءات الميدانية من Supabase." });
      const subscriberIds = mobileSyncPageIds(readingsResult.data.map(reading => reading.subscriber_id));
      if (!subscriberIds.length) return [];
      // A branch can contain more rows than the PostgREST default response
      // limit. Load only subscribers referenced by this bounded reading page.
      const subscribersResult = await supabaseAdmin().from("subscribers")
        .select("id, full_name, subscriber_no").eq("tenant_id", access.tenantId)
        .eq("site_id", input.siteId).in("id", subscriberIds);
      if (subscribersResult.error || !Array.isArray(subscribersResult.data)) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل تفاصيل القراءات الميدانية من Supabase." });
      const readingsById = new Map((readingsResult.data ?? []).map((reading) => [Number(reading.id), reading]));
      const subscribersById = new Map((subscribersResult.data ?? []).map((subscriber) => [Number(subscriber.id), subscriber]));
      return (auditRows ?? []).flatMap((audit) => {
        const reading = readingsById.get(Number(audit.entity_id));
        const subscriber = reading ? subscribersById.get(Number(reading.subscriber_id)) : undefined;
        return reading && subscriber ? [{
          id: Number(reading.id), versionNo: Number(reading.version_no), subscriberName: subscriber.full_name, subscriberNo: subscriber.subscriber_no,
          previousReading: Number(reading.previous_reading_value), currentReading: Number(reading.reading_value), readingAt: new Date(reading.reading_at),
          syncedAt: new Date(audit.created_at), status: reading.status, userId: audit.user_id === null ? null : Number(audit.user_id),
        }] : [];
      });
    }),
    readingDetail: protectedProcedure.input(mobileSyncReadingDetailInput).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"], "viewAudit");
      const { data: audit, error: auditError } = await supabaseAdmin().from("audit_logs")
        .select("user_id, created_at").eq("tenant_id", access.tenantId).eq("site_id", input.siteId)
        .in("entity_type", ["meter_reading", "subscriber_reading"]).eq("action", "mobile_create").eq("entity_id", String(input.readingId)).order("created_at", { ascending: false }).limit(1).maybeSingle();
      if (auditError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من مصدر القراءة الميدانية في Supabase." });
      if (!audit || audit.user_id === null) throw new TRPCError({ code: "NOT_FOUND", message: "القراءة الميدانية غير موجودة ضمن الفرع المحدد." });
      const { data: reading, error: readingError } = await supabaseAdmin().from("meter_readings")
        .select("id, version_no, subscriber_id, previous_reading_value, reading_value, consumption_kwh, reading_at, status, capture_method, notes")
        .eq("tenant_id", access.tenantId).eq("id", input.readingId).maybeSingle();
      if (readingError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل القراءة الميدانية من Supabase." });
      if (!reading) throw new TRPCError({ code: "NOT_FOUND", message: "القراءة الميدانية غير موجودة ضمن الفرع المحدد." });
      const [subscriberResult, technicianResult] = await Promise.all([
        supabaseAdmin().from("subscribers").select("id, full_name, subscriber_no").eq("tenant_id", access.tenantId).eq("site_id", input.siteId).eq("id", reading.subscriber_id).maybeSingle(),
        supabaseAdmin().from("users").select("name, email").eq("id", audit.user_id).maybeSingle(),
      ]);
      if (subscriberResult.error || technicianResult.error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل تفاصيل القراءة الميدانية من Supabase." });
      if (!subscriberResult.data || !technicianResult.data) throw new TRPCError({ code: "NOT_FOUND", message: "القراءة الميدانية غير موجودة ضمن الفرع المحدد." });
      return {
        id: Number(reading.id), versionNo: Number(reading.version_no), subscriberId: Number(subscriberResult.data.id), subscriberName: subscriberResult.data.full_name, subscriberNo: subscriberResult.data.subscriber_no,
        previousReading: Number(reading.previous_reading_value), currentReading: Number(reading.reading_value), consumptionKwh: Number(reading.consumption_kwh),
        readingAt: new Date(reading.reading_at), syncedAt: new Date(audit.created_at), status: reading.status as "draft" | "pending_review" | "approved" | "rejected", captureMethod: reading.capture_method,
        notes: reading.notes, technicianName: technicianResult.data.name, technicianEmail: technicianResult.data.email,
      };
    }),
    approveAndIssue: approveAndIssueMobileReadingRuntime,
    approveAllAndIssue: protectedProcedure.input(mobileSyncBulkApprovalInput).mutation(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant"], "approveReadings");
      await requireSupabaseSiteRole(ctx.user.id, input.siteId, createRoles, "issueInvoices");

      // Keep each server request bounded to at most 100 approvals, but scan past
      // already-reviewed events so a client can safely process a larger total in
      // sequential batches. Excluded IDs keep failed items from looping forever
      // inside a single multi-batch action.
      const excludedReadingIds = new Set<number>(input.excludeReadingIds ?? []);
      const seenReadingIds = new Set<number>(excludedReadingIds);
      const selectedAuditRows: Array<{ entity_id: string; user_id: number | null; created_at: string }> = [];
      const auditScanPageSize = 500;
      let auditOffset = 0;

      while (selectedAuditRows.length < input.limit) {
        let auditQuery = supabaseAdmin().from("audit_logs")
          .select("entity_id, user_id, created_at")
          .eq("tenant_id", access.tenantId)
          .eq("site_id", input.siteId)
          .in("entity_type", ["meter_reading", "subscriber_reading"])
          .eq("action", "mobile_create");
        if (input.userId) auditQuery = auditQuery.eq("user_id", input.userId);
        if (input.from) auditQuery = auditQuery.gte("created_at", input.from);
        if (input.to) auditQuery = auditQuery.lte("created_at", input.to);
        const { data: pageRows, error: auditError } = await auditQuery
          .order("created_at", { ascending: false })
          .order("id", { ascending: false })
          .range(auditOffset, auditOffset + auditScanPageSize - 1);
        if (auditError || !Array.isArray(pageRows)) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل القراءات المؤهلة للاعتماد الجماعي." });

        const page = pageRows;
        if (!page.length) break;
        auditOffset += page.length;

        const newAuditRows: Array<{ entity_id: string; user_id: number | null; created_at: string }> = [];
        for (const audit of page) {
          const [readingId] = mobileSyncPageIds([audit.entity_id]);
          if (readingId === undefined || seenReadingIds.has(readingId)) continue;
          seenReadingIds.add(readingId);
          newAuditRows.push(audit);
        }

        if (newAuditRows.length) {
          const candidateIds = newAuditRows.map((row) => Number(row.entity_id));
          const { data: candidateReadings, error: candidateError } = await supabaseAdmin().from("meter_readings")
            .select("id, status")
            .eq("tenant_id", access.tenantId)
            .in("id", candidateIds);
          if (candidateError || !Array.isArray(candidateReadings)) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من حالات القراءات قبل الاعتماد الجماعي." });

          const pendingIds = new Set((candidateReadings ?? [])
            .filter((reading) => reading.status === "pending_review")
            .map((reading) => Number(reading.id)));
          for (const audit of newAuditRows) {
            if (!pendingIds.has(Number(audit.entity_id))) continue;
            selectedAuditRows.push(audit);
            if (selectedAuditRows.length >= input.limit) break;
          }
        }

        if (page.length < auditScanPageSize) break;
      }

      const readingIds = selectedAuditRows.map((row) => Number(row.entity_id));
      if (!readingIds.length) {
        return { requested: 0, succeeded: 0, failed: 0, replayed: 0, results: [] as Array<{ readingId: number; status: "succeeded" | "failed" | "replayed"; invoiceNo?: string; error?: string }> };
      }

      const { data: readingRows, error: readingsError } = await supabaseAdmin().from("meter_readings")
        .select("id, subscriber_id, reading_at, status, version_no")
        .eq("tenant_id", access.tenantId)
        .in("id", readingIds);
      if (readingsError || !Array.isArray(readingRows)) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل حالات القراءات للاعتماد الجماعي." });

      const pendingById = new Map((readingRows ?? []).filter((row) => row.status === "pending_review").map((row) => [Number(row.id), row]));
      const results: Array<{ readingId: number; status: "succeeded" | "failed" | "replayed"; invoiceNo?: string; error?: string }> = [];

      for (const readingId of readingIds) {
        const reading = pendingById.get(readingId);
        if (!reading) {
          results.push({ readingId, status: "failed", error: "القراءة لم تعد بانتظار المراجعة أو تمت معالجتها مسبقاً." });
          continue;
        }
        try {
          const result = await executeApproveAndIssueMobileReading({
            tenantId: access.tenantId,
            siteId: input.siteId,
            userId: ctx.user.id,
            readingId,
            baseVersion: Number(reading.version_no),
            sendNow: input.sendNow,
          });
          results.push({ readingId, status: result.alreadyProcessed ? "replayed" : "succeeded", invoiceNo: result.invoiceNo });
        } catch (error) {
          results.push({ readingId, status: "failed", error: error instanceof Error ? error.message : "تعذر اعتماد القراءة وإصدار فاتورتها." });
        }
      }

      return {
        requested: results.length,
        succeeded: results.filter((row) => row.status === "succeeded").length,
        failed: results.filter((row) => row.status === "failed").length,
        replayed: results.filter((row) => row.status === "replayed").length,
        results,
      };
    }),
    technicians: protectedProcedure.input(siteScoped).query(async ({ ctx, input }) => {
      const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner", "manager", "accountant", "viewer"], "viewAudit");
      const { data: profiles, error: profilesError } = await supabaseAdmin().from("staff_profiles").select("user_id")
        .eq("tenant_id", access.tenantId).eq("is_active", true).or(`site_id.eq.${input.siteId},site_id.is.null`);
      if (profilesError) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل تعيينات الفنيين من Supabase." });
      const userIds = Array.from(new Set((profiles ?? []).map((profile) => Number(profile.user_id))));
      if (!userIds.length) return [];
      const { data, error } = await supabaseAdmin().from("users").select("id, name, email").in("id", userIds);
      if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل قائمة الفنيين من Supabase." });
      return (data ?? []).map((user) => ({ id: Number(user.id), name: user.name, email: user.email }));
    }),
  }),
});
