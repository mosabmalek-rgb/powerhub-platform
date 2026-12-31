import { cleanLaunchMessagingBlocked } from "./launch-messaging-admission";
import { TRPCError } from "@trpc/server";
import { decryptTenantCredential } from "./tenant-crypto";
import { supabaseAdmin } from "./supabase-admin";
import { checkTweetSmsBalance, sendTweetSms, type TweetSmsCredentials } from "./tweetsms-client";
import { normalizeInternationalPhone } from "../shared/phone";
import { writeSupabaseAudit } from "./powerhub-supabase";

type SafeSupabaseWorkerError = { code?: string | null; message?: string | null } | null | undefined;

function logSupabaseWorkerQueryFailure(operation: string, error: SafeSupabaseWorkerError): void {
  const rawCode = typeof error?.code === "string" ? error.code : "";
  const rawMessage = typeof error?.message === "string" ? error.message : "Unknown Supabase error";
  const safeMessage = rawMessage
    .replace(/(\bbearer\s+)[^\s,;]+/gi, "$1[REDACTED]")
    .replace(/\b(api[_ -]?key|secret|password|token)\b\s*[:=]\s*[^\s,;]+/gi, "$1=[REDACTED]")
    .slice(0, 500);
  console.error(`[notification-worker] ${operation} failed`, {
    code: /^[A-Z0-9_]{2,16}$/.test(rawCode) ? rawCode : "unknown",
    message: safeMessage,
  });
}

// Never interpret booleans, fractional or non-canonical string values as persisted IDs.
function canonicalQueueId(value: unknown): number | null {
  if (typeof value !== "number" && !(typeof value === "string" && /^[1-9][0-9]*$/.test(value))) return null;
  const id = Number(value);
  return Number.isSafeInteger(id) && id > 0 ? id : null;
}
function uniqueQueueRows(data: unknown, requiredKeys: string[], maximum: number): data is Record<string, unknown>[] {
  if (!Array.isArray(data) || data.length > maximum) return false;
  const seen = new Set<number>();
  for (const row of data) {
    if (!row || typeof row !== "object" || Array.isArray(row) ||
        requiredKeys.some(key => canonicalQueueId(row[key]) === null)) return false;
    const id = canonicalQueueId(row.id);
    if (id === null || seen.has(id)) return false;
    seen.add(id);
  }
  return true;
}

type ReviewPersistenceState = "persisted" | "not_persisted" | "unknown";
type DispatchResult = { status: "submitted" | "failed" | "skipped" | "needs_review"; providerMessageId?: string | null; error?: string; reviewPersistenceState?: ReviewPersistenceState };
type SmsClaim = {
  notification_id: number;
  tenant_id: number;
  recipient: string;
  rendered_text: string;
  api_endpoint: string;
  credential_ciphertext: string;
  credential_iv: string;
  sender_name: string;
  attempt_number: number;
  character_count: number;
  segment_count: number;
};

function smsNeedsReviewWasPersisted(data: unknown): boolean {
  const row = Array.isArray(data) ? data[0] : data;
  return Boolean(row && typeof row === "object" && "status" in row && (row as { status?: unknown }).status === "needs_review");
}

type ReviewPersistenceCheck = { state: ReviewPersistenceState; resolvedStatus?: string; providerMessageId?: string | null };

async function markSmsNeedsReviewAndVerify(
  actorUserId: number,
  claim: SmsClaim,
  errorMessage: string,
  providerMessageId: string | null,
): Promise<ReviewPersistenceCheck> {
  const admin = supabaseAdmin();
  try {
    const { data, error } = await admin.rpc("powerhub_mark_sms_needs_review", {
      p_user_id: actorUserId, p_notification_id: claim.notification_id,
      p_attempt_number: claim.attempt_number, p_error: errorMessage,
      p_provider_message_id: providerMessageId,
    });
    if (!error && smsNeedsReviewWasPersisted(data)) return { state: "persisted", resolvedStatus: "needs_review", providerMessageId };
  } catch {
    // A rejected transport promise is also ambiguous: the transaction may
    // already have committed. Do not infer a failed send from the exception.
  }

  // The DB transaction can commit while its RPC response is lost. Read back the row before counting it.
  try {
    const { data: current, error: verifyError } = await admin.from("notification_messages")
      .select("status,provider_message_id")
      .eq("tenant_id", claim.tenant_id)
      .eq("id", claim.notification_id)
      .maybeSingle();
    if (verifyError || !current) return { state: "unknown" };
    const status = String(current.status ?? "");
    if (status === "needs_review" || ["submitted", "delivered", "read"].includes(status)) {
      return { state: "persisted", resolvedStatus: status, providerMessageId: current.provider_message_id ?? providerMessageId };
    }
    if (["pending", "processing", "failed"].includes(status)) return { state: "not_persisted" };
  } catch {
    // The read-back is unavailable; keep the result explicitly unconfirmed.
  }
  return { state: "unknown" };
}

