import crypto from "node:crypto";
import { cleanLaunchMessagingBlocked } from "./launch-messaging-admission";
import { TRPCError } from "@trpc/server";
import { z } from "zod";
import { protectedProcedure, router } from "./_core/trpc";
import { supabaseAdmin } from "./supabase-admin";
import { requireSupabaseSiteRole, writeSupabaseAudit } from "./powerhub-supabase";
import { countUnconfirmedNeedsReviewPersistence, countUnpersistedNeedsReview, effectiveNeedsReviewCount, processNotificationById, processNotificationQueueForTenant } from "./notification-worker";
import { renderAutomationTemplate } from "./unified-messaging-template";
import { decimalAmountToMinorUnits, formatPolicyAwareMessageAmount, minorUnitsToAmountString } from "./decimal-money";
import { readAutomationLookupBatches, loadExactAutomationIdentityMap, validateAutomationIdPage, isMatchingPaymentIdentity, hasV2ProducerAttempt, buildAutomaticOccurrenceKey, buildInvoiceOverdueOperationKey, isInvoiceOverdueEligible, isLaterOverdueInvoiceCandidate, subscriberCreatedScanFloor } from "./unified-messaging-automation-policy";
import { normalizeInternationalPhone } from "../shared/phone";
import { logSafeSupabaseWorkerQueryFailure } from "./safe-supabase-worker-error";
import { loadCompleteCampaignStatuses, parseCompleteCampaignRecipientIds, selectCampaignStatusIds, parseCampaignRequestedCount, requireCompleteDispatchBatch, parsePreparedCampaign, planNotificationDispatchBatches } from "./unified-messaging-campaign-status";

const channelSchema = z.enum(["sms", "whatsapp"]);
const sendTypeSchema = z.enum(["manual", "automatic", "scheduled"]);
const scheduleTypeSchema = z.enum(["none", "one_time", "weekly", "every_10_days", "every_15_days", "monthly", "custom"]);
const eventTypeSchema = z.enum(["invoice_issued", "subscriber_created", "invoice_overdue", "payment_received", "service_alert"]);

function asTemplate(row: any) {
  return {
    id: Number(row.id), tenantId: Number(row.tenant_id), name: row.name, description: row.description,
    channel: row.channel, eventType: row.event_type, body: row.body, variables: row.variables ?? [],
    isActive: Boolean(row.is_active), version: Number(row.version), createdBy: row.created_by == null ? null : Number(row.created_by),
    updatedBy: row.updated_by == null ? null : Number(row.updated_by), createdAt: new Date(row.created_at), updatedAt: new Date(row.updated_at),
  };
}

async function loadSubscriberTotalBalances(
  admin: ReturnType<typeof supabaseAdmin>,
  tenantId: number,
  siteId: number,
  subscriberIds: number[],
) {
  const totals = new Map<number, bigint>();
  const uniqueIds = Array.from(new Set(subscriberIds.filter((id) => Number.isSafeInteger(id) && id > 0)));
  for (let offset = 0; offset < uniqueIds.length; offset += 100) {
    const ids = uniqueIds.slice(offset, offset + 100);
    let lastInvoiceId = 0;
    for (;;) {
      const { data, error } = await admin.from("invoices")
        .select("id,subscriber_id,balance_due")
        .eq("tenant_id", tenantId).eq("site_id", siteId)
        .in("subscriber_id", ids).in("status", ["issued", "partially_paid", "overdue"])
        .gt("balance_due", 0).gt("id", lastInvoiceId).order("id", { ascending: true }).limit(500);
      if (error || !Array.isArray(data)) throw new Error("تعذر حساب إجمالي مستحقات المشترك.");
      const nextInvoiceId = validateAutomationIdPage(data, lastInvoiceId);
      for (const invoice of data) {
        const id = Number(invoice.subscriber_id);
        if (!Number.isSafeInteger(id) || !ids.includes(id)) {
          throw new Error("تعذر تأكيد نطاق مستحقات المشترك.");
        }
        let balanceMinorUnits: bigint;
        try {
          balanceMinorUnits = decimalAmountToMinorUnits(invoice.balance_due);
        } catch {
          throw new Error("تعذر حساب إجمالي مستحقات المشترك بسبب قيمة مالية غير صالحة.");
        }
        if (balanceMinorUnits <= 0n) throw new Error("تعذر حساب إجمالي مستحقات المشترك بسبب رصيد غير موجب.");
        totals.set(id, (totals.get(id) ?? 0n) + balanceMinorUnits);
      }
      if (data.length < 500) break;
      lastInvoiceId = nextInvoiceId;
    }
  }
  const formattedTotals = new Map<number, string>();
  for (const [subscriberId, totalMinorUnits] of totals) {
    formattedTotals.set(subscriberId, minorUnitsToAmountString(totalMinorUnits));
  }
  return formattedTotals;
}

type AutomationPageLinkDependencies = { baseUrl?: string; portalLink?: string };

async function prepareAutomationMessage(
  body: string,
  values: Record<string, string | null | undefined>,
  context: { tenantId: number; siteId: number; actorUserId: number; invoiceId: number | null },
  dependencies: AutomationPageLinkDependencies,
) {
  const admin = supabaseAdmin();
  let linkTokenHash: string | null = null;
  let linkTokenPreview: string | null = null;
  const renderedText = await renderAutomationTemplate(body, values, async ({ invoiceLink: needsInvoiceLink, portalLink: needsPortalLink }) => {
    let baseUrl = "";
    if ((needsInvoiceLink && context.invoiceId !== null) || needsPortalLink) {
      if (dependencies.baseUrl === undefined) {
        const base = await admin.rpc("powerhub_public_base_url");
        if (base.error || !base.data) throw new Error("PUBLIC_BASE_URL_NOT_CONFIGURED");
        dependencies.baseUrl = String(base.data);
      }
      baseUrl = dependencies.baseUrl;
    }

    // Resolve read-only dependencies before creating a persistent invoice link.
    let portalLink = "";
    if (needsPortalLink) {
      if (dependencies.portalLink === undefined) {
        const portal = await admin.from("site_portal_settings").select("portal_code")
          .eq("tenant_id", context.tenantId).eq("site_id", context.siteId).maybeSingle();
        if (portal.error) throw new Error("تعذر تحميل إعدادات بوابة المشترك.");
        dependencies.portalLink = portal.data?.portal_code ? baseUrl + "/portal?g=" + portal.data.portal_code : "";
      }
      portalLink = dependencies.portalLink;
    }

    let invoiceLink = "";
    if (needsInvoiceLink && context.invoiceId !== null) {
      const token = crypto.randomBytes(24).toString("base64url");
      linkTokenHash = crypto.createHash("sha256").update(token).digest("hex");
      linkTokenPreview = token.slice(0, 8);
      invoiceLink = baseUrl + "/invoice/" + token;
    }

    return { invoiceLink, portalLink };
  });
  return { renderedText, linkTokenHash, linkTokenPreview };
}

async function getCompleteCampaignRecipientIds(
  admin: ReturnType<typeof supabaseAdmin>, campaignId: number, queued: unknown,
) {
  const recipients = await admin.from("powerhub_message_campaign_recipients").select("notification_id")
    .eq("campaign_id", campaignId);
  if (recipients.error) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر تحميل مستلمي الحملة."});
  try {
    return parseCompleteCampaignRecipientIds(recipients.data, queued);
  } catch {
    throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر تأكيد اكتمال مستلمي الحملة."});
  }
}

async function getCompleteCampaignStatuses(
  admin: ReturnType<typeof supabaseAdmin>, tenantId: number, ids: number[],
) {
  try {
    return await loadCompleteCampaignStatuses(ids, async (ids) => {
      const notifications = await admin.from("notification_messages").select("id,status").eq("tenant_id",tenantId).eq("channel","sms").in("id",ids);
      if (notifications.error) throw new Error("Campaign notification read failed");
      return notifications.data;
    });
  } catch {
    throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر التحقق من حالة رسائل الحملة."});
  }
}

async function getCampaignDeliveryCounts(tenantId: number, siteId: number, campaignId: number) {
  const admin = supabaseAdmin();
  const campaign = await admin.from("powerhub_message_campaigns").select("requested,queued,status")
    .eq("id", campaignId).eq("tenant_id", tenantId).eq("site_id", siteId).maybeSingle();
  if (campaign.error || !campaign.data) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل حالة مستلمي الحملة." });
  const ids = await getCompleteCampaignRecipientIds(admin, campaignId, campaign.data.queued);
  let requested: number;
  try {
    requested = parseCampaignRequestedCount(campaign.data.requested, ids.length);
  } catch {
    throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر التحقق من العدد الأصلي لمستلمي الحملة."});
  }
  const rows = await getCompleteCampaignStatuses(admin, tenantId, ids);
  const count = (statuses:string[]) => rows.filter((r:any) => statuses.includes(String(r.status))).length;
  return {
    requested,
    queued: ids.length,
    submitted: count(["submitted","delivered","read"]),
    failed: count(["failed"]),
    skipped: requested - ids.length,
    pending: count(["pending","queued"]),
    processing: count(["processing"]),
    needsReview: count(["needs_review"]),
    status: String(campaign.data.status ?? "processing"),
  };
}

async function processNotificationIdsInBatches(
  tenantId: number,
  actorUserId: number,
  notificationIds: number[],
  heartbeat?: () => Promise<void>,
) {
  const all: Array<{ notificationId: number; status: "submitted" | "failed" | "skipped" | "needs_review"; providerMessageId?: string | null; error?: string; reviewPersistenceState?: "persisted" | "not_persisted" | "unknown" }> = [];
  const batches = planNotificationDispatchBatches(notificationIds);
  for (const [index, batch] of batches.entries()) {
    const result = await processNotificationQueueForTenant(tenantId, actorUserId, batch);
    all.push(...requireCompleteDispatchBatch(batch, result.results));
    if (heartbeat && index + 1 < batches.length) await heartbeat();
  }
  return {
    requested: notificationIds.length,
    submitted: all.filter((row) => row.status === "submitted").length,
    failed: all.filter((row) => row.status === "failed").length,
    skipped: all.filter((row) => row.status === "skipped").length,
    needsReview: all.filter((row) => row.status === "needs_review").length,
    reviewPersistenceFailed: countUnconfirmedNeedsReviewPersistence(all),
    results: all,
  };
}

async function getPlatformActorId() {
  const { data, error } = await supabaseAdmin().from("users").select("id")
    .eq("account_status", "active").in("platform_role", ["platform_owner", "platform_admin"])
    .order("id", { ascending: true }).limit(1).maybeSingle();
  if (error || !data) throw new Error("لا يوجد منفذ منصة نشط لتشغيل أتمتة المراسلة.");
  return Number(data.id);
}

class AutomationFinalizationUnconfirmed extends Error {}
class AutomationClaimUnconfirmed extends Error {}