export function countUnpersistedNeedsReview(results: ReadonlyArray<{ status: string; reviewPersistenceState?: ReviewPersistenceState }>): number {
  return results.filter((result) => result.status === "needs_review" && result.reviewPersistenceState === "not_persisted").length;
}

export function countUnconfirmedNeedsReviewPersistence(results: ReadonlyArray<{ status: string; reviewPersistenceState?: ReviewPersistenceState }>): number {
  return results.filter((result) => result.status === "needs_review" && result.reviewPersistenceState !== "persisted").length;
}

export function effectiveNeedsReviewCount(persistedCount: unknown, results: ReadonlyArray<{ status: string; reviewPersistenceState?: ReviewPersistenceState }>): number {
  const parsedPersistedCount = Number(persistedCount ?? 0);
  const persisted = Number.isFinite(parsedPersistedCount) ? Math.max(0, Math.trunc(parsedPersistedCount)) : 0;
  return persisted + countUnpersistedNeedsReview(results);
}

export function tweetSmsProviderStatus(ok: boolean): "submitted" | "failed" {
  return ok ? "submitted" : "failed";
}

/** توافق قراءة بيانات القناة الموروثة فقط؛ لا تستعملها أي عملية إرسال في هذا الإصدار. */
export function parseWhatsAppCredential(raw: string, _iv: string): { accessToken: string; appSecret?: string } {
  try {
    const parsed = JSON.parse(raw) as { accessToken?: unknown; appSecret?: unknown };
    if (typeof parsed.accessToken === "string" && parsed.accessToken.trim()) {
      return { accessToken: parsed.accessToken, ...(typeof parsed.appSecret === "string" && parsed.appSecret.trim() ? { appSecret: parsed.appSecret } : {}) };
    }
  } catch { /* A legacy raw token remains supported for non-sending compatibility checks. */ }
  return { accessToken: raw };
}

function decryptTweetSmsCredentials(ciphertext: string, iv: string): TweetSmsCredentials {
  const raw = decryptTenantCredential(ciphertext, iv);
  try {
    const credentials = JSON.parse(raw) as Partial<TweetSmsCredentials>;
    if (typeof credentials.apiKey === "string" && credentials.apiKey.trim()) {
      return { apiKey: credentials.apiKey, ...(typeof credentials.apiSecret === "string" && credentials.apiSecret.trim() ? { apiSecret: credentials.apiSecret } : {}) };
    }
  } catch { /* Credentials are deliberately not surfaced in errors or logs. */ }
  throw new TRPCError({ code: "PRECONDITION_FAILED", message: "بيانات TweetSMS المشفرة غير صالحة؛ احفظ مفتاح المولد من جديد." });
}

function rpcErrorMessage(error: { message?: string } | null, fallback: string) {
  const code = error?.message ?? "";
  if (code === "SMS_PAYMENT_RECEIPT_SOURCE_INVALID") return "لم يُرسل الإيصال لأن مصدر الدفعة غير صالح. راجع سجل الدفعة قبل المحاولة مجدداً.";
  if (code === "SMS_OVERDUE_INVOICE_NO_LONGER_ELIGIBLE") return "لم يُرسل تذكير التأخر لأن الفاتورة لم تعد مستحقة.";
  if (code === "SMS_AUTOMATION_PROVENANCE_UNVERIFIED") return "تحتاج الرسالة الآلية إلى مراجعة مصدرها قبل الإرسال.";
  if (code === "SMS_ACCOUNT_UNRESOLVED_PROVIDER_CUSTODY") return "توجد رسالة سابقة بنتيجة إرسال غير مؤكدة؛ راجعها قبل إرسال رسالة جديدة لهذا المولد.";
  if (code === "SMS_FEATURE_DISABLED") return "قناة SMS غير مفعّلة لهذا المولد؛ لم تُرسل الرسالة.";
  if (code.includes("SMS_QUOTA_EXCEEDED")) return "لا يكفي رصيد الرسائل لهذا المولد بعد احتساب أجزاء الرسالة.";
  if (code.includes("TWEETSMS_ACCOUNT_NOT_ACTIVE")) return "حساب TweetSMS لهذا المولد غير مفعل أو لم يجتز فحص الجاهزية.";
  if (code.includes("MESSAGING_PERMISSION_REQUIRED")) return "لا تملك صلاحية إدارة الرسائل ضمن هذا الفرع.";
  if (code.includes("NOTIFICATION_NOT_READY")) return "هذه الرسالة قيد المعالجة أو أُرسلت سابقاً.";
  if (code.includes("SMS_RENDERED_TEXT_REQUIRED")) return "نص SMS غير جاهز للإرسال.";
  return fallback;
}