async function executeAutomation(automation: any, now: Date, actorUserId: number) {
  const admin = supabaseAdmin();
  const eventType = String(automation.event_type);
  // Invoice-issued messages are enqueued per invoice by the database issuance hook;
  // do not scan subscribers from the periodic automation runner.
  if (eventType === "invoice_issued") return { status: "skipped", requested: 0, queued: 0, failed: 0, skipped: 0 };
  // A run's start timestamp is not a commit watermark. A subscriber inserted
  // before that instant can become visible after the scan finishes. Until a
  // durable subscriber-completion stream is available, keep the activation
  // floor. The database page excludes confirmed prior-occurrence messages.
  // Payment events continue to use their durable v2 completion targets.
  const subscriberScanFloor = eventType === "subscriber_created"
    ? subscriberCreatedScanFloor(automation.created_at)
    : null;

  let occ: { due: boolean; occurrence_at: string; occurrence_key: string };
  if (automation.send_type === "automatic") {
    occ = {
      due: true,
      occurrence_at: now.toISOString(),
      occurrence_key: buildAutomaticOccurrenceKey(eventType, now),
    };
  } else {
    const occurrence = await admin.rpc("powerhub_unified_messaging_next_occurrence", {
      p_schedule_type: automation.schedule_type,
      p_schedule_anchor_at: automation.schedule_anchor_at,
      p_timezone: automation.timezone,
      p_now: now.toISOString(),
    });
    if (occurrence.error) throw new Error("تعذر حساب موعد أتمتة المراسلة.");
    if (!Array.isArray(occurrence.data) || occurrence.data.length !== 1 ||
        !occurrence.data[0] || typeof occurrence.data[0].due !== "boolean") {
      throw new Error("لم تُعد قاعدة البيانات موعد أتمتة المراسلة.");
    }
    const scheduled = occurrence.data[0];
    if (!scheduled.due) {
      if (scheduled.occurrence_at !== null || scheduled.occurrence_key !== null) {
        throw new Error("تعذر تأكيد موعد أتمتة المراسلة.");
      }
      return { status: "skipped", requested: 0, queued: 0, failed: 0, skipped: 0 };
    }
    if (typeof scheduled.occurrence_at !== "string" ||
        !Number.isFinite(Date.parse(scheduled.occurrence_at)) ||
        Date.parse(scheduled.occurrence_at) > now.getTime() ||
        typeof scheduled.occurrence_key !== "string" ||
        !scheduled.occurrence_key.trim() ||
        scheduled.occurrence_key.trim() !== scheduled.occurrence_key) {
      throw new Error("تعذر تأكيد موعد أتمتة المراسلة.");
    }
    occ = scheduled;
  }
  const attemptId = crypto.randomUUID();
  let claimed: boolean;
  try {
    const claim = await admin.rpc("powerhub_claim_unified_automation_run_v2", {
      p_attempt_id: attemptId,
      p_tenant_id: Number(automation.tenant_id), p_site_id: Number(automation.site_id),
      p_automation_id: Number(automation.id), p_occurrence_key: String(occ.occurrence_key),
    });
    if (claim.error) throw new Error("claim not confirmed");
    const value = Array.isArray(claim.data) && claim.data.length === 1 ? claim.data[0] : claim.data;
    if (value !== true && value !== false) throw new Error("invalid claim result");
    claimed = value;
  } catch {
    // A transport failure or malformed result is not proof of a rejected claim.
    // Never retry, process, or finalize a run without an explicit positive claim.
    throw new AutomationClaimUnconfirmed("لم يتم تأكيد حجز دورة الأتمتة.");
  }
  if (!claimed) return { status: "skipped", requested: 0, queued: 0, failed: 0, skipped: 0 };

  let finalizationAttempted = false;
  async function finishRun(status: "completed" | "skipped" | "failed", requested: number, queued: number, skippedCount: number, failed: number, error: string | null) {
    finalizationAttempted = true;
    try {
      const result = await admin.rpc("powerhub_finish_unified_automation_run_v2", {
        p_attempt_id: attemptId,
        p_site_id: Number(automation.site_id),
        p_tenant_id: Number(automation.tenant_id),
        p_automation_id: Number(automation.id),
        p_occurrence_key: String(occ.occurrence_key),
        p_status: status,
        p_requested: requested,
        p_queued: queued,
        p_skipped: skippedCount,
        p_failed: failed,
        p_error: error,
      });
      if (!result.error) return;
    } catch {
      // A rejected transport response does not establish whether the write committed.
    }

    // Never issue a second terminal write based only on an ambiguous response.
    // Accept an exact durable outcome for this tenant, site, automation and occurrence.
    try {
      const { data: row, error: readError } = await admin.from("powerhub_message_automation_runs")
        .select("status,requested,queued,skipped,failed,error,finished_at,lease_until,producer_attempt_id")
        .eq("tenant_id", Number(automation.tenant_id))
        .eq("site_id", Number(automation.site_id))
        .eq("automation_id", Number(automation.id))
        .eq("occurrence_key", String(occ.occurrence_key))
        .maybeSingle();
      const expectedError = error ? Array.from(error).slice(0, 2000).join("") : null;
      // The composed v2 contract stores an expired, non-null lease at finish.
      // Compare database timestamps rather than the application host clock.
      const finishedAt = typeof row?.finished_at === "string" ? Date.parse(row.finished_at) : NaN;
      const leaseUntil = typeof row?.lease_until === "string" ? Date.parse(row.lease_until) : NaN;
      const terminalLease = Number.isFinite(finishedAt) && Number.isFinite(leaseUntil) && leaseUntil <= finishedAt;
      if (!readError && row && row.producer_attempt_id === attemptId && row.status === status &&
          row.requested === requested && row.queued === queued &&
          row.skipped === skippedCount && row.failed === failed &&
          row.error === expectedError && terminalLease) return;
    } catch {
      // Read-back failure leaves the result unconfirmed.
    }
    throw new AutomationFinalizationUnconfirmed("لم يتم تأكيد النتيجة النهائية لدورة الأتمتة.");
  }

  let skipped = 0;
  let requestedCount = 0;
  let queuedCount = 0;
  const tenantId = Number(automation.tenant_id);
  const siteId = Number(automation.site_id);
  let settlementDisplayEnabled = false;
  const audience = automation.audience ?? {};
  const trigger = automation.trigger_config ?? {};

  try {
  const { data: billingPolicy, error: billingPolicyError } = await admin.from("site_billing_policies")
    .select("automatic_fraction_discount_enabled,fraction_carry_enabled")
    .eq("tenant_id", tenantId).eq("site_id", siteId).maybeSingle();
  if (billingPolicyError) throw new Error("تعذر تحميل سياسة تسوية الكسور لتنسيق مبالغ الرسائل.");
  settlementDisplayEnabled = Boolean(
    billingPolicy?.automatic_fraction_discount_enabled || billingPolicy?.fraction_carry_enabled,
  );

  const template = automation.template;
  if (!template?.is_active || template.channel !== "sms") {
    await finishRun("skipped", 0, 0, 0, 0, "TEMPLATE_DISABLED");
    return { status: "skipped", requested: 0, queued: 0, failed: 0, skipped: 0 };
  }

  const persistedOperationColumns = "id,operation_key,payload,tenant_id,subscriber_id,invoice_id,payment_id,automation_id,channel,event_type,producer_attempt_id";
  const expectedEventType = eventType === "subscriber_created" ? "subscriber_reference" : eventType;

  function verifyPersistedOperation(operationKey: string, persisted: any, subscriberId?: number, invoiceId?: number | null, paymentId?: number) {
    if (!Number.isSafeInteger(Number(persisted.id)) || Number(persisted.id) < 1 ||
        // A historical matching operation key is not proof of a committed V2
        // producer attempt. Prior valid attempts may replay across leases.
        !hasV2ProducerAttempt(persisted.producer_attempt_id) ||
        persisted.operation_key !== operationKey ||
        Number(persisted.tenant_id) !== tenantId ||
        Number(persisted.automation_id) !== Number(automation.id) ||
        persisted.channel !== "sms" || persisted.event_type !== expectedEventType ||
        (subscriberId !== undefined && Number(persisted.subscriber_id) !== subscriberId) ||
        (invoiceId !== undefined && (persisted.invoice_id == null ? null : Number(persisted.invoice_id)) !== invoiceId) ||
        (paymentId !== undefined && !isMatchingPaymentIdentity(persisted.payment_id, paymentId)) ||
        (expectedEventType !== "payment_received" && persisted.payment_id !== null) ||
        persisted.payload?.operationKey !== operationKey ||
        String(persisted.payload?.automationId ?? "") !== String(automation.id) ||
        typeof persisted.payload?.occurrenceKey !== "string" || !persisted.payload.occurrenceKey.trim()) {
      throw new Error("تعذر تأكيد هوية رسالة الأتمتة المحفوظة.");
    }
  }

  async function readPersistedOperations(keys: string[]) {
    return readAutomationLookupBatches<string, any>(keys, async operationKeys => {
      const { data, error } = await admin.from("notification_messages")
        .select(persistedOperationColumns)
        .eq("tenant_id", tenantId)
        .in("operation_key", operationKeys);
      if (error || !Array.isArray(data)) throw new Error("تعذر التحقق من رسائل الأتمتة المثبتة في الطابور.");
      const expected = new Set(operationKeys);
      if (data.some(row => typeof row.operation_key !== "string" || !expected.has(row.operation_key))) {
        throw new Error("تعذر تأكيد هوية رسالة الأتمتة المحفوظة.");
      }
      return data;
    });
  }

  async function getPersistedOperationMap(operationKeys: string[]) {
    const keys = Array.from(new Set(operationKeys));
    if (keys.length !== operationKeys.length || keys.some((key) => !key || key !== key.trim())) {
      throw new Error("مفاتيح عمليات رسائل الأتمتة غير صالحة.");
    }
    if (!keys.length) return new Map<string, any>();
    const data = await readPersistedOperations(keys);
    const persisted = new Map<string, any>();
    const ids = new Set<number>();
    const expectedKeys = new Set(keys);
    for (const row of data) {
      const key = String(row.operation_key);
      const id = Number(row.id);
      if (!expectedKeys.has(key) || persisted.has(key) || ids.has(id)) {
        throw new Error("تعذر تأكيد هوية رسالة الأتمتة المحفوظة.");
      }
      verifyPersistedOperation(key, row);
      persisted.set(key, row);
      ids.add(id);
    }
    return persisted;
  }

  function accountForExistingOperation(operationKey: string, persisted: any, subscriberId: number, invoiceId?: number | null, paymentId?: number): boolean {
    if (!persisted) return false;
    verifyPersistedOperation(operationKey, persisted, subscriberId, invoiceId, paymentId);
    if (String(persisted.payload?.occurrenceKey ?? "") === String(occ.occurrence_key)) queuedCount++;
    else skipped++;
    return true;
  }

  async function queueRows(rows: any[]) {
    if (!rows.length) return;
    const operationKeys = rows.map((row) => String(row.operation_key ?? "").trim());
    if (operationKeys.some((key) => !key) || new Set(operationKeys).size !== rows.length) {
      throw new Error("مفاتيح عمليات رسائل الأتمتة غير صالحة.");
    }
    // A lost upsert response is not proof of rollback. Reconcile through the
    // same durable read-back path, without repeating the write.
    try {
      await admin.rpc("powerhub_queue_automation_page_v2", {
        p_tenant_id: tenantId, p_site_id: siteId, p_automation_id: Number(automation.id),
        p_occurrence_key: String(occ.occurrence_key), p_attempt_id: attemptId,
        p_actor_user_id: actorUserId, p_rows: rows,
      });
    } catch {
      // The read-back below must independently confirm every operation.
    }
    const persistedRows = await readPersistedOperations(operationKeys);
    const persistedByKey = new Map((persistedRows ?? []).map((row: any) => [String(row.operation_key), row]));
    const persistedIds = (persistedRows ?? []).map((row: any) => Number(row.id));
    if (persistedByKey.size !== operationKeys.length ||
        persistedIds.length !== operationKeys.length ||
        persistedIds.some((id) => !Number.isSafeInteger(id) || id < 1) ||
        new Set(persistedIds).size !== persistedIds.length ||
        operationKeys.some((key) => !persistedByKey.has(key))) {
      // A partial read-back is not proof that the whole batch was queued.
      // Leave the occurrence eligible for its existing recovery path.
      throw new Error("لم يتم تأكيد حفظ جميع رسائل الأتمتة في الطابور.");
    }
    for (const row of rows) {
      const key = String(row.operation_key);
      verifyPersistedOperation(key, persistedByKey.get(key), Number(row.subscriber_id),
        row.invoice_id == null ? null : Number(row.invoice_id),
        row.payment_id == null ? undefined : Number(row.payment_id));
    }
    const currentOccurrenceRows = (persistedRows ?? []).filter((row: any) =>
      String(row.payload?.occurrenceKey ?? "") === String(occ.occurrence_key)
    );
    queuedCount += new Set(currentOccurrenceRows.map((row: any) => Number(row.id)).filter(Number.isInteger)).size;
    skipped += operationKeys.filter((key) => {
      const persisted = persistedByKey.get(key);
      return Boolean(persisted) && String((persisted as any).payload?.occurrenceKey ?? "") !== String(occ.occurrence_key);
    }).length;
  }

  async function heartbeat() {
    const touched = await admin.rpc("powerhub_touch_unified_automation_run_v2", {
      p_attempt_id: attemptId,
      p_site_id: siteId,
      p_tenant_id: tenantId,
      p_automation_id: Number(automation.id),
      p_occurrence_key: occ.occurrence_key,
    });
    if (touched.error || touched.data !== true) {
      throw new Error("تعذر تجديد قفل تنفيذ أتمتة المراسلة.");
    }
  }

  const buildBaseQuery = () => admin.from("subscribers")
    .select("id,full_name,subscriber_no,phone,service_status,created_at")
    .eq("tenant_id", tenantId).eq("site_id", siteId).is("archived_at", null);

  if (eventType === "payment_received") {
    let lastPaymentId = 0;
    for (;;) {
      const { data: payments, error: paymentsError } = await admin.rpc("powerhub_payment_completion_page_v2", {
        p_tenant_id: tenantId,
        p_site_id: siteId,
        p_automation_id: Number(automation.id),
        p_occurrence_key: String(occ.occurrence_key),
        p_after_payment_id: lastPaymentId,
      });
      if (paymentsError || !Array.isArray(payments)) throw new Error("تعذر تحميل دفعات الأتمتة.");
      if (payments.length === 0) break;
      lastPaymentId = validateAutomationIdPage(payments, lastPaymentId);
      // Validate source associations before accounting for either historical
      // or newly queued rows. Coercion alone is not proof of identity.
      for (const payment of payments) {
        if (!isMatchingPaymentIdentity(payment.subscriber_id, Number(payment.subscriber_id)) ||
            (payment.invoice_id !== null && !isMatchingPaymentIdentity(payment.invoice_id, Number(payment.invoice_id)))) {
          throw new Error("تعذر تأكيد هوية المشترك أو الفاتورة في دفعات الأتمتة.");
        }
      }
      requestedCount += payments.length;

      const paymentOperationKeys = payments.map((payment: any) => `automation:${automation.id}:payment:${payment.id}`);
      const persistedPayments = await getPersistedOperationMap(paymentOperationKeys);
      const freshPayments = payments.filter((payment: any) => {
        const key = `automation:${automation.id}:payment:${payment.id}`;
        return !accountForExistingOperation(key, persistedPayments.get(key), Number(payment.subscriber_id),
          payment.invoice_id == null ? null : Number(payment.invoice_id), Number(payment.id));
      });
      if (!freshPayments.length) {
        // A short RPC page is not proof of exhaustion (API row caps can be lower).
        await heartbeat();
        continue;
      }

      const subscriberIds = Array.from(new Set<number>(freshPayments.map((p: any) => Number(p.subscriber_id))));
      const subscriberMap = await loadExactAutomationIdentityMap<any>(subscriberIds, async ids => {
        const { data, error } = await admin.from("subscribers")
          .select("id,full_name,subscriber_no,phone")
          .eq("tenant_id", tenantId).eq("site_id", siteId).in("id", ids);
        if (error || !Array.isArray(data)) throw new Error("تعذر تحميل مشتركي الأتمتة.");
        return data;
      });

      const invoiceIds = Array.from(new Set<number>(freshPayments.filter((p: any) => p.invoice_id !== null).map((p: any) => Number(p.invoice_id))));
      const invoiceMap = await loadExactAutomationIdentityMap<any>(invoiceIds, async ids => {
        const { data, error } = await admin.from("invoices").select("id,subscriber_id,invoice_no,billing_period,total_amount,balance_due,due_date,previous_reading,current_reading,consumption_kwh").eq("tenant_id",tenantId).eq("site_id",siteId).in("id",ids);
        if (error || !Array.isArray(data)) throw new Error("تعذر تحميل فواتير الأتمتة.");
        return data;
      });
      // Validate the entire fresh page before rendering any persistent links.
      // A genuinely unallocated payment is valid; a missing referenced invoice
      // or subscriber is not evidence that the payment can be silently skipped.
      for (const payment of freshPayments) {
        const subscriberId = Number(payment.subscriber_id);
        if (!Number.isSafeInteger(subscriberId) || subscriberId < 1 || !subscriberMap.has(subscriberId)) {
          throw new Error("تعذر تأكيد مشترك الدفعة في أتمتة المراسلة.");
        }
        if (payment.invoice_id != null) {
          const invoiceId = Number(payment.invoice_id);
          const invoice = invoiceMap.get(invoiceId);
          if (!Number.isSafeInteger(invoiceId) || invoiceId < 1 || !invoice ||
              !isMatchingPaymentIdentity(invoice.subscriber_id, subscriberId)) {
            throw new Error("تعذر تأكيد فاتورة الدفعة في أتمتة المراسلة.");
          }
        }
      }
      const totalBalanceBySubscriber = await loadSubscriberTotalBalances(admin, tenantId, siteId, subscriberIds);

      // Prepare every payment's read-only values before the first link write.
      const paymentCandidates = freshPayments.map((payment: any) => {
        const subscriber = subscriberMap.get(Number(payment.subscriber_id));
        const invoice = payment.invoice_id == null ? null : invoiceMap.get(Number(payment.invoice_id));
        const values = {
          subscriber_name: subscriber.full_name ?? "", subscriber_no: subscriber.subscriber_no ?? "",
          invoice_no: invoice?.invoice_no ?? "", billing_period: invoice?.billing_period ?? "",
          total_amount: invoice?.total_amount == null ? "" : formatPolicyAwareMessageAmount(String(invoice.total_amount), settlementDisplayEnabled),
          balance_due: invoice?.balance_due == null ? "" : formatPolicyAwareMessageAmount(String(invoice.balance_due), settlementDisplayEnabled),
          previous_reading: invoice?.previous_reading == null ? "" : String(invoice.previous_reading),
          current_reading: invoice?.current_reading == null ? "" : String(invoice.current_reading),
          consumption_kwh: invoice?.consumption_kwh == null ? "" : String(invoice.consumption_kwh),
          total_balance: formatPolicyAwareMessageAmount(totalBalanceBySubscriber.get(Number(subscriber.id)) ?? "0", settlementDisplayEnabled),
          due_date: invoice?.due_date ? new Date(invoice.due_date).toLocaleDateString("ar-PS") : "",
        };
        return { payment, subscriber, invoice, values };
      });
      const rows = [];
      const dependencies: AutomationPageLinkDependencies = {};
      for (const { payment, subscriber, invoice, values } of paymentCandidates) {
        const prepared = await prepareAutomationMessage(template.body, values, {
          tenantId, siteId, actorUserId, invoiceId: invoice?.id == null ? null : Number(invoice.id),
        }, dependencies);
        rows.push({
          tenant_id: tenantId, subscriber_id: Number(subscriber.id), invoice_id: invoice?.id ?? null,
          channel: "sms", event_type: "payment_received", recipient: subscriber.phone ?? "", status: "pending", scheduled_at: occ.occurrence_at,
          send_type: automation.send_type, schedule_type: automation.schedule_type, template_id: Number(template.id),
          automation_id: Number(automation.id), operation_key: `automation:${automation.id}:payment:${payment.id}`,
          payment_id: Number(payment.id), link_token_hash: prepared.linkTokenHash, link_token_preview: prepared.linkTokenPreview,
          payload: { renderedText: prepared.renderedText, operationKey: `automation:${automation.id}:payment:${payment.id}`, automationId: Number(automation.id), occurrenceKey: occ.occurrence_key },
        });
      }
      await queueRows(rows);
      // Only an explicit empty keyset page establishes exhaustion.
      await heartbeat();
    }
  } else {
    let lastSubscriberId = 0;
    for (;;) {
      let query = buildBaseQuery().gt("id", lastSubscriberId).order("id", { ascending: true }).limit(500);
      if (Array.isArray(audience.subscriberIds) && audience.subscriberIds.length) query = query.in("id", audience.subscriberIds.map(Number));
      if (audience.serviceStatus) query = query.eq("service_status", audience.serviceStatus);
      const { data: rawSubscribers, error: subscribersError } = subscriberScanFloor !== null
        ? await admin.rpc("powerhub_subscriber_creation_page_v2", {
          p_tenant_id: tenantId, p_site_id: siteId, p_automation_id: Number(automation.id),
          p_occurrence_key: String(occ.occurrence_key), p_activation_floor: subscriberScanFloor,
          p_after_subscriber_id: lastSubscriberId,
        })
        : await query;
      if (subscribersError || !Array.isArray(rawSubscribers)) throw new Error("تعذر تحميل مشتركي الأتمتة.");
      if (rawSubscribers.length === 0) break;
      lastSubscriberId = validateAutomationIdPage(rawSubscribers, lastSubscriberId);
      // PostgreSQL applies the inclusive timestamp floor at full precision.
      // Do not re-filter using JS millisecond timestamps or advance the floor.
      const subscribers = rawSubscribers;
      requestedCount += subscribers.length;

      if (eventType === "invoice_issued") {
        skipped += subscribers.length;
      } else {
        const rows = [];
        let invoiceMap = new Map<number, any>();
        const afterDueHours = Number(trigger.afterDueHours ?? (trigger.afterDueDays == null ? 24 : Number(trigger.afterDueDays) * 24));
        const minBalance = trigger.minBalance == null ? null : Number(trigger.minBalance);
        if (eventType === "invoice_overdue") {
          const ids = subscribers.map((s: any) => Number(s.id));
          let lastInvoiceId = 0;
          for (;;) {
            const { data: invoices, error: invoicesError } = await admin.from("invoices")
              .select("id,subscriber_id,invoice_no,billing_period,total_amount,balance_due,due_date,status,previous_reading,current_reading,consumption_kwh")
              .eq("tenant_id", tenantId).eq("site_id", siteId).in("subscriber_id", ids)
              .in("status", ["issued","partially_paid","overdue"]).gt("balance_due", 0).lte("due_date", now.toISOString())
              .gt("id", lastInvoiceId).order("id", { ascending: true }).limit(500);
            if (invoicesError || !Array.isArray(invoices)) throw new Error("تعذر تحميل فواتير الأتمتة.");
            if (invoices.length === 0) break;
            const nextInvoiceId = validateAutomationIdPage(invoices, lastInvoiceId);
            for (const invoice of invoices) {
              if (!isInvoiceOverdueEligible({ dueDate: invoice.due_date, balanceDue: invoice.balance_due, now, afterDueHours, minBalance })) continue;
              const key = Number(invoice.subscriber_id);
              const previous = invoiceMap.get(key);
              if (!previous || isLaterOverdueInvoiceCandidate({ dueDate: invoice.due_date, invoiceId: invoice.id }, { dueDate: previous.due_date, invoiceId: previous.id })) {
                invoiceMap.set(key, invoice);
              }
            }
            lastInvoiceId = nextInvoiceId;
            if (invoices.length < 500) break;
            await heartbeat();
          }
        }

        const candidates: Array<{ subscriber: any; invoice: any | null; operationKey: string }> = [];
        for (const subscriber of subscribers) {
          const invoice = eventType === "invoice_overdue" ? invoiceMap.get(Number(subscriber.id)) : null;
          if (eventType === "invoice_overdue") {
            if (!invoice || !isInvoiceOverdueEligible({ dueDate: invoice.due_date, balanceDue: invoice.balance_due, now, afterDueHours, minBalance })) { skipped++; continue; }
          }

          const operationKey = eventType === "invoice_overdue"
            ? buildInvoiceOverdueOperationKey(automation.id, invoice.id, occ.occurrence_key, automation.send_type === "automatic" && automation.schedule_type === "none")
            : eventType === "service_alert"
              ? `automation:${automation.id}:subscriber:${subscriber.id}:occurrence:${occ.occurrence_key}`
              : `automation:${automation.id}:subscriber:${subscriber.id}`;
          candidates.push({ subscriber, invoice, operationKey });
        }

        const persistedCandidates = await getPersistedOperationMap(candidates.map((candidate) => candidate.operationKey));
        // Verify every persisted association before creating any new link for
        // this page. A later inconsistent replay must not leave a fresh link
        // from an earlier candidate without its queued message.
        const freshCandidates = candidates.filter((candidate) =>
          !accountForExistingOperation(candidate.operationKey, persistedCandidates.get(candidate.operationKey),
            Number(candidate.subscriber.id), candidate.invoice?.id == null ? null : Number(candidate.invoice.id)));
        // Historical replay rows need only identity reconciliation. Avoid
        // re-reading and reformatting their balances on every activation-floor scan.
        const totalBalanceBySubscriber = await loadSubscriberTotalBalances(admin, tenantId, siteId,
          freshCandidates.map((candidate) => Number(candidate.subscriber.id)));
        const preparedCandidates = freshCandidates.map((candidate) => {
          const { subscriber, invoice } = candidate;
          const values = {
            subscriber_name: subscriber.full_name ?? "", subscriber_no: subscriber.subscriber_no ?? "",
            invoice_no: invoice?.invoice_no ?? "", billing_period: invoice?.billing_period ?? "",
            total_amount: invoice?.total_amount == null ? "" : formatPolicyAwareMessageAmount(String(invoice.total_amount), settlementDisplayEnabled),
            balance_due: invoice?.balance_due == null ? "" : formatPolicyAwareMessageAmount(String(invoice.balance_due), settlementDisplayEnabled),
            previous_reading: invoice?.previous_reading == null ? "" : String(invoice.previous_reading),
            current_reading: invoice?.current_reading == null ? "" : String(invoice.current_reading),
            consumption_kwh: invoice?.consumption_kwh == null ? "" : String(invoice.consumption_kwh),
            total_balance: formatPolicyAwareMessageAmount(totalBalanceBySubscriber.get(Number(subscriber.id)) ?? "0", settlementDisplayEnabled),
            due_date: invoice?.due_date ? new Date(invoice.due_date).toLocaleDateString("ar-PS") : "",
          };
          return { ...candidate, values };
        });
        const dependencies: AutomationPageLinkDependencies = {};
        for (const candidate of preparedCandidates) {
          const { subscriber, invoice, operationKey, values } = candidate;
          const prepared = await prepareAutomationMessage(template.body, values, {
            tenantId, siteId, actorUserId, invoiceId: invoice?.id == null ? null : Number(invoice.id),
          }, dependencies);
          rows.push({
            tenant_id: tenantId, subscriber_id: Number(subscriber.id), invoice_id: invoice?.id ?? null,
            channel: "sms", event_type: eventType === "subscriber_created" ? "subscriber_reference" : eventType,
            recipient: subscriber.phone ?? "", status: "pending", scheduled_at: occ.occurrence_at, send_type: automation.send_type,
            schedule_type: automation.schedule_type, template_id: Number(template.id), automation_id: Number(automation.id),
            link_token_hash: prepared.linkTokenHash, link_token_preview: prepared.linkTokenPreview,
            operation_key: operationKey, payload: { renderedText: prepared.renderedText, operationKey, automationId: Number(automation.id), occurrenceKey: occ.occurrence_key },
          });
        }
        await queueRows(rows);
      }
      if (rawSubscribers.length === 500) await heartbeat();
      else break;
    }
  }
  await finishRun("completed", requestedCount, queuedCount, skipped, 0, null);
  } catch (error) {
    if (finalizationAttempted) throw error;
    const message = error instanceof Error ? error.message : "فشل تنفيذ أتمتة المراسلة.";
    // Release the active lease with a durable failure outcome instead of
    // leaving the occurrence in processing until the stale-lease timeout.
    await finishRun("failed", requestedCount, queuedCount, skipped, 1, message);
    throw error;
  }
  let auditState: "recorded" | "unconfirmed" = "unconfirmed";
  try {
    await writeSupabaseAudit({
      userId: actorUserId, tenantId, siteId, entityType: "message_automation", entityId: String(automation.id),
      action: "execute", metadata: { occurrenceKey: occ.occurrence_key, requested: requestedCount, queued: queuedCount, submitted: 0, failed: 0, skipped },
    });
    auditState = "recorded";
  } catch {
    // The run has already completed in the database. Do not reclassify it
    // or retry an ambiguous audit insert.
    logSafeSupabaseWorkerQueryFailure("unified-messaging", "automation execution audit", undefined);
  }
  return { status: "completed", requested: requestedCount, queued: queuedCount, failed: 0, skipped, auditState };
}

export async function processUnifiedMessagingAutomations(now = new Date()) {
  if (cleanLaunchMessagingBlocked()) {
    throw new TRPCError({ code: "PRECONDITION_FAILED", message: "الأتمتة المجدولة غير مفعّلة أثناء تجهيز قاعدة الإطلاق." });
  }
  const admin = supabaseAdmin();
  const { error: reclaimError } = await admin.rpc("powerhub_reclaim_stale_sms_notifications", { p_limit: 200 });
  if (reclaimError) {
    logSafeSupabaseWorkerQueryFailure("unified-messaging", "stale-message reclaim", reclaimError);
    throw new Error("تعذر استرداد رسائل المراسلة الموحدة العالقة قبل بدء دورة الأتمتة.");
  }
  const results: Array<Record<string, unknown>> = [];
  let lastAutomationId = 0;
  let actorUserId: number | null = null;
  for (;;) {
    const { data: rows, error } = await admin.from("powerhub_message_automations")
      .select("id,tenant_id,site_id,template_id,name,event_type,send_type,schedule_type,schedule_anchor_at,timezone,audience,trigger_config,created_at")
      .eq("enabled", true).is("archived_at", null)
      .gt("id", lastAutomationId).order("id", { ascending: true }).limit(500);
    if (error) {
      logSafeSupabaseWorkerQueryFailure("unified-messaging", "enabled automation query", error);
      throw new Error("تعذر تحميل أتمتة المراسلة المفعلة.");
    }
    if (!Array.isArray(rows)) throw new Error("تعذر تحميل أتمتة المراسلة المفعلة.");
    if (rows.length === 0) break;
    const nextAutomationId = validateAutomationIdPage(rows, lastAutomationId);
    // The v2 contracts operate on an explicit tenant/site. Never silently
    // drop enabled automations with unresolved scope, and do not execute them.
    const scopedRows = rows.filter((row: any) => {
      const scoped = Number.isSafeInteger(Number(row.tenant_id)) && Number(row.tenant_id) > 0
        && Number.isSafeInteger(Number(row.site_id)) && Number(row.site_id) > 0;
      if (!scoped) results.push({
        automationId: Number(row.id), status: "failed", scopeState: "invalid",
        error: "تعذر تحديد نطاق الفرع للأتمتة المفعلة.",
      });
      return scoped;
    });
    if (scopedRows.length && actorUserId === null) actorUserId = await getPlatformActorId();
    for (const row of scopedRows) {
      try {
        const { data: template, error: templateError } = await admin.from("powerhub_message_templates")
          .select("id,tenant_id,body,channel,is_active").eq("id", Number(row.template_id))
          .eq("tenant_id", Number(row.tenant_id)).maybeSingle();
        if (templateError) throw new Error("تعذر تحميل قالب أتمتة المراسلة.");
        if (!template || Number(template.id) !== Number(row.template_id) ||
            Number(template.tenant_id) !== Number(row.tenant_id)) {
          throw new Error("تعذر تأكيد نطاق قالب أتمتة المراسلة.");
        }
        results.push({ automationId: Number(row.id), ...(await executeAutomation({ ...row, template }, now, actorUserId!)) });
      } catch (error) {
        if (error instanceof AutomationClaimUnconfirmed) {
          results.push({ automationId: Number(row.id), status: "unconfirmed", claimState: "unconfirmed", error: error.message });
        } else {
          results.push({ automationId: Number(row.id), status: error instanceof AutomationFinalizationUnconfirmed ? "unconfirmed" : "failed", error: error instanceof Error ? error.message : "فشل تنفيذ الأتمتة." });
        }
      }
    }
    lastAutomationId = nextAutomationId;
    if (rows.length < 500) break;
  }
  return { automations: results.length, blockedScopes: results.filter((row) => row.scopeState === "invalid").length, unconfirmedAudits: results.filter((row) => row.auditState === "unconfirmed").length, unconfirmedClaims: results.filter((row) => row.claimState === "unconfirmed").length, unconfirmedFinalizations: results.filter((row) => row.status === "unconfirmed" && row.claimState !== "unconfirmed").length, results };
}