/**
 * Performs only an explicitly requested send. It is never a background worker:
 * the caller must provide the authenticated actor responsible for the audit row.
 */
export async function processNotificationById(notificationId: number, actorUserId?: number): Promise<DispatchResult> {
  if (!Number.isInteger(actorUserId) || !actorUserId || actorUserId < 1) {
    return { status: "skipped", error: "يلزم منفذ مصادق عليه لمعالجة رسالة SMS." };
  }
  if (cleanLaunchMessagingBlocked()) {
    return { status: "skipped", error: "إرسال SMS غير مفعّل أثناء تجهيز قاعدة الإطلاق؛ لم تُحجز الرسالة ولم يُتصل بالمزوّد." };
  }
  // Isolated acceptance can disable real SMS independently of the hosting vendor.
  if (process.env.POWERHUB_BLOCK_REAL_SMS === "true") {
    return { status: "skipped", error: "إرسال SMS الحقيقي معطل في بيئة الاختبار؛ لم يُحجز سجل الرسالة ولم يُتصل بمزود الرسائل." };
  }
  // A Pages preparation deployment may be marked as production; its
  // send admission must not rely on the Vercel preview classification.
  if (process.env.POWERHUB_CLOUDFLARE_PAGES === "1" &&
      process.env.POWERHUB_PAGES_SMS_DISPATCH !== "enabled") {
    return { status: "skipped", error: "إرسال SMS غير مفعّل على Cloudflare Pages؛ لم تُحجز الرسالة ولم يُتصل بالمزوّد." };
  }
  // Never reach the database claim or external provider from a Preview deployment
  // unless a dedicated, explicitly opted-in test is intended.
  if (process.env.VERCEL_ENV === "preview" && process.env.POWERHUB_ALLOW_PREVIEW_SMS !== "true") {
    return { status: "skipped", error: "إرسال SMS الحقيقي معطل في بيئة المعاينة؛ لم يُحجز سجل الرسالة ولم يُتصل بمزود الرسائل." };
  }
  const admin = supabaseAdmin();
  const { data: rawClaim, error: claimError } = await admin.rpc("powerhub_claim_sms_notification", {
    p_user_id: actorUserId, p_notification_id: notificationId,
  });
  const claim = (rawClaim as SmsClaim[] | null)?.[0];
  if (claimError || !claim) return { status: "skipped", error: rpcErrorMessage(claimError, "تعذر حجز رسالة SMS للإرسال.") };

  let sent = false;
  let providerAccepted = false;
  let providerRequestStarted = false;
  let providerResponseReceived = false;
  let providerMessageId: string | null = null;
  let sendError: string | null = null;
  let uncertaintyError: string | null = null;

  try {
    const credentials = decryptTweetSmsCredentials(claim.credential_ciphertext, claim.credential_iv);
    const balanceBefore = await checkTweetSmsBalance({ endpoint: claim.api_endpoint, credentials });
    if (!balanceBefore.ok || balanceBefore.balance === undefined) {
      throw new Error("تعذر قراءة رصيد TweetSMS قبل الإرسال؛ لم يبدأ طلب المزود.");
    }

    const started = await admin.rpc("powerhub_mark_sms_provider_request_started", {
      p_user_id: actorUserId, p_notification_id: claim.notification_id, p_attempt_number: claim.attempt_number,
    });
    if (started.error || started.data !== true) {
      throw new Error(rpcErrorMessage(started.error, "تعذر تثبيت بدء طلب TweetSMS؛ لم يبدأ الإرسال حمايةً من التكرار."));
    }
    providerRequestStarted = true;

    let providerResult: Awaited<ReturnType<typeof sendTweetSms>>;
    try {
      providerResult = await sendTweetSms({
        endpoint: claim.api_endpoint, credentials, sender: claim.sender_name,
        message: claim.rendered_text, recipient: normalizeInternationalPhone(claim.recipient),
      });
      providerResponseReceived = true;
    } catch (cause) {
      uncertaintyError = cause instanceof Error ? cause.message.slice(0, 2000) : "انقطع الاتصال أثناء طلب TweetSMS؛ قد يكون المزود قد قبل الرسالة.";
      providerResult = { ok: false, code: null, message: uncertaintyError };
    }

    // Preserve provider identifiers even for ambiguous responses; they are crucial
    // for manual reconciliation and must not be discarded just because status is unclear.
    providerMessageId = providerResult.providerMessageId ?? null;

    if (!uncertaintyError && providerResult.ambiguous) {
      uncertaintyError = providerResult.message || "أعاد مزود TweetSMS استجابة HTTP غير حاسمة بعد بدء طلب الإرسال.";
    } else if (!uncertaintyError && !providerResult.ok) {
      sendError = providerResult.message || "رفض مزود TweetSMS الإرسال.";
    } else if (!uncertaintyError && providerResult.ok) {
      providerAccepted = true;
      let balanceAfter: Awaited<ReturnType<typeof checkTweetSmsBalance>> | null = null;
      try {
        balanceAfter = await checkTweetSmsBalance({ endpoint: claim.api_endpoint, credentials });
      } catch (cause) {
        uncertaintyError = cause instanceof Error ? cause.message.slice(0, 2000) : "تعذر التحقق من خصم رصيد TweetSMS بعد قبول الرسالة.";
      }

      if (!uncertaintyError && (!balanceAfter?.ok || balanceAfter.balance === undefined)) {
        uncertaintyError = "قبل TweetSMS الرسالة لكن تعذر التحقق من خصم الرصيد؛ يلزم مراجعة النتيجة.";
      } else if (!uncertaintyError && balanceAfter && balanceAfter.balance! >= balanceBefore.balance!) {
        uncertaintyError = "قبل TweetSMS الرسالة لكن لم يثبت خصم الرصيد؛ يلزم مراجعة النتيجة قبل أي إعادة محاولة.";
      } else if (!uncertaintyError) {
        sent = true;
      }
    }
  } catch (cause) {
    const message = cause instanceof Error ? cause.message.slice(0, 2000) : "فشل غير معروف عند معالجة رسالة SMS.";
    if (providerRequestStarted && !providerResponseReceived) uncertaintyError = message;
    else if (providerAccepted) uncertaintyError = message;
    else sendError = message;
  }

  if (uncertaintyError || (providerAccepted && !sent)) {
    const review = await markSmsNeedsReviewAndVerify(actorUserId, claim,
      uncertaintyError ?? "قبل TweetSMS الرسالة ولم تكتمل مصالحة التسليم؛ يلزم مراجعة النتيجة.", providerMessageId);
    if (providerAccepted && ["submitted", "delivered", "read"].includes(review.resolvedStatus ?? "")) {
      return { status: "submitted", providerMessageId: review.providerMessageId ?? providerMessageId };
    }
    const error = review.state === "persisted"
      ? "قد يكون مزود الرسائل قد قبل الطلب؛ أوقفت إعادة المحاولة التلقائية وتحتاج الرسالة إلى مراجعة."
      : review.state === "not_persisted"
        ? "نتيجة الإرسال غير مؤكدة ولم تُحفظ حالة المراجعة؛ لا تعاود الإرسال، وتحقق من سجل التدقيق والحالة قبل أي إجراء."
        : "نتيجة الإرسال غير مؤكدة وتعذر التحقق من حالة قاعدة البيانات؛ لا تعاود الإرسال حتى تُراجع حالة الرسالة وسجل التدقيق.";
    return { status: "needs_review", reviewPersistenceState: review.state, error };
  }

  let finishConfirmed = false;
  try {
    const { data: rawFinish, error: finishError } = await admin.rpc("powerhub_finish_sms_notification", {
      p_user_id: actorUserId, p_notification_id: claim.notification_id, p_attempt_number: claim.attempt_number,
      p_success: sent, p_provider_message_id: providerMessageId, p_error: sendError,
    });
    finishConfirmed = !finishError && Boolean((rawFinish as unknown[] | null)?.[0]);
  } catch {
    // Treat a rejected transport promise just like an unconfirmed RPC result.
    // If the provider request started, the existing reconciliation path applies.
  }
  if (!finishConfirmed) {
    if (providerRequestStarted) {
      const review = await markSmsNeedsReviewAndVerify(actorUserId, claim,
        "تعذر تثبيت نهاية محاولة بدأت لدى مزود SMS؛ أوقفت إعادة المحاولة التلقائية حمايةً من الإرسال المكرر.", providerMessageId);
      if (sent && ["submitted", "delivered", "read"].includes(review.resolvedStatus ?? "")) {
        return { status: "submitted", providerMessageId: review.providerMessageId ?? providerMessageId };
      }
      const error = review.state === "persisted"
        ? "تعذر تثبيت نتيجة محاولة SMS؛ تم عزلها للمراجعة دون إعادة إرسال تلقائية."
        : review.state === "not_persisted"
          ? "تعذر تثبيت نتيجة محاولة SMS ولم تُحفظ حالة المراجعة؛ نتيجة التسليم غير مؤكدة. لا تعاود الإرسال قبل مراجعة الحالة."
          : "تعذر تثبيت نتيجة محاولة SMS ولم يمكن التحقق من حالة قاعدة البيانات؛ لا تعاود الإرسال قبل مراجعة سجل التدقيق والحالة.";
      return { status: "needs_review", reviewPersistenceState: review.state, error };
    }
    return { status: "failed", error: "تعذر تثبيت نتيجة الإرسال؛ راجع سجل التدقيق قبل إعادة المحاولة." };
  }
  if (!sent) return { status: "failed", error: sendError ?? "رفض مزود TweetSMS الإرسال." };
  return { status: "submitted", providerMessageId };
}
// The router must resolve tenant, branch, failed status, and invoice scope first.
export async function processScopedFailedInvoiceSmsRetries(
  eligibleIds: readonly number[],
  actorUserId: number,
  dispatch = processNotificationById,
) {
  const results: Array<
    { notificationId: number; status: DispatchResult["status"]; result: DispatchResult } |
    { notificationId: number; status: "failed"; error: string }
  > = [];
  for (const notificationId of eligibleIds) {
    try {
      const result = await dispatch(notificationId, actorUserId);
      results.push({ notificationId, status: result.status, result });
    } catch {
      results.push({ notificationId, status: "failed", error: "تعذر إعادة الإرسال؛ راجع سجل الرسالة." });
    }
  }
  return {
    submitted: results.filter(row => row.status === "submitted").length,
    failed: results.filter(row => row.status === "failed").length,
    skipped: results.filter(row => row.status === "skipped").length,
    needsReview: results.filter(row => row.status === "needs_review").length,
    results,
  };
}