type UnifiedMessageHistoryInput = {
  siteId: number;
  period: "cycle" | "today" | "custom";
  startDate?: string;
  endDate?: string;
  type: "all" | "invoice_issued" | "payment_reminder" | "payment_received" | "subscriber_reference" | "service_alert" | "manual" | "automatic";
  channel: "all" | "sms" | "whatsapp";
  status: "all" | "pending" | "processing" | "submitted" | "delivered" | "read" | "failed" | "needs_review";
  search?: string;
  limit: number;
  offset: number;
};

const HISTORY_PAGE_SIZE = 500;
const HISTORY_MAX_ROWS = 50_000;
const HISTORY_ID_CHUNK_SIZE = 500;

function historyDateIsValid(value: string): boolean {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(value)) return false;
  const parsed = new Date(value + "T00:00:00.000Z");
  return Number.isFinite(parsed.getTime()) && parsed.toISOString().slice(0, 10) === value;
}

function addCalendarDay(value: string): string {
  const parsed = new Date(value + "T00:00:00.000Z");
  parsed.setUTCDate(parsed.getUTCDate() + 1);
  return parsed.toISOString().slice(0, 10);
}

function localMidnightUtc(value: string, timeZone: string): string {
  const [year, month, day] = value.split("-").map(Number);
  const targetLocalAsUtc = Date.UTC(year, month - 1, day, 0, 0, 0, 0);
  let guess = targetLocalAsUtc;
  const formatter = new Intl.DateTimeFormat("en-US", {
    timeZone, year: "numeric", month: "2-digit", day: "2-digit",
    hour: "2-digit", minute: "2-digit", second: "2-digit", hourCycle: "h23",
  });
  for (let attempt = 0; attempt < 4; attempt += 1) {
    const parts = Object.fromEntries(
      formatter.formatToParts(new Date(guess))
        .filter((part) => part.type !== "literal")
        .map((part) => [part.type, part.value]),
    ) as Record<string, string>;
    const localAsUtc = Date.UTC(
      Number(parts.year), Number(parts.month) - 1, Number(parts.day),
      Number(parts.hour), Number(parts.minute), Number(parts.second), 0,
    );
    const correction = targetLocalAsUtc - localAsUtc;
    guess += correction;
    if (correction === 0) break;
  }
  return new Date(guess).toISOString();
}

function addOneMicrosecond(value: string): string {
  const match = value.match(/^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.(\d+))?(Z|[+-]\d{2}:\d{2})$/);
  if (!match) throw new Error("Invalid timestamp returned by reading-cycle authority.");
  const secondPart = match[1];
  const fraction = match[2] ?? "";
  const zone = match[3];
  const microseconds = Number(fraction.padEnd(6, "0").slice(0, 6)) + 1;
  if (microseconds < 1_000_000) {
    return secondPart + "." + String(microseconds).padStart(6, "0") + zone;
  }
  return new Date(Date.parse(secondPart + zone) + 1000).toISOString();
}