export async function processNotificationQueueForTenant(tenantId: number, actorUserId: number, notificationIds: number[]) {
  if (!Number.isInteger(tenantId) || tenantId < 1) throw new TRPCError({ code: "BAD_REQUEST", message: "المولد غير صالح." });
  const uniqueIds = Array.from(new Set(notificationIds)).slice(0, 50);
  // Balance-deduction confirmation is account-scoped. Process one message at a time
  // per tenant so concurrent sends cannot hide one another's balance change.
  const results: Array<{ notificationId: number } & DispatchResult> = [];
  for (const notificationId of uniqueIds) {
    results.push({ notificationId, ...await processNotificationById(notificationId, actorUserId) });
  }
  return {
    requested: uniqueIds.length,
    submitted: results.filter((result) => result.status === "submitted").length,
    failed: results.filter((result) => result.status === "failed").length,
    skipped: results.filter((result) => result.status === "skipped").length,
    needsReview: results.filter((result) => result.status === "needs_review").length,
    results,
  };
}



/**
 * Dispatches queued unified SMS messages without touching the legacy invoice path.
 * The query is intentionally bounded; the next protected cron run continues the queue.
 */
export async function processAutomaticUnifiedNotifications(now = new Date()) {
  if (cleanLaunchMessagingBlocked()) {
    throw new TRPCError({ code: "PRECONDITION_FAILED", message: "المعالجة المجدولة غير مفعّلة أثناء تجهيز قاعدة الإطلاق." });
  }
  const admin = supabaseAdmin();
  const { error: reclaimError } = await admin.rpc("powerhub_reclaim_stale_sms_notifications", { p_limit: 200 });
  if (reclaimError) { logSupabaseWorkerQueryFailure("unified stale-message reclaim", reclaimError); throw new Error("تعذر استرداد رسائل المراسلة الموحدة العالقة قبل بدء الدورة."); }

  const { data: messages, error: messagesError } = await admin
    .from("notification_messages")
    .select("id,tenant_id,subscriber_id")
    .eq("channel", "sms")
    .in("send_type", ["automatic", "scheduled"])
    .neq("event_type", "invoice_issued")
    .eq("status", "pending")
    .not("scheduled_at", "is", null)
    .lte("scheduled_at", now.toISOString())
    .order("scheduled_at", { ascending: true })
    .order("id", { ascending: true })
    .limit(200);
  if (messagesError) { logSupabaseWorkerQueryFailure("unified pending-message query", messagesError); throw new Error("تعذر تحميل رسائل المراسلة الموحدة المعلقة."); }

  const { data: actor, error: actorError } = await admin.from("users")
    .select("id")
    .eq("account_status", "active")
    .in("platform_role", ["platform_owner", "platform_admin"])
    .order("id", { ascending: true })
    .limit(1)
    .maybeSingle();
  if (actorError) { logSupabaseWorkerQueryFailure("unified platform actor lookup", actorError); throw new Error("تعذر تحديد منفذ المعالجة المركزي للمراسلات الموحدة."); }
  if (!actor || canonicalQueueId(actor.id) === null) throw new Error("لا يوجد حساب آدمن منصة نشط لمعالجة المراسلات الموحدة.");

  if (!uniqueQueueRows(messages, ["id","tenant_id","subscriber_id"], 200)) throw new Error("تعذر تأكيد قائمة الرسائل المعلقة.");
  const notificationRows = messages;
  let blockedScopes = 0;
  const subscriberIds = Array.from(new Set(notificationRows.map(row => Number(row.subscriber_id))));
  const requestedSubscribers = new Set(subscriberIds);
  const originalSubscriberByMessage = new Map(notificationRows.map(row => [Number(row.id), Number(row.subscriber_id)]));
  const { data: subscribers, error: subscribersError } = subscriberIds.length
    ? await admin.from("subscribers").select("id,tenant_id,site_id").in("id", subscriberIds)
    : { data: [], error: null };
  if (subscribersError) { logSupabaseWorkerQueryFailure("unified subscriber-scope query", subscribersError); throw new Error("تعذر التحقق من فروع رسائل المراسلة الموحدة."); }
  if (!uniqueQueueRows(subscribers, ["id","tenant_id","site_id"], subscriberIds.length) ||
      subscribers.some(row => !requestedSubscribers.has(Number(row.id)))) {
    throw new Error("تعذر تأكيد هويات مشتركي المراسلات الموحدة.");
  }
  const subscriberScope = new Map(subscribers.map(row => [Number(row.id), { tenantId: Number(row.tenant_id), siteId: Number(row.site_id) }]));
  const byScope = new Map<string, { tenantId: number; siteId: number; ids: number[] }>();
  for (const row of notificationRows) {
    const tenantId = Number(row.tenant_id);
    const notificationId = Number(row.id);
    const scope = subscriberScope.get(Number(row.subscriber_id));
    if (!scope || scope.tenantId !== tenantId || canonicalQueueId(scope.siteId) === null) {
      blockedScopes++;
      continue;
    }
    const key = `${tenantId}:${scope.siteId}`;
    const group = byScope.get(key) ?? { tenantId, siteId: scope.siteId, ids: [] };
    group.ids.push(notificationId);
    byScope.set(key, group);
  }

  const results: Array<{ tenantId: number; siteId: number; scanned: number; submitted: number; failed: number; skipped: number; needsReview: number; auditState: "recorded" | "unconfirmed" }> = [];
  for (const { tenantId, siteId, ids: notificationIds } of [...byScope.values()].sort((a, b) => a.tenantId - b.tenantId || a.siteId - b.siteId)) {
    // Re-read the tenant scope before invoking the worker. Never hand a mixed-tenant
    // ID list to a tenant worker, even if the queue changed between the two reads.
    const { data: scopedRows, error: scopeError } = await admin.from("notification_messages")
      .select("id,subscriber_id")
      .eq("tenant_id", tenantId)
      .in("id", notificationIds)
      .eq("channel", "sms")
      .in("send_type", ["automatic", "scheduled"])
      .neq("event_type", "invoice_issued")
      .eq("status", "pending")
      .not("scheduled_at", "is", null)
      .lte("scheduled_at", now.toISOString());
    if (scopeError) { logSupabaseWorkerQueryFailure("unified message tenant-scope recheck", scopeError); throw new Error("تعذر التحقق من عزل مستأجر رسائل المراسلة الموحدة."); }
    const expectedIds = new Set(notificationIds);
    if (!uniqueQueueRows(scopedRows, ["id","subscriber_id"], notificationIds.length) ||
        scopedRows.some(row => !expectedIds.has(Number(row.id)) ||
          originalSubscriberByMessage.get(Number(row.id)) !== Number(row.subscriber_id) ||
          subscriberScope.get(Number(row.subscriber_id))?.tenantId !== tenantId ||
          subscriberScope.get(Number(row.subscriber_id))?.siteId !== siteId)) {
      blockedScopes += notificationIds.length;
      continue;
    }
    // Missing rows can legitimately have been claimed since the scan. Only
    // exact surviving identities may be dispatched; do not retry missing rows.
    const scopedIds = scopedRows.map(row => Number(row.id));
    if (!scopedIds.length) continue;

    const totals = { requested: 0, submitted: 0, failed: 0, skipped: 0, needsReview: 0 };
    for (let offset = 0; offset < scopedIds.length; offset += 50) {
      const batch = scopedIds.slice(offset, offset + 50);
      const result = await processNotificationQueueForTenant(tenantId, Number(actor.id), batch);
      totals.requested += result.requested;
      totals.submitted += result.submitted;
      totals.failed += result.failed;
      totals.skipped += result.skipped;
      totals.needsReview += result.needsReview ?? 0;
    }
    const summary = {
      tenantId,
      siteId,
      scanned: scopedIds.length,
      submitted: totals.submitted,
      failed: totals.failed,
      skipped: totals.skipped,
      needsReview: totals.needsReview,
    };
    let auditState: "recorded" | "unconfirmed" = "unconfirmed";
    try {
      await writeSupabaseAudit({
        userId: Number(actor.id),
        tenantId,
        siteId,
        entityType: "unified_notification_dispatcher",
        entityId: `cron:${now.toISOString()}`,
        action: "dispatch",
        metadata: summary,
      });
      auditState = "recorded";
    } catch {
      // Dispatch has already finished. An audit transport failure may be
      // ambiguous; do not resend or retry the insert blindly, and do not
      // prevent unrelated scopes from being processed.
      logSupabaseWorkerQueryFailure("unified dispatch audit", undefined);
    }
    results.push({ ...summary, auditState });
  }

  return {
    dueScan: { observed: notificationRows.length, limit: 200, limitReached: notificationRows.length === 200 },
    blockedScopes,
    unconfirmedAudits: results.filter(row => row.auditState === "unconfirmed").length,
    scanned: results.reduce((sum, row) => sum + row.scanned, 0),
    submitted: results.reduce((sum, row) => sum + row.submitted, 0),
    failed: results.reduce((sum, row) => sum + row.failed, 0),
    skipped: results.reduce((sum, row) => sum + row.skipped, 0),
    needsReview: results.reduce((sum, row) => sum + row.needsReview, 0),
    results,
  };
}

export async function processAutomaticInvoiceNotifications(now = new Date()) {
  if (cleanLaunchMessagingBlocked()) {
    throw new TRPCError({ code: "PRECONDITION_FAILED", message: "المعالجة المجدولة غير مفعّلة أثناء تجهيز قاعدة الإطلاق." });
  }
  const admin = supabaseAdmin();

  const { error: reclaimError } = await admin.rpc("powerhub_reclaim_stale_sms_notifications", { p_limit: 200 });
  if (reclaimError) { logSupabaseWorkerQueryFailure("invoice SMS stale-message reclaim", reclaimError); throw new Error("تعذر استرداد رسائل SMS العالقة قبل بدء الدورة."); }

  // Business rule: the only automatic SMS is invoice_issued.
  // The cron is an internal dispatcher only; tenant-configured cycles are enforced by scheduled_at.
  const { data: messages, error: messagesError } = await admin
    .from("notification_messages")
    .select("id, tenant_id")
    .eq("channel", "sms")
    .eq("event_type", "invoice_issued")
    .eq("status", "pending")
    // Legacy rows may predate scheduled_at. Treat them as immediately due;
    // the reconciliation migration backfills the column for future runs.
    .or(`scheduled_at.is.null,scheduled_at.lte.${now.toISOString()}`)
    .order("scheduled_at", { ascending: true })
    .order("created_at", { ascending: true })
    .order("id", { ascending: true })
    .limit(200);

  if (messagesError) { logSupabaseWorkerQueryFailure("invoice SMS pending-message query", messagesError); throw new Error("تعذر تحميل رسائل فواتير SMS المعلقة."); }

  const { data: actor, error: actorError } = await admin
    .from("users")
    .select("id")
    .eq("account_status", "active")
    .in("platform_role", ["platform_owner", "platform_admin"])
    .order("id", { ascending: true })
    .limit(1)
    .maybeSingle();

  if (actorError) { logSupabaseWorkerQueryFailure("invoice SMS platform actor lookup", actorError); throw new Error("تعذر تحديد منفذ المعالجة المركزي."); }
  if (!actor || canonicalQueueId(actor.id) === null) throw new Error("لا يوجد حساب آدمن منصة نشط لمعالجة طابور SMS.");

  if (!uniqueQueueRows(messages, ["id","tenant_id"], 200)) throw new Error("تعذر تأكيد هويات طابور فواتير SMS.");
  const byTenant = new Map<number, number[]>();
  for (const row of messages) {
    const tenantId = Number(row.tenant_id);
    const id = Number(row.id);
    const ids = byTenant.get(tenantId) ?? [];
    ids.push(id);
    byTenant.set(tenantId, ids);
  }

  const processTenant = async ([tenantId, ids]: [number, number[]]) => {
    // Preserve the existing per-tenant budget and report work deferred from this scan.
    const uniqueIds = Array.from(new Set(ids));
    const result = await processNotificationQueueForTenant(tenantId, Number(actor.id), uniqueIds);
    const summary = {
      tenantId,
      scanned: result.requested,
      deferred: uniqueIds.length - result.requested,
      submitted: result.submitted,
      failed: result.failed,
      skipped: result.skipped,
      needsReview: result.needsReview ?? 0,
    };

    // Keep the existing operational audit trail, but explicitly identify this
    // as internal queue processing rather than a tenant-configured schedule.
    let auditState: "recorded" | "not_configured" | "unconfirmed" = "unconfirmed";
    try {
      const configuration = await admin
        .from("tenant_messaging_configurations")
        .select("id")
        .eq("tenant_id", tenantId)
        .eq("channel", "sms")
        .maybeSingle();

      if (configuration.error) {
        logSupabaseWorkerQueryFailure("invoice SMS schedule configuration lookup", configuration.error);
      } else if (!configuration.data?.id) {
        auditState = "not_configured";
      } else {
        const audit = await admin.from("messaging_schedule_runs").insert({
          tenant_id: tenantId,
          configuration_id: Number(configuration.data.id),
          status: result.failed || result.needsReview ? "failed" : "success",
          scanned: result.requested,
          submitted: result.submitted,
          failed: result.failed,
          skipped: result.skipped,
          error: result.needsReview ? "رسائل تحتاج مراجعة بسبب نتيجة تسليم غير مؤكدة: " + result.needsReview : null,
          task_uid: "supabase:invoice-sms-dispatch:v2",
          started_at: now.toISOString(),
          finished_at: new Date().toISOString(),
        });
        if (audit.error) {
          logSupabaseWorkerQueryFailure("invoice SMS schedule audit insert", audit.error);
        } else {
          auditState = "recorded";
        }
      }
    } catch {
      // Transport rejection may follow a committed audit insert. Do not
      // retry it blindly or change the already computed delivery result.
      logSupabaseWorkerQueryFailure("invoice SMS schedule audit transport", undefined);
    }
    return { ...summary, auditState };
  };
  const tenantEntries = Array.from(byTenant);
  const results: Awaited<ReturnType<typeof processTenant>>[] = [];
  for (let offset = 0; offset < tenantEntries.length; offset += 4) {
    results.push(...await Promise.all(tenantEntries.slice(offset, offset + 4).map(processTenant)));
  }

  return {
    dueScan: { observed: messages.length, limit: 200, limitReached: messages.length === 200 },
    processedConfigurations: results.length,
    unconfirmedAudits: results.filter(row => row.auditState === "unconfirmed").length,
    scanned: results.reduce((sum, row) => sum + row.scanned, 0),
    deferred: results.reduce((sum, row) => sum + row.deferred, 0),
    submitted: results.reduce((sum, row) => sum + row.submitted, 0),
    failed: results.reduce((sum, row) => sum + row.failed, 0),
    skipped: results.reduce((sum, row) => sum + row.skipped, 0),
    needsReview: results.reduce((sum, row) => sum + row.needsReview, 0),
    results,
  };
}