async function readAllHistoryRows(
  queryPage: (from: number, to: number) => any,
  failureMessage: string,
): Promise<any[]> {
  const rows: any[] = [];
  for (let from = 0; from <= HISTORY_MAX_ROWS; from += HISTORY_PAGE_SIZE) {
    const { data, error } = await queryPage(from, from + HISTORY_PAGE_SIZE - 1);
    if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: failureMessage });
    const page = Array.isArray(data) ? data : [];
    rows.push(...page);
    if (rows.length > HISTORY_MAX_ROWS) {
      throw new TRPCError({
        code: "PAYLOAD_TOO_LARGE",
        message: "حجم سجل الرسائل لهذه الفترة كبير جدًا؛ ضيّق الفترة الزمنية ثم أعد المحاولة.",
      });
    }
    if (page.length < HISTORY_PAGE_SIZE) return rows;
  }
  throw new TRPCError({
    code: "PAYLOAD_TOO_LARGE",
    message: "حجم سجل الرسائل لهذه الفترة كبير جدًا؛ ضيّق الفترة الزمنية ثم أعد المحاولة.",
  });
}

async function readHistoryRowsByIds(
  admin: any,
  table: string,
  ids: number[],
  columns: string,
  idColumn = "id",
): Promise<any[]> {
  const uniqueIds = Array.from(new Set(ids.filter((id) => Number.isSafeInteger(id) && id > 0)));
  const rows: any[] = [];
  for (let offset = 0; offset < uniqueIds.length; offset += HISTORY_ID_CHUNK_SIZE) {
    const chunk = uniqueIds.slice(offset, offset + HISTORY_ID_CHUNK_SIZE);
    const { data, error } = await admin.from(table).select(columns).in(idColumn, chunk);
    if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل تفاصيل سجل الرسائل." });
    rows.push(...(Array.isArray(data) ? data : []));
  }
  return rows;
}

function historyMapById(rows: any[]): Map<number, any> {
  return new Map(rows.map((row) => [Number(row.id), row]));
}

function historyTemplateText(payload: any): string {
  if (!payload || typeof payload !== "object" || Array.isArray(payload)) return "";
  for (const key of ["renderedText", "message", "body", "text"]) {
    if (typeof payload[key] === "string" && payload[key].length > 0) return payload[key];
  }
  return "";
}

async function loadUnifiedMessageHistoryFromTables(
  admin: any,
  tenantId: number,
  input: UnifiedMessageHistoryInput,
): Promise<any> {
  const siteId = input.siteId;
  const configuration = await admin.from("tenant_reading_cycle_configurations")
    .select("timezone")
    .eq("tenant_id", tenantId)
    .eq("site_id", siteId)
    .maybeSingle();
  if (configuration.error) {
    throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل المنطقة الزمنية للفرع." });
  }
  const timeZone = String(configuration.data?.timezone || "Asia/Gaza");
  try {
    new Intl.DateTimeFormat("en-US", { timeZone }).format(new Date());
  } catch {
    throw new TRPCError({ code: "PRECONDITION_FAILED", message: "المنطقة الزمنية المضبوطة لهذا الفرع غير صالحة." });
  }
  let startAt: string;
  let endAt: string;
  let cycleEndInclusive = false;

  if (input.period === "cycle") {
    const cycleResult = await admin.rpc("powerhub_cycle_for_reading", {
      p_tenant_id: tenantId,
      p_site_id: siteId,
      p_reading_at: new Date().toISOString(),
    });
    if (cycleResult.error) {
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحديد دورة القراءة والفوترة الحالية." });
    }
    const cycle = Array.isArray(cycleResult.data) ? cycleResult.data[0] : cycleResult.data;
    if (!cycle?.cycle_start_at || !cycle?.cycle_end_at) {
      throw new TRPCError({ code: "PRECONDITION_FAILED", message: "لا توجد دورة قراءة وفوترة محددة لهذا الفرع." });
    }
    startAt = String(cycle.cycle_start_at);
    endAt = String(cycle.cycle_end_at);
    cycleEndInclusive = true;
  } else {
    const today = new Intl.DateTimeFormat("en-CA", {
      timeZone, year: "numeric", month: "2-digit", day: "2-digit",
    }).format(new Date());
    const localStartDate = input.period === "today" ? today : String(input.startDate ?? "");
    const localEndDate = input.period === "today" ? today : String(input.endDate ?? "");
    if (!historyDateIsValid(localStartDate) || !historyDateIsValid(localEndDate) || localStartDate > localEndDate) {
      throw new TRPCError({ code: "BAD_REQUEST", message: "حدد نطاقًا زمنيًا صحيحًا؛ تاريخ النهاية يجب ألا يسبق البداية." });
    }
    startAt = localMidnightUtc(localStartDate, timeZone);
    endAt = localMidnightUtc(addCalendarDay(localEndDate), timeZone);
  }

  const messageColumns = [
    "id", "tenant_id", "site_id", "invoice_id", "subscriber_id", "channel", "event_type", "recipient", "status",
    "provider_message_id", "payload", "attempts", "last_error", "created_at", "updated_at", "scheduled_at",
    "send_type", "schedule_type", "operation_key", "template_id", "automation_id",
  ].join(", ");
  const messageRows = await readAllHistoryRows((from, to) => {
    let query = admin.from("notification_messages").select(messageColumns)
      .eq("tenant_id", tenantId)
      .gte("created_at", startAt);
    query = cycleEndInclusive ? query.lte("created_at", endAt) : query.lt("created_at", endAt);
    if (input.channel !== "all") query = query.eq("channel", input.channel);
    if (input.status !== "all") query = query.eq("status", input.status);
    if (input.type === "subscriber_reference") query = query.in("event_type", ["subscriber_reference", "subscriber_created"]);
    else if (input.type === "payment_reminder") query = query.in("event_type", ["payment_reminder", "invoice_overdue"]);
    else if (!["all", "manual", "automatic"].includes(input.type)) query = query.eq("event_type", input.type);
    return query.order("created_at", { ascending: true }).order("id", { ascending: true }).range(from, to);
  }, "تعذر تحميل رسائل الفترة المحددة.");

  if (!messageRows.length) {
    return {
      items: [], total: 0, page: Math.floor(input.offset / input.limit) + 1, limit: input.limit, offset: input.offset,
      campaignCount: 0,
      stats: { total: 0, submitted: 0, failed: 0, pending: 0, processing: 0, needsReview: 0, campaigns: 0 },
      period: input.period, periodStart: startAt,
      periodEndExclusive: cycleEndInclusive ? addOneMicrosecond(endAt) : endAt, timezone: timeZone,
    };
  }

  const ids = (values: any[]) => Array.from(new Set(values.filter((value) => value !== null && value !== undefined).map(Number)
    .filter((value) => Number.isSafeInteger(value) && value > 0)));
  const notificationIds = ids(messageRows.map((row) => row.id));
  const subscriberIds = ids(messageRows.map((row) => row.subscriber_id));
  const invoiceIds = ids(messageRows.map((row) => row.invoice_id));
  const automationIds = ids(messageRows.map((row) => row.automation_id));
  const messageTemplateIds = ids(messageRows.map((row) => row.template_id));

  const [subscriberRows, invoiceRows, automationRows, recipientRows] = await Promise.all([
    readHistoryRowsByIds(admin, "subscribers", subscriberIds, "id,tenant_id,site_id,full_name,subscriber_no"),
    readHistoryRowsByIds(admin, "invoices", invoiceIds, "id,tenant_id,site_id,invoice_no"),
    readHistoryRowsByIds(admin, "powerhub_message_automations", automationIds, "id,tenant_id,site_id,name,template_id"),
    (async () => {
      const rows: any[] = [];
      for (let offset = 0; offset < notificationIds.length; offset += HISTORY_ID_CHUNK_SIZE) {
        const chunk = notificationIds.slice(offset, offset + HISTORY_ID_CHUNK_SIZE);
        const { data, error } = await admin.from("powerhub_message_campaign_recipients")
          .select("id,campaign_id,notification_id,subscriber_id")
          .in("notification_id", chunk);
        if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل روابط حملات الرسائل." });
        rows.push(...(data ?? []));
      }
      return rows;
    })(),
  ]);

  const campaignIds = ids(recipientRows.map((row) => row.campaign_id));
  const campaignRows = await readHistoryRowsByIds(admin, "powerhub_message_campaigns", campaignIds, "id,tenant_id,site_id,template_id");
  const templateIds = ids([
    ...messageTemplateIds,
    ...automationRows.map((row) => row.template_id),
    ...campaignRows.map((row) => row.template_id),
  ]);
  const templateRows = await readHistoryRowsByIds(admin, "powerhub_message_templates", templateIds, "id,tenant_id,name");

  const subscribers = historyMapById(subscriberRows);
  const invoices = historyMapById(invoiceRows);
  const automations = historyMapById(automationRows);
  const campaigns = historyMapById(campaignRows);
  const templates = historyMapById(templateRows.filter((row) => Number(row.tenant_id) === tenantId));
  const campaignRecipients = new Map<number, any>();
  for (const row of recipientRows) campaignRecipients.set(Number(row.notification_id), row);

  const search = input.search?.trim().toLocaleLowerCase() || "";
  const scopedRows: any[] = [];
  for (const message of messageRows) {
    const messageId = Number(message.id);
    const subscriber = message.subscriber_id == null ? null : subscribers.get(Number(message.subscriber_id));
    const invoice = message.invoice_id == null ? null : invoices.get(Number(message.invoice_id));
    const automation = message.automation_id == null ? null : automations.get(Number(message.automation_id));
    const recipientLink = campaignRecipients.get(messageId);
    const candidateCampaign = recipientLink ? campaigns.get(Number(recipientLink.campaign_id)) : null;
    const campaign = candidateCampaign && Number(candidateCampaign.tenant_id) === tenantId ? candidateCampaign : null;

    // Campaign recipients are a relationship, not a second message. Reject malformed or crossed links.
    if (recipientLink && (
      !candidateCampaign
      || Number(candidateCampaign.tenant_id) !== tenantId
      || Number(recipientLink.subscriber_id) !== Number(message.subscriber_id)
    )) continue;

    // Fail closed if a referenced entity is missing, belongs to another tenant, or points at another site.
    if (message.site_id != null && Number(message.site_id) !== siteId) continue;
    if (message.subscriber_id != null && (!subscriber || Number(subscriber.tenant_id) !== tenantId)) continue;
    if (message.invoice_id != null && (!invoice || Number(invoice.tenant_id) !== tenantId)) continue;
    if (message.automation_id != null && (!automation || Number(automation.tenant_id) !== tenantId)) continue;
    if (candidateCampaign && Number(candidateCampaign.tenant_id) !== tenantId) continue;
    if (subscriber && Number(subscriber.site_id) !== siteId) continue;
    if (invoice && Number(invoice.site_id) !== siteId) continue;
    if (campaign && Number(campaign.site_id) !== siteId) continue;
    if (automation?.site_id != null && Number(automation.site_id) !== siteId) continue;

    const inSite = Number(message.site_id) === siteId
      || Number(subscriber?.site_id) === siteId
      || Number(invoice?.site_id) === siteId
      || Number(campaign?.site_id) === siteId
      || Number(automation?.site_id) === siteId;
    if (!inSite) continue;

    const campaignTemplate = campaign ? templates.get(Number(campaign.template_id)) : null;
    const messageTemplate = message.template_id == null ? null : templates.get(Number(message.template_id));
    const templateName = campaignTemplate?.name ?? messageTemplate?.name ?? automation?.name ?? null;
    const source = campaign || message.event_type === "manual" || message.send_type === "manual"
      ? "manual"
      : automation || ["automatic", "scheduled"].includes(String(message.send_type))
        ? "automatic"
        : "legacy";

    const row = {
      id: message.id,
      invoiceId: message.invoice_id,
      invoiceNo: invoice?.invoice_no ?? null,
      subscriberId: message.subscriber_id,
      subscriberName: subscriber?.full_name ?? null,
      subscriberNo: subscriber?.subscriber_no ?? null,
      recipient: message.recipient,
      channel: message.channel,
      eventType: message.event_type,
      status: message.status,
      providerMessageId: message.provider_message_id,
      attempts: message.attempts,
      lastError: message.last_error,
      messageText: historyTemplateText(message.payload),
      createdAt: message.created_at,
      updatedAt: message.updated_at,
      scheduledAt: message.scheduled_at,
      sendType: message.send_type,
      scheduleType: message.schedule_type,
      source,
      campaignId: campaign?.id ?? null,
      campaignLabel: campaign ? "حملة #" + campaign.id + (templateName ? " — " + templateName : "") : null,
      automationId: automation?.id ?? null,
      automationName: automation?.name ?? null,
      templateName,
      operationKey: message.operation_key,
    };

    const normalizedSearch = [
      row.subscriberName, row.subscriberNo, row.recipient, row.invoiceNo,
      row.campaignId == null ? "" : String(row.campaignId), row.templateName, row.messageText,
    ].map((value) => String(value ?? "").toLocaleLowerCase()).join("\n");
    if (search && !normalizedSearch.includes(search)) continue;
    if (input.type === "manual" && source !== "manual") continue;
    if (input.type === "automatic" && source !== "automatic") continue;
    if (input.type === "subscriber_reference" && !["subscriber_reference", "subscriber_created"].includes(String(row.eventType))) continue;
    if (input.type === "payment_reminder" && !["payment_reminder", "invoice_overdue"].includes(String(row.eventType))) continue;
    if (!["all", "manual", "automatic", "subscriber_reference", "payment_reminder"].includes(input.type)
      && row.eventType !== input.type) continue;
    scopedRows.push(row);
  }

  scopedRows.sort((left, right) => {
    const timeDifference = new Date(right.createdAt).getTime() - new Date(left.createdAt).getTime();
    return timeDifference || Number(right.id) - Number(left.id);
  });
  const campaignsInResult = new Set(scopedRows.map((row) => row.campaignId).filter((id) => id != null).map(String));
  const stats = {
    total: scopedRows.length,
    submitted: scopedRows.filter((row) => ["submitted", "delivered", "read"].includes(String(row.status))).length,
    failed: scopedRows.filter((row) => row.status === "failed").length,
    pending: scopedRows.filter((row) => row.status === "pending").length,
    processing: scopedRows.filter((row) => row.status === "processing").length,
    needsReview: scopedRows.filter((row) => row.status === "needs_review").length,
    campaigns: campaignsInResult.size,
  };
  return {
    items: scopedRows.slice(input.offset, input.offset + input.limit),
    total: scopedRows.length,
    page: Math.floor(input.offset / input.limit) + 1,
    limit: input.limit,
    offset: input.offset,
    campaignCount: campaignsInResult.size,
    stats,
    period: input.period,
    periodStart: startAt,
    periodEndExclusive: cycleEndInclusive ? addOneMicrosecond(endAt) : endAt,
    timezone: timeZone,
  };
}

export const powerhubUnifiedMessagingRouter = router({
  connectionReadiness: protectedProcedure.input(z.object({ siteId: z.number().int().positive() })).query(async ({ ctx, input }) => {
    const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner","manager","accountant","viewer"], "manageMessaging");
    const { data, error } = await supabaseAdmin().from("tenant_tweetsms_accounts")
      .select("api_endpoint,sender_name,credential_ciphertext,credential_iv,is_active,last_tested_at,last_error")
      .eq("tenant_id", access.tenantId).maybeSingle();
    if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من جاهزية ربط TweetSMS." });
    if (!data) return { status: "not_configured" as const, ready: false, label: "الربط غير مُعدّ", detail: "لم تُحفظ بيانات ربط TweetSMS لهذا المولد." };
    const configured = Boolean(data.api_endpoint?.trim() && data.sender_name?.trim() && data.credential_ciphertext?.trim() && data.credential_iv?.trim());
    if (!configured) return { status: "incomplete" as const, ready: false, label: "بيانات الربط غير مكتملة", detail: "أكمل عنوان API والمفتاح واسم المرسل من حسابات TweetSMS لدى مدير المنصة." };
    if (!data.is_active) return { status: "inactive" as const, ready: false, label: "الربط غير مفعّل", detail: "تم حفظ البيانات، لكن الإرسال غير مفعّل. يلزم نجاح فحص الاتصال ثم تفعيل الحساب." };
    if (!data.last_tested_at) return { status: "untested" as const, ready: false, label: "الربط لم يُختبر", detail: "الحساب مفعّل لكن لا يوجد فحص اتصال ناجح مسجّل؛ لا تعتبره جاهزًا للإرسال." };
    if (data.last_error) return { status: "error" as const, ready: false, label: "يوجد خطأ في الربط", detail: String(data.last_error).slice(0, 240) };
    return { status: "ready" as const, ready: true, label: "الربط فعال وجاهز", detail: "بيانات الربط مكتملة والحساب مفعّل وآخر فحص اتصال ناجح." };
  }),
  templates: protectedProcedure.input(z.object({
    siteId: z.number().int().positive(), channel: channelSchema.optional(), eventType: eventTypeSchema.optional(),
  })).query(async ({ ctx, input }) => {
    const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner","manager","accountant","viewer"], "manageMessaging");
    const { data, error } = await supabaseAdmin().rpc("powerhub_unified_messaging_templates", {
      p_tenant_id: access.tenantId, p_channel: input.channel ?? null, p_event_type: input.eventType ?? null,
    });
    if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل قوالب المراسلة الموحدة." });
    let invoiceStyle: "details" | "portal_link" = "details";
    const invoiceConfig = await supabaseAdmin().from("tenant_messaging_configurations")
      .select("invoice_message_style").eq("tenant_id", access.tenantId).eq("channel", "sms").maybeSingle();
    if (invoiceConfig.error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل إعداد طريقة رسالة الفاتورة." });
    invoiceStyle = invoiceConfig.data?.invoice_message_style === "portal_link" ? "portal_link" : "details";
    return (data ?? []).map((row: any) => ({
      ...asTemplate(row),
      invoiceStyle: row.event_type === "invoice_issued" && row.channel === "sms" ? invoiceStyle : null,
    }));
  }),

  saveTemplate: protectedProcedure.input(z.object({
    siteId: z.number().int().positive(), id: z.number().int().positive().optional(),
    name: z.string().trim().min(2).max(120), description: z.string().trim().max(500).optional(),
    channel: channelSchema, eventType: eventTypeSchema.optional(), body: z.string().trim().min(1).max(4096),
    variables: z.array(z.string().trim().min(1).max(80)).max(50).default([]), isActive: z.boolean().default(true),
    invoiceStyle: z.enum(["details","portal_link"]).optional(),
  })).mutation(async ({ ctx, input }) => {
    const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner"], "manageMessaging");
    const admin = supabaseAdmin();
    const wantsInvoiceStyle = input.channel === "sms" && input.eventType === "invoice_issued" && input.invoiceStyle !== undefined;
    let invoiceStyleToPersist = wantsInvoiceStyle ? input.invoiceStyle! : null;

    // Saving a reusable template must not depend on the SMS provider having been configured.
    // The invoice-style preference belongs to the tenant's SMS configuration, so persist it
    // only when that row exists; never create a fake provider configuration just to save a template.
    if (wantsInvoiceStyle) {
      const { data: smsConfiguration, error: configurationError } = await admin
        .from("tenant_messaging_configurations")
        .select("id")
        .eq("tenant_id", access.tenantId)
        .eq("channel", "sms")
        .maybeSingle();
      if (configurationError) {
        console.error("[unifiedMessaging.saveTemplate] configuration lookup failed", {
          code: configurationError.code,
          message: configurationError.message,
        });
        throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من إعدادات SMS قبل حفظ تفضيل الفاتورة؛ لم يُحفظ القالب." });
      }
      if (!smsConfiguration) invoiceStyleToPersist = null;
    }

    const { data, error } = await admin.rpc("powerhub_unified_messaging_upsert_template_v2", {
      p_id: input.id ?? null, p_tenant_id: access.tenantId, p_name: input.name, p_description: input.description ?? null,
      p_channel: input.channel, p_event_type: input.eventType ?? null, p_body: input.body, p_variables: input.variables,
      p_is_active: input.isActive, p_actor_user_id: ctx.user.id, p_invoice_style: invoiceStyleToPersist,
    });
    if (error) {
      console.error("[unifiedMessaging.saveTemplate] template RPC failed", {
        code: error.code, message: error.message, details: error.details, hint: error.hint,
        tenantId: access.tenantId, siteId: input.siteId,
      });
      const errorText = `${error.code ?? ""} ${error.message ?? ""}`.toUpperCase();
      if (errorText.includes("TEMPLATE_NOT_FOUND")) throw new TRPCError({ code: "NOT_FOUND", message: "القالب المطلوب تعديله لم يعد موجودًا. حدّث القائمة ثم اختر القالب من جديد." });
      if (errorText.includes("TEMPLATE_OUT_OF_SCOPE")) throw new TRPCError({ code: "FORBIDDEN", message: "لا يمكن تعديل قالب تابع لمساحة أخرى." });
      if (errorText.includes("INVALID_TEMPLATE_NAME")) throw new TRPCError({ code: "BAD_REQUEST", message: "اسم القالب يجب أن يكون بين حرفين و120 حرفًا." });
      if (errorText.includes("INVALID_TEMPLATE_BODY")) throw new TRPCError({ code: "BAD_REQUEST", message: "نص القالب فارغ أو يتجاوز الحد المسموح." });
      if (errorText.includes("PGRST202") || errorText.includes("SCHEMA CACHE") || errorText.includes("FUNCTION PUBLIC.POWERHUB_UNIFIED_MESSAGING_UPSERT_TEMPLATE_V2")) {
        throw new TRPCError({ code: "PRECONDITION_FAILED", message: "إجراء حفظ القالب غير متاح في قاعدة البيانات الحالية. يلزم تطبيق تحديثات قاعدة بيانات مركز المراسلات." });
      }
      throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر حفظ قالب المراسلة الموحدة. سُجّل سبب الخطأ للتشخيص دون تسجيل نص القالب أو بيانات المشتركين." });
    }
    const id = Number(Array.isArray(data) ? data[0]?.powerhub_unified_messaging_upsert_template_v2 ?? data[0]?.id : data);
    if (!id) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "لم تُعد قاعدة البيانات معرف القالب." });
    await writeSupabaseAudit({
      userId: ctx.user.id, tenantId: access.tenantId, siteId: input.siteId,
      entityType: "message_template", entityId: String(id), action: input.id ? "update" : "create",
      afterData: { id, channel: input.channel, eventType: input.eventType, isActive: input.isActive, invoiceStyle: invoiceStyleToPersist, invoiceStyleRequested: input.invoiceStyle ?? null },
    });
    return { id, invoiceStylePersisted: !wantsInvoiceStyle || invoiceStyleToPersist !== null };
  }),

  automations: protectedProcedure.input(z.object({ siteId: z.number().int().positive() })).query(async ({ ctx, input }) => {
    const access = await requireSupabaseSiteRole(ctx.user.id, input.siteId, ["owner","manager","accountant"], "manageMessaging");
    const { data, error } = await supabaseAdmin().rpc("powerhub_unified_messaging_automations", { p_tenant_id: access.tenantId, p_site_id: input.siteId });
    if (error) throw new TRPCError({ code: "INTERNAL_SERVER_ERROR", message: "تعذر تحميل أتمتة المراسلة." });
    return (data ?? []).map((row: any) => ({ id:Number(row.id), tenantId:Number(row.tenant_id), siteId:row.site_id==null?null:Number(row.site_id), templateId:Number(row.template_id), templateName:row.template_name, name:row.name, eventType:row.event_type, sendType:row.send_type, scheduleType:row.schedule_type, scheduleAnchorAt:row.schedule_anchor_at?new Date(row.schedule_anchor_at):null, timezone:row.timezone, audience:row.audience??{}, triggerConfig:row.trigger_config??{}, enabled:Boolean(row.enabled), archivedAt:row.archived_at?new Date(row.archived_at):null, createdAt:new Date(row.created_at), updatedAt:new Date(row.updated_at) }));
  }),

  saveAutomation: protectedProcedure.input(z.object({
    siteId:z.number().int().positive(), id:z.number().int().positive().optional(), templateId:z.number().int().positive(), name:z.string().trim().min(2).max(120),
    eventType:eventTypeSchema, sendType:sendTypeSchema, scheduleType:scheduleTypeSchema.default("none"), scheduleAnchorAt:z.date().optional(),
    timezone:z.string().trim().min(1).max(80).default("Asia/Gaza"),
    audience:z.object({subscriberIds:z.array(z.number().int().positive()).max(500).optional(),serviceStatus:z.enum(["active","suspended","disconnected"]).optional(),tags:z.array(z.string().trim().max(80)).max(50).optional()}).default({}),
    triggerConfig:z.object({afterDueHours:z.number().int().min(0).max(2160).optional(),afterDueDays:z.number().int().min(0).max(90).optional(),minBalance:z.number().min(0).optional()}).default({}), enabled:z.boolean().default(true),
  })).mutation(async ({ctx,input})=>{
    const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,["owner"],"manageMessaging");
    if(input.id) {
      const {data:existingAutomation,error:existingAutomationError}=await supabaseAdmin().from("powerhub_message_automations")
        .select("event_type").eq("id",input.id).eq("tenant_id",access.tenantId).eq("site_id",input.siteId).maybeSingle();
      if(existingAutomationError) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر التحقق من حدث الأتمتة الحالية."});
      if(existingAutomation?.event_type==="invoice_issued" && input.eventType!=="invoice_issued") {
        throw new TRPCError({code:"BAD_REQUEST",message:"لا يمكن تغيير حدث أتمتة صدور الفاتورة؛ عطّلها أو أرشفها ثم أنشئ أتمتة مستقلة للحدث الآخر."});
      }
    }
    if(input.sendType==="manual") throw new TRPCError({code:"BAD_REQUEST",message:"الإرسال اليدوي لا يُحفظ كأتمتة؛ استخدم حملة يدوية."});
    
    const {data,error}=await supabaseAdmin().rpc("powerhub_unified_messaging_upsert_automation_v2",{
      p_id:input.id??null,p_tenant_id:access.tenantId,p_site_id:input.siteId,p_template_id:input.templateId,p_name:input.name,p_event_type:input.eventType,
      p_send_type:input.sendType,p_schedule_type:input.scheduleType,p_schedule_anchor_at:input.scheduleAnchorAt?.toISOString()??null,p_timezone:input.timezone,
      p_audience:input.audience,p_trigger_config:input.triggerConfig,p_enabled:input.enabled,p_actor_user_id:ctx.user.id,
    });
    if(error) throw new TRPCError({code:"BAD_REQUEST",message:"تعذر حفظ أتمتة المراسلة."});
    const id=Number(Array.isArray(data)?data[0]?.powerhub_unified_messaging_upsert_automation_v2??data[0]?.id:data);
    if(!id) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"لم تُعد قاعدة البيانات معرف الأتمتة."});
    if(input.eventType==="invoice_issued") {
      const {error:rescheduleError}=await supabaseAdmin().rpc("powerhub_reschedule_invoice_issued_automation",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,p_automation_id:id,
      });
      if(rescheduleError) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تم حفظ أتمتة الفواتير لكن تعذر تحديث توقيت الرسائل المعلقة."});
    }
    await writeSupabaseAudit({userId:ctx.user.id,tenantId:access.tenantId,siteId:input.siteId,entityType:"message_automation",entityId:String(id),action:input.id?"update":"create",afterData:{id,name:input.name,eventType:input.eventType,sendType:input.sendType,scheduleType:input.scheduleType,enabled:input.enabled}});
    return {id};
  }),

  setAutomationState: protectedProcedure.input(z.object({siteId:z.number().int().positive(),automationId:z.number().int().positive(),enabled:z.boolean(),archived:z.boolean().default(false)})).mutation(async({ctx,input})=>{
    const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,["owner"],"manageMessaging");
    const admin=supabaseAdmin();
    const {data:existingAutomation,error:existingError}=await admin.from("powerhub_message_automations")
      .select("event_type").eq("id",input.automationId).eq("tenant_id",access.tenantId).eq("site_id",input.siteId).maybeSingle();
    if(existingError) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر التحقق من حدث الأتمتة الحالية."});
    if(!existingAutomation) throw new TRPCError({code:"NOT_FOUND",message:"الأتمتة غير موجودة ضمن الفرع المحدد."});
    const {data,error}=await admin.rpc("powerhub_unified_messaging_set_automation_state",{p_tenant_id:access.tenantId,p_site_id:input.siteId,p_automation_id:input.automationId,p_enabled:input.enabled,p_archived:input.archived,p_actor_user_id:ctx.user.id});
    if(error||!data?.[0]) throw new TRPCError({code:"BAD_REQUEST",message:"تعذر تغيير حالة الأتمتة."});
    if(existingAutomation.event_type==="invoice_issued") {
      const {error:rescheduleError}=await admin.rpc("powerhub_reschedule_invoice_issued_automation",{
        p_tenant_id:access.tenantId,p_site_id:input.siteId,p_automation_id:input.automationId,
      });
      if(rescheduleError) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تم تغيير حالة الأتمتة لكن تعذر تحديث توقيت الرسائل المعلقة."});
    }
    await writeSupabaseAudit({userId:ctx.user.id,tenantId:access.tenantId,siteId:input.siteId,entityType:"message_automation",entityId:String(input.automationId),action:input.archived?"archive":input.enabled?"enable":"disable",afterData:{enabled:input.enabled,archived:Boolean(data[0].archived_at)}});
    return {id:Number(data[0].id),enabled:Boolean(data[0].enabled),archived:Boolean(data[0].archived_at)};
  }),

  sendManualFreeText: protectedProcedure.input(z.object({
    siteId:z.number().int().positive(),
    recipientMode:z.enum(["subscriber","phone"]),
    subscriberId:z.number().int().positive().nullable(),
    phone:z.string().trim().max(80).default(""),
    message:z.string().trim().min(1).max(2000),
    operationId:z.string().uuid(),
  })).mutation(async({ctx,input})=>{
    const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,["owner","manager","accountant"],"manageMessaging");
    if(input.recipientMode==="subscriber"&&!input.subscriberId) throw new TRPCError({code:"BAD_REQUEST",message:"اختر المشترك المراد إرسال الرسالة إليه."});
    if(input.recipientMode==="phone"&&input.subscriberId!==null) throw new TRPCError({code:"BAD_REQUEST",message:"أدخل رقم الهاتف فقط أو اختر مشتركاً، وليس كليهما."});
    let recipient=input.phone.trim();
    let subscriberId:number|null=null;
    if(input.recipientMode==="subscriber"){
      const {data:subscriber,error}=await supabaseAdmin().from("subscribers")
        .select("id,phone").eq("id",input.subscriberId!).eq("tenant_id",access.tenantId).eq("site_id",input.siteId).is("archived_at",null).maybeSingle();
      if(error||!subscriber) throw new TRPCError({code:"NOT_FOUND",message:"المشترك غير موجود ضمن الفرع المحدد."});
      if(!subscriber.phone) throw new TRPCError({code:"PRECONDITION_FAILED",message:"لا يوجد رقم هاتف مسجل لهذا المشترك."});
      recipient=String(subscriber.phone); subscriberId=Number(subscriber.id);
    }
    try { recipient = normalizeInternationalPhone(recipient); }
    catch(error) { throw new TRPCError({code:"BAD_REQUEST",message:error instanceof Error?error.message:"أدخل رقم هاتف بصيغة دولية صحيحة."}); }
    const {data:policy,error:policyError}=await supabaseAdmin().from("platform_settings").select("is_enabled,value").eq("setting_key","invoice_delivery_channels").maybeSingle();
    if(policyError) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر التحقق من تفعيل قناة SMS."});
    if(!policy?.is_enabled||(policy.value as any)?.smsEnabled===false) throw new TRPCError({code:"PRECONDITION_FAILED",message:"قناة SMS غير مفعلة حالياً."});
    const {data:account,error:accountError}=await supabaseAdmin().from("tenant_tweetsms_accounts")
      .select("is_active,api_endpoint,credential_ciphertext,credential_iv,sender_name")
      .eq("tenant_id",access.tenantId).maybeSingle();
    if(accountError) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر التحقق من ربط TweetSMS."});
    if(!account||!account.is_active||![account.api_endpoint,account.credential_ciphertext,account.credential_iv,account.sender_name].every((v:any)=>typeof v==="string"&&v.trim()))
      throw new TRPCError({code:"PRECONDITION_FAILED",message:"ربط TweetSMS غير جاهز؛ لم تُرسل الرسالة."});
    const {data:queued,error}=await supabaseAdmin().rpc("powerhub_prepare_manual_free_sms",{
      p_tenant_id:access.tenantId,p_site_id:input.siteId,p_subscriber_id:subscriberId,
      p_recipient:recipient,p_rendered_text:input.message.trim(),p_operation_id:input.operationId,p_actor_user_id:ctx.user.id,
    });
    if(error) {
      const code=String(error.message??"");
      if(code.includes("SMS_CHANNEL_DISABLED")) throw new TRPCError({code:"PRECONDITION_FAILED",message:"قناة SMS غير مفعلة حالياً."});
      if(code.includes("SUBSCRIBER_OUT_OF_SCOPE")) throw new TRPCError({code:"NOT_FOUND",message:"المشترك غير موجود ضمن الفرع المحدد."});
      throw new TRPCError({code:"PRECONDITION_FAILED",message:"تعذر تجهيز الرسالة اليدوية؛ راجع بيانات الإرسال وحاول مجدداً."});
    }
    const row=Array.isArray(queued)?queued[0]:queued;
    const notificationId=Number(row?.notification_id);
    if(!Number.isSafeInteger(notificationId)||notificationId<1) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"لم يُنشأ سجل الرسالة في طابور SMS."});
    if(row?.queued===false) {
      const {data:existing,error:existingError}=await supabaseAdmin().from("notification_messages")
        .select("id,status,last_error").eq("tenant_id",access.tenantId).eq("id",notificationId).maybeSingle();
      if(existingError||!existing) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر تحميل نتيجة الإرسال السابق."});
      if(existing.status==="pending") {
        const resumed=await processNotificationById(notificationId,ctx.user.id);
        return {notificationId,recipient,...resumed,replayed:true,queued:false};
      }
      return {notificationId,recipient,status:existing.status,error:existing.last_error??null,replayed:true,queued:false};
    }
    const dispatch=await processNotificationById(notificationId,ctx.user.id);
    return {notificationId,recipient,...dispatch,replayed:false,queued:true};
  }),

  sendManual: protectedProcedure.input(z.object({
    siteId:z.number().int().positive(),templateId:z.number().int().positive(),subscriberIds:z.array(z.number().int().positive()).min(1).max(500),operationId:z.string().uuid(),
  })).mutation(async({ctx,input})=>{
    const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,["owner","manager","accountant"],"manageMessaging");
    const {data,error}=await supabaseAdmin().rpc("powerhub_prepare_manual_message_campaign",{
      p_tenant_id:access.tenantId,p_site_id:input.siteId,p_template_id:input.templateId,p_operation_id:input.operationId,p_subscriber_ids:input.subscriberIds,p_actor_user_id:ctx.user.id,
    });
    if(error) throw new TRPCError({code:"BAD_REQUEST",message:"تعذر تجهيز الحملة اليدوية للمراسلات."});
    let row: ReturnType<typeof parsePreparedCampaign>;
    try {
      row = parsePreparedCampaign(data);
    } catch {
      throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر تأكيد نتيجة تجهيز الحملة."});
    }
    const campaignId = row.campaignId;
    if (!row.replayed && row.requested !== new Set(input.subscriberIds).size) {
      throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر تأكيد عدد مستلمي الحملة الجديدة."});
    }

    if (row.replayed) {
      // An idempotent replay may resume only notifications that are still pending.
      // A pending record has not claimed the provider dispatch lock; failed,
      // submitted and needs_review records are deliberately excluded here.
      const admin = supabaseAdmin();
      const recipientIds = await getCompleteCampaignRecipientIds(admin, campaignId, row.queued);
      const statuses = await getCompleteCampaignStatuses(admin, access.tenantId, recipientIds);
      const pendingIds = selectCampaignStatusIds(statuses, "pending");
      const resumedResult=pendingIds.length
        ? await processNotificationIdsInBatches(access.tenantId,ctx.user.id,pendingIds)
        : {requested:0,submitted:0,failed:0,skipped:0,needsReview:0,reviewPersistenceFailed:0,results:[]};
      const current = await supabaseAdmin().rpc("powerhub_refresh_message_campaign", {
        p_tenant_id: access.tenantId, p_site_id: input.siteId, p_campaign_id: campaignId,
      });
      if (current.error) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر تحميل نتيجة الحملة السابقة."});
      const replayRow = Array.isArray(current.data) ? current.data[0] : current.data;
      if (!replayRow) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"لم تُعد قاعدة البيانات نتيجة الحملة السابقة."});
      const liveCounts = await getCampaignDeliveryCounts(access.tenantId, input.siteId, campaignId);
      const previousAudit = await supabaseAdmin().from("audit_logs").select("metadata")
        .eq("tenant_id", access.tenantId).eq("site_id", input.siteId)
        .eq("entity_type", "message_campaign").eq("entity_id", String(campaignId))
        .eq("action", "send_manual").order("created_at", { ascending: false }).limit(1).maybeSingle();
      if (previousAudit.error) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر استرجاع تدقيق نتيجة الحملة السابقة."});
      const rawPreviousReviewFailed = Number((previousAudit.data?.metadata as any)?.reviewPersistenceFailed ?? 0);
      const previousReviewFailed = Number.isFinite(rawPreviousReviewFailed) ? Math.max(0,Math.trunc(rawPreviousReviewFailed)) : 0;
      const reviewPersistenceFailed = previousReviewFailed + countUnconfirmedNeedsReviewPersistence(resumedResult.results);
      const needsReview = effectiveNeedsReviewCount(liveCounts.needsReview,resumedResult.results);
      await writeSupabaseAudit({
        userId:ctx.user.id,tenantId:access.tenantId,siteId:input.siteId,entityType:"message_campaign",
        entityId:String(campaignId),action:"send_manual_replay",
        metadata:{operationId:input.operationId,replayed:true,resumedPending:pendingIds.length,status:replayRow.status,
          submitted:resumedResult.submitted,failed:resumedResult.failed,skipped:resumedResult.skipped,needsReview,reviewPersistenceFailed},
      });
      // Preserve the idempotent result contract when there was nothing pending to resume.
      if (pendingIds.length === 0) {
        return {campaignId,operationId:input.operationId,status:liveCounts.pending + liveCounts.processing > 0 ? "processing" : liveCounts.status,
          requested:liveCounts.requested,submitted:liveCounts.submitted,failed:liveCounts.failed,skipped:liveCounts.skipped,
          pending:liveCounts.pending,processing:liveCounts.processing,needsReview:Math.max(liveCounts.needsReview,needsReview),
          reviewPersistenceFailed,results:[],replayed:true};
      }
      return {
        campaignId,operationId:input.operationId,status:liveCounts.pending + liveCounts.processing > 0 ? "processing" : liveCounts.status,
        requested:liveCounts.requested,submitted:liveCounts.submitted,failed:liveCounts.failed,skipped:liveCounts.skipped,
        pending:liveCounts.pending,processing:liveCounts.processing,needsReview:Math.max(liveCounts.needsReview,needsReview),
        reviewPersistenceFailed,results:resumedResult.results,replayed:true,resumedPending:pendingIds.length,
      };
    }

    const admin = supabaseAdmin();
    const notificationIds = await getCompleteCampaignRecipientIds(admin, campaignId, row.queued);
    const statuses = await getCompleteCampaignStatuses(admin, access.tenantId, notificationIds);
    // A concurrent exact replay can have already advanced a freshly prepared row.
    // Use the same pending-only admission as resume; failed retries stay explicit.
    const pendingIds = selectCampaignStatusIds(statuses, "pending");
    const result=pendingIds.length?await processNotificationIdsInBatches(access.tenantId,ctx.user.id,pendingIds):{requested:0,submitted:0,failed:0,skipped:0,needsReview:0,reviewPersistenceFailed:0,results:[]};
    const refreshed = await supabaseAdmin().rpc("powerhub_refresh_message_campaign", {
      p_tenant_id: access.tenantId, p_site_id: input.siteId, p_campaign_id: campaignId,
    });
    if (refreshed.error) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر تحديث الحالة النهائية للحملة."});
    const finalRow = Array.isArray(refreshed.data) ? refreshed.data[0] : refreshed.data;
    if(!finalRow) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"لم تُعد قاعدة البيانات الحالة النهائية للحملة."});
    const liveCounts = await getCampaignDeliveryCounts(access.tenantId, input.siteId, campaignId);
    const needsReview = effectiveNeedsReviewCount(liveCounts.needsReview, result.results);
    const reviewPersistenceFailed = countUnconfirmedNeedsReviewPersistence(result.results);
    await writeSupabaseAudit({userId:ctx.user.id,tenantId:access.tenantId,siteId:input.siteId,entityType:"message_campaign",entityId:String(campaignId),action:"send_manual",metadata:{operationId:input.operationId,requested:row.requested,submitted:result.submitted,failed:result.failed,skipped:result.skipped,needsReview,reviewPersistenceFailed}});
    return {campaignId,operationId:input.operationId,status:liveCounts.pending + liveCounts.processing > 0 ? "processing" : liveCounts.status,requested:liveCounts.requested,submitted:liveCounts.submitted,failed:liveCounts.failed,skipped:liveCounts.skipped,pending:liveCounts.pending,processing:liveCounts.processing,needsReview:Math.max(liveCounts.needsReview,needsReview),reviewPersistenceFailed,results:result.results,replayed:false};
  }),
  history: protectedProcedure.input(z.object({
    siteId:z.number().int().positive(),
    period:z.enum(["cycle","today","custom"]).default("cycle"),
    startDate:z.string().refine(historyDateIsValid,"تاريخ غير صالح.").optional(),
    endDate:z.string().refine(historyDateIsValid,"تاريخ غير صالح.").optional(),
    type:z.enum(["all","invoice_issued","payment_reminder","payment_received","subscriber_reference","service_alert","manual","automatic"]).default("all"),
    channel:z.enum(["all","sms","whatsapp"]).default("all"),
    status:z.enum(["all","pending","processing","submitted","delivered","read","failed","needs_review"]).default("all"),
    search:z.string().trim().max(160).optional(),
    limit:z.number().int().min(10).max(100).default(50),
    offset:z.number().int().min(0).max(10000).default(0),
  })).query(async({ctx,input})=>{
    if(input.period==="custom"&&(!input.startDate||!input.endDate||input.startDate>input.endDate)){
      throw new TRPCError({code:"BAD_REQUEST",message:"حدد بداية ونهاية صحيحتين للفترة المخصصة."});
    }
    const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,["owner","manager","accountant","viewer"],"manageMessaging");
    const admin = supabaseAdmin();
    const rpcResult = await admin.rpc("powerhub_unified_messaging_history",{
      p_tenant_id:access.tenantId,p_site_id:input.siteId,p_period:input.period,
      p_start_date:input.period==="custom"?input.startDate:null,
      p_end_date:input.period==="custom"?input.endDate:null,
      p_type:input.type,p_channel:input.channel,p_status:input.status,p_search:input.search||null,
      p_limit:input.limit,p_offset:input.offset,
    });
    if (!rpcResult.error) {
      return rpcResult.data ?? {items:[],total:0,campaignCount:0,stats:{total:0,submitted:0,failed:0,pending:0,processing:0,needsReview:0,campaigns:0}};
    }
    const rpcCode = String((rpcResult.error as any).code ?? "");
    const rpcMessage = String((rpcResult.error as any).message ?? "");
    const historyRpcUnavailable = rpcCode === "PGRST202" || rpcCode === "42883"
      || /could not find the function .*powerhub_unified_messaging_history/i.test(rpcMessage);
    if (!historyRpcUnavailable) {
      throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر تحميل سجل الرسائل الموحد."});
    }
    // Production may not yet have the optional read-optimized RPC; the server-side fallback
    // applies the same tenant/site rules using existing tables and the canonical cycle RPC.
    return loadUnifiedMessageHistoryFromTables(admin, access.tenantId, input);
  }),

  campaign: protectedProcedure.input(z.object({siteId:z.number().int().positive(),operationId:z.string().uuid()})).query(async({ctx,input})=>{
    const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,["owner","manager","accountant","viewer"],"manageMessaging");
    const {data,error}=await supabaseAdmin().rpc("powerhub_unified_messaging_campaign",{p_tenant_id:access.tenantId,p_site_id:input.siteId,p_operation_id:input.operationId});
    if(error) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر تحميل نتيجة حملة المراسلات."});
    return data?.[0]??null;
  }),

  retryFailed: protectedProcedure.input(z.object({siteId:z.number().int().positive(),campaignId:z.number().int().positive()})).mutation(async({ctx,input})=>{
    const access=await requireSupabaseSiteRole(ctx.user.id,input.siteId,["owner","manager","accountant"],"manageMessaging");
    const campaign=await supabaseAdmin().from("powerhub_message_campaigns")
      .select("id,site_id,requested,queued").eq("id",input.campaignId).eq("tenant_id",access.tenantId).eq("site_id",input.siteId).maybeSingle();
    if(campaign.error) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر التحقق من نطاق الحملة."});
    if(!campaign.data) throw new TRPCError({code:"NOT_FOUND",message:"الحملة غير موجودة ضمن الفرع المحدد."});
    const admin = supabaseAdmin();
    const ids = await getCompleteCampaignRecipientIds(admin, input.campaignId, campaign.data.queued);
    try {
      parseCampaignRequestedCount(campaign.data.requested, ids.length);
    } catch {
      throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر التحقق من العدد الأصلي لمستلمي الحملة."});
    }
    const statuses = await getCompleteCampaignStatuses(admin, access.tenantId, ids);
    const failedIds = selectCampaignStatusIds(statuses, "failed");
    const result=failedIds.length?await processNotificationIdsInBatches(access.tenantId,ctx.user.id,failedIds):{requested:0,submitted:0,failed:0,skipped:0,needsReview:0,reviewPersistenceFailed:0,results:[]};
    const refreshed = await supabaseAdmin().rpc("powerhub_refresh_message_campaign", {
      p_tenant_id: access.tenantId, p_site_id: input.siteId, p_campaign_id: input.campaignId,
    });
    if (refreshed.error) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"تعذر تحديث نتيجة إعادة المحاولة."});
    const finalRow = Array.isArray(refreshed.data) ? refreshed.data[0] : refreshed.data;
    if(!finalRow) throw new TRPCError({code:"INTERNAL_SERVER_ERROR",message:"لم تُعد قاعدة البيانات نتيجة إعادة المحاولة."});
    const requested=failedIds.length;
    const liveCounts = await getCampaignDeliveryCounts(access.tenantId, input.siteId, input.campaignId);
    const needsReview = effectiveNeedsReviewCount(liveCounts.needsReview, result.results);
    const reviewPersistenceFailed = countUnconfirmedNeedsReviewPersistence(result.results);
    await writeSupabaseAudit({userId:ctx.user.id,tenantId:access.tenantId,siteId:input.siteId,entityType:"message_campaign",entityId:String(input.campaignId),action:"retry_failed",metadata:{requested,submitted:result.submitted,failed:result.failed,skipped:result.skipped,needsReview,reviewPersistenceFailed}});
    return {requested,submitted:result.submitted,failed:result.failed,skipped:result.skipped,needsReview,reviewPersistenceFailed,results:result.results,campaignStatus:liveCounts.pending + liveCounts.processing > 0 ? "processing" : liveCounts.status};
  }),
});