/**
 * Periodic backstop for fuel alerts. Inserts into fuel events/readings also evaluate
 * the same database function in the write transaction; this scheduled pass recovers
 * from missed triggers/deploy interruptions without sending duplicate notifications.
 */
export async function processAutomaticFuelAlertEvaluation(): Promise<{
  skipped: boolean;
  evaluatedSettings: number;
  lowLevelAlerts: number;
  abnormalConsumptionAlerts: number;
  notificationsCreated: number;
}> {
  if (cleanLaunchMessagingBlocked() || (process.env.VERCEL_ENV === "preview" && process.env.POWERHUB_ALLOW_PREVIEW_FUEL_ALERTS !== "true")) {
    return { skipped: true, evaluatedSettings: 0, lowLevelAlerts: 0, abnormalConsumptionAlerts: 0, notificationsCreated: 0 };
  }

  const { data, error } = await supabaseAdmin().rpc("powerhub_inventory_evaluate_fuel_alerts", {
    p_tenant_id: null,
    p_site_id: null,
  });
  if (error) {
    logSupabaseWorkerQueryFailure("fuel-alerts", error);
    throw new Error("تعذر تقييم تنبيهات الوقود المجدولة.");
  }

  const row = Array.isArray(data) ? data[0] : data;
  const nonNegativeCount = (value: unknown) => {
    const parsed = Number(value ?? 0);
    return Number.isFinite(parsed) ? Math.max(0, Math.trunc(parsed)) : 0;
  };
  return {
    skipped: false,
    evaluatedSettings: nonNegativeCount(row?.evaluated_settings),
    lowLevelAlerts: nonNegativeCount(row?.low_level_alerts),
    abnormalConsumptionAlerts: nonNegativeCount(row?.abnormal_consumption_alerts),
    notificationsCreated: nonNegativeCount(row?.notifications_created),
  };
}

/**
 * Periodic backstop for preventive-maintenance alerts. The RPC creates only
 * deduplicated in-app notifications; it does not invoke an SMS provider.
 */
export async function processAutomaticMaintenanceAlertEvaluation(): Promise<{
  skipped: boolean;
  alertsEvaluated: number;
  notificationsCreated: number;
}> {
  if (cleanLaunchMessagingBlocked() || (process.env.VERCEL_ENV === "preview" && process.env.POWERHUB_ALLOW_PREVIEW_MAINTENANCE_ALERTS !== "true")) {
    return { skipped: true, alertsEvaluated: 0, notificationsCreated: 0 };
  }
  const { data, error } = await supabaseAdmin().rpc("powerhub_maintenance_evaluate_due_plans", {
    p_tenant_id: null,
    p_site_id: null,
  });
  if (error) {
    logSupabaseWorkerQueryFailure("maintenance-alerts", error);
    throw new Error("تعذر تقييم تنبيهات الصيانة الوقائية المجدولة.");
  }
  const rows = Array.isArray(data) ? data : data ? [data] : [];
  return {
    skipped: false,
    alertsEvaluated: rows.length,
    notificationsCreated: rows.filter((row: { notification_created?: unknown }) => row.notification_created === true).length,
  };
}

