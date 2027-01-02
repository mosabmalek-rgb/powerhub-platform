import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({ rpc: vi.fn(), from: vi.fn() }));
const provider = vi.hoisted(() => ({ send: vi.fn(), balance: vi.fn() }));

vi.hoisted(() => { process.env.JWT_SECRET = "notification-worker-supabase-test-secret"; });
vi.mock("./supabase-admin", () => ({ supabaseAdmin: () => ({ rpc: state.rpc, from: state.from }) }));
vi.mock("./powerhub-supabase", () => ({ writeSupabaseAudit: vi.fn() }));
vi.mock("./tweetsms-client", () => ({ sendTweetSms: provider.send, checkTweetSmsBalance: provider.balance }));

import { encryptTenantCredential } from "./tenant-crypto";
import { writeSupabaseAudit } from "./powerhub-supabase";
import { INVOICE_APPLICATION_CALL_BUDGET, planInvoiceSchedulerBudgetCandidate } from "./invoice-scheduler-budget-candidate";
import { inspectMockExternalScheduleCustody } from "./external-schedule-custody-candidate";
import { countUnconfirmedNeedsReviewPersistence, countUnpersistedNeedsReview, effectiveNeedsReviewCount, processAutomaticFuelAlertEvaluation, processAutomaticInvoiceNotifications, processAutomaticMaintenanceAlertEvaluation, processAutomaticUnifiedNotifications, processNotificationById, processScopedFailedInvoiceSmsRetries } from "./notification-worker";


describe("Periodic preventive-maintenance alert evaluation", () => {
  beforeEach(() => {
    state.rpc.mockReset();
    state.from.mockReset();
    provider.send.mockReset();
    provider.balance.mockReset();
  });

  it("skips the maintenance evaluator in Preview unless explicitly opted in", async () => {
    const previousVercelEnv = process.env.VERCEL_ENV;
    const previousOptIn = process.env.POWERHUB_ALLOW_PREVIEW_MAINTENANCE_ALERTS;
    process.env.VERCEL_ENV = "preview";
    delete process.env.POWERHUB_ALLOW_PREVIEW_MAINTENANCE_ALERTS;

    try {
      await expect(processAutomaticMaintenanceAlertEvaluation()).resolves.toEqual({
        skipped: true,
        alertsEvaluated: 0,
        notificationsCreated: 0,
      });
      expect(state.rpc).not.toHaveBeenCalled();
      expect(provider.send).not.toHaveBeenCalled();
    } finally {
      if (previousVercelEnv === undefined) delete process.env.VERCEL_ENV;
      else process.env.VERCEL_ENV = previousVercelEnv;
      if (previousOptIn === undefined) delete process.env.POWERHUB_ALLOW_PREVIEW_MAINTENANCE_ALERTS;
      else process.env.POWERHUB_ALLOW_PREVIEW_MAINTENANCE_ALERTS = previousOptIn;
    }
  });

  it("invokes the global evaluator through the service-role RPC and counts created in-app alerts", async () => {
    const previousVercelEnv = process.env.VERCEL_ENV;
    process.env.VERCEL_ENV = "production";
    state.rpc.mockResolvedValueOnce({
      data: [
        { notification_created: true },
        { notification_created: false },
        { notification_created: true },
      ],
      error: null,
    });

    try {
      await expect(processAutomaticMaintenanceAlertEvaluation()).resolves.toEqual({
        skipped: false,
        alertsEvaluated: 3,
        notificationsCreated: 2,
      });
      expect(state.rpc).toHaveBeenCalledTimes(1);
      expect(state.rpc).toHaveBeenCalledWith("powerhub_maintenance_evaluate_due_plans", {
        p_tenant_id: null,
        p_site_id: null,
      });
      expect(state.from).not.toHaveBeenCalled();
      expect(provider.send).not.toHaveBeenCalled();
      expect(provider.balance).not.toHaveBeenCalled();
    } finally {
      if (previousVercelEnv === undefined) delete process.env.VERCEL_ENV;
      else process.env.VERCEL_ENV = previousVercelEnv;
    }
  });

  it("counts fuel evaluator adapter calls separately from evaluated settings", async () => {
    const previousVercelEnv = process.env.VERCEL_ENV;
    process.env.VERCEL_ENV = "production";
    state.rpc.mockResolvedValueOnce({ data: [{
      evaluated_settings: 3, low_level_alerts: 2, abnormal_consumption_alerts: 1, notifications_created: 2,
    }], error: null });
    try {
      await expect(processAutomaticFuelAlertEvaluation()).resolves.toEqual({
        skipped: false, evaluatedSettings: 3, lowLevelAlerts: 2, abnormalConsumptionAlerts: 1, notificationsCreated: 2,
      });
      expect(state.rpc).toHaveBeenCalledTimes(1);
      expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_evaluate_fuel_alerts", {
        p_tenant_id: null, p_site_id: null,
      });
      expect(state.from).not.toHaveBeenCalled();
      expect(provider.send).not.toHaveBeenCalled();
      expect(provider.balance).not.toHaveBeenCalled();
    } finally {
      if (previousVercelEnv === undefined) delete process.env.VERCEL_ENV;
      else process.env.VERCEL_ENV = previousVercelEnv;
    }
  });

  it("does not hide evaluator failures or report a successful scheduled pass", async () => {
    const previousVercelEnv = process.env.VERCEL_ENV;
    process.env.VERCEL_ENV = "production";
    state.rpc.mockResolvedValueOnce({
      data: null,
      error: { code: "42883", message: "function lookup failure" },
    });

    try {
      await expect(processAutomaticMaintenanceAlertEvaluation()).rejects.toThrow(
        "تعذر تقييم تنبيهات الصيانة الوقائية المجدولة.",
      );
      expect(state.rpc).toHaveBeenCalledWith("powerhub_maintenance_evaluate_due_plans", {
        p_tenant_id: null,
        p_site_id: null,
      });
      expect(provider.send).not.toHaveBeenCalled();
    } finally {
      if (previousVercelEnv === undefined) delete process.env.VERCEL_ENV;
      else process.env.VERCEL_ENV = previousVercelEnv;
    }
  });
});

describe("عامل TweetSMS عبر Supabase", () => {
  beforeEach(() => {
    state.rpc.mockReset();
    state.from.mockReset();
    provider.send.mockReset();
    provider.balance.mockReset();
  });

  it("counts only uncertain outcomes whose needs_review state was not persisted", () => {
    const results = [
      { status: "needs_review", reviewPersistenceState: "persisted" as const },
      { status: "needs_review", reviewPersistenceState: "not_persisted" as const },
      { status: "needs_review", reviewPersistenceState: "unknown" as const },
      { status: "failed" },
    ];
    expect(countUnpersistedNeedsReview(results)).toBe(1);
    expect(countUnconfirmedNeedsReviewPersistence(results)).toBe(2);
    expect(effectiveNeedsReviewCount(3, results)).toBe(4);
    expect(effectiveNeedsReviewCount("invalid", results)).toBe(1);
  });

  it("blocks real SMS dispatch in Vercel Preview before claiming a database row", async () => {
    const oldVercelEnv = process.env.VERCEL_ENV;
    const oldAllowPreviewSms = process.env.POWERHUB_ALLOW_PREVIEW_SMS;
    process.env.VERCEL_ENV = "preview";
    delete process.env.POWERHUB_ALLOW_PREVIEW_SMS;
    try {
      await expect(processNotificationById(12, 7)).resolves.toMatchObject({
        status: "skipped",
        error: expect.stringContaining("معطل في بيئة المعاينة"),
      });
      expect(state.rpc).not.toHaveBeenCalled();
      expect(provider.send).not.toHaveBeenCalled();
      expect(provider.balance).not.toHaveBeenCalled();
    } finally {
      if (oldVercelEnv === undefined) delete process.env.VERCEL_ENV;
      else process.env.VERCEL_ENV = oldVercelEnv;
      if (oldAllowPreviewSms === undefined) delete process.env.POWERHUB_ALLOW_PREVIEW_SMS;
      else process.env.POWERHUB_ALLOW_PREVIEW_SMS = oldAllowPreviewSms;
    }
  });

  it.each([undefined, "preview", "production"])(
    "blocks real SMS in isolated mode before claim or provider access (%s)",
    async (hostEnv) => {
      vi.stubEnv("VERCEL_ENV", hostEnv);
      vi.stubEnv("POWERHUB_ALLOW_PREVIEW_SMS", "true");
      vi.stubEnv("POWERHUB_BLOCK_REAL_SMS", "true");
      try {
        const retry = await processScopedFailedInvoiceSmsRetries([12, 13], 7);
        expect(retry).toMatchObject({
          submitted: 0, failed: 0, skipped: 2, needsReview: 0,
          results: [{ notificationId: 12, status: "skipped" }, { notificationId: 13, status: "skipped" }],
        });
        expect(state.rpc).not.toHaveBeenCalled();
        expect(state.from).not.toHaveBeenCalled();
        expect(provider.send).not.toHaveBeenCalled();
        expect(provider.balance).not.toHaveBeenCalled();
      } finally {
        vi.unstubAllEnvs();
      }
    },
  );

  it.each([undefined, "", "true", "enabled "])(
    "keeps scoped retry and ordinary SMS dispatch inert during Pages preparation (%s)",
    async mode => {
      vi.stubEnv("POWERHUB_CLOUDFLARE_PAGES", "1");
      vi.stubEnv("POWERHUB_PAGES_SMS_DISPATCH", mode);
      vi.stubEnv("VERCEL_ENV", "production");
      vi.stubEnv("POWERHUB_BLOCK_REAL_SMS", undefined);
      try {
        await expect(processNotificationById(12, 7)).resolves.toMatchObject({ status: "skipped" });
        const retry = await processScopedFailedInvoiceSmsRetries([12, 13], 7);
        expect(retry).toMatchObject({ submitted: 0, failed: 0, skipped: 2 });
        expect(state.rpc).not.toHaveBeenCalled();
        expect(state.from).not.toHaveBeenCalled();
        expect(provider.send).not.toHaveBeenCalled();
        expect(provider.balance).not.toHaveBeenCalled();
      } finally {
        vi.unstubAllEnvs();
      }
    },
  );

  it.each([
    { hardBlock: undefined, vercel: "production", expectedClaims: 1 },
    { hardBlock: "true", vercel: "production", expectedClaims: 0 },
    { hardBlock: undefined, vercel: "preview", expectedClaims: 0 },
  ])("Pages opt-in preserves independent send admission: %o", async ({ hardBlock, vercel, expectedClaims }) => {
    vi.stubEnv("POWERHUB_CLOUDFLARE_PAGES", "1");
    vi.stubEnv("POWERHUB_PAGES_SMS_DISPATCH", "enabled");
    vi.stubEnv("POWERHUB_BLOCK_REAL_SMS", hardBlock);
    vi.stubEnv("VERCEL_ENV", vercel);
    vi.stubEnv("POWERHUB_ALLOW_PREVIEW_SMS", undefined);
    state.rpc.mockResolvedValueOnce({ data: [], error: null });
    try {
      await expect(processNotificationById(12, 7)).resolves.toMatchObject({ status: "skipped" });
      expect(state.rpc).toHaveBeenCalledTimes(expectedClaims);
      if (expectedClaims) expect(state.rpc).toHaveBeenCalledWith(
        "powerhub_claim_sms_notification", { p_user_id: 7, p_notification_id: 12 },
      );
      expect(provider.send).not.toHaveBeenCalled();
      expect(provider.balance).not.toHaveBeenCalled();
    } finally {
      vi.unstubAllEnvs();
    }
  });

  it.each([
    ["SUPABASE_URL", "https://wfsaitbkrxjufhihjyim.supabase.co"],
    ["VITE_SUPABASE_URL", "https://wfsaitbkrxjufhihjyim.supabase.co"],
    ["POWERHUB_APPROVED_SUPABASE_ORIGIN", "https://wfsaitbkrxjufhihjyim.supabase.co"],
    ["POWERHUB_CLEAN_LAUNCH_PHASE", ""],
  ] as const)("keeps worker and batch retry inert on the launch target via %s", async (key, value) => {
    vi.stubEnv("POWERHUB_CLOUDFLARE_PAGES", "1");
    vi.stubEnv("POWERHUB_PAGES_SMS_DISPATCH", "enabled");
    vi.stubEnv("POWERHUB_BLOCK_REAL_SMS", undefined);
    vi.stubEnv("VERCEL_ENV", "production");
    vi.stubEnv(key, value);
    try {
      await expect(processNotificationById(12, 7)).resolves.toMatchObject({ status: "skipped", error: expect.stringContaining("قاعدة الإطلاق") });
      await expect(processScopedFailedInvoiceSmsRetries([12, 13], 7)).resolves.toMatchObject({ submitted: 0, failed: 0, skipped: 2 });
      // Direct callers must not reclaim stale rows or start an alert/dispatch
      // cycle even if they are outside the protected Express scheduler route.
      await expect(processAutomaticInvoiceNotifications()).rejects.toMatchObject({ code: "PRECONDITION_FAILED" });
      await expect(processAutomaticUnifiedNotifications()).rejects.toMatchObject({ code: "PRECONDITION_FAILED" });
      await expect(processAutomaticFuelAlertEvaluation()).resolves.toEqual({ skipped: true, evaluatedSettings: 0, lowLevelAlerts: 0, abnormalConsumptionAlerts: 0, notificationsCreated: 0 });
      await expect(processAutomaticMaintenanceAlertEvaluation()).resolves.toEqual({ skipped: true, alertsEvaluated: 0, notificationsCreated: 0 });
      expect(state.rpc).not.toHaveBeenCalled();
      expect(state.from).not.toHaveBeenCalled();
      expect(provider.send).not.toHaveBeenCalled();
      expect(provider.balance).not.toHaveBeenCalled();
    } finally {
      vi.unstubAllEnvs();
    }
  });

  it("preserves actual mixed bulk retry outcomes and continues after an error", async () => {
    const dispatch = vi.fn<typeof processNotificationById>()
      .mockResolvedValueOnce({ status: "submitted" })
      .mockRejectedValueOnce(new Error("internal details"))
      .mockResolvedValueOnce({ status: "needs_review" })
      .mockResolvedValueOnce({ status: "failed" })
      .mockResolvedValueOnce({ status: "skipped" });
    const result = await processScopedFailedInvoiceSmsRetries([1, 2, 3, 4, 5], 7, dispatch);
    expect(dispatch.mock.calls).toEqual([[1, 7], [2, 7], [3, 7], [4, 7], [5, 7]]);
    expect(result).toMatchObject({ submitted: 1, failed: 2, needsReview: 1, skipped: 1 });
    expect(result.results.map(({ status }) => status)).toEqual(["submitted", "failed", "needs_review", "failed", "skipped"]);
    expect(JSON.stringify(result)).not.toContain("internal details");
  });

  it("يرفض المعالجة من دون منفذ مصادق عليه ولا يستدعي قاعدة البيانات أو المزود", async () => {
    await expect(processNotificationById(11)).resolves.toMatchObject({ status: "skipped" });
    expect(state.rpc).not.toHaveBeenCalled();
    expect(provider.send).not.toHaveBeenCalled();
  });

  it.each([
    ["SMS_PAYMENT_RECEIPT_SOURCE_INVALID", "لم يُرسل الإيصال لأن مصدر الدفعة غير صالح. راجع سجل الدفعة قبل المحاولة مجدداً."],
    ["SMS_OVERDUE_INVOICE_NO_LONGER_ELIGIBLE", "لم يُرسل تذكير التأخر لأن الفاتورة لم تعد مستحقة."],
    ["SMS_AUTOMATION_PROVENANCE_UNVERIFIED", "تحتاج الرسالة الآلية إلى مراجعة مصدرها قبل الإرسال."],
    ["SMS_ACCOUNT_UNRESOLVED_PROVIDER_CUSTODY", "توجد رسالة سابقة بنتيجة إرسال غير مؤكدة؛ راجعها قبل إرسال رسالة جديدة لهذا المولد."],
    ["SMS_FEATURE_DISABLED", "قناة SMS غير مفعّلة لهذا المولد؛ لم تُرسل الرسالة."],
    ["TWEETSMS_ACCOUNT_NOT_ACTIVE", "حساب TweetSMS لهذا المولد غير مفعل أو لم يجتز فحص الجاهزية."],
    ["unexpected database details", "تعذر حجز رسالة SMS للإرسال."],
  ])("keeps denied receipts out of provider custody (%s)", async (message, expected) => {
    // A contradictory partial claim must never override the authoritative error.
    state.rpc.mockResolvedValueOnce({ data: [{ notification_id: 11 }], error: { code: "P0001", message } });
    await expect(processNotificationById(11, 7)).resolves.toEqual({ status: "skipped", error: expected });
    expect(state.rpc.mock.calls).toEqual([["powerhub_claim_sms_notification", { p_user_id: 7, p_notification_id: 11 }]]);
    expect(state.from).not.toHaveBeenCalled();
    expect(provider.balance).not.toHaveBeenCalled();
    expect(provider.send).not.toHaveBeenCalled();
  });

  it("يحجز الرسالة ذريا ثم يرسلها ويثبت النتيجة دون MySQL", async () => {
    const encrypted = encryptTenantCredential(JSON.stringify({ apiKey: "tenant-key-123" }));
    state.rpc
      .mockResolvedValueOnce({ data: [{ notification_id: 11, tenant_id: 20, recipient: "+970599000000", rendered_text: "فاتورتك جاهزة", api_endpoint: "https://tweetsms.ps", credential_ciphertext: encrypted.ciphertext, credential_iv: encrypted.iv, sender_name: "PowerHup", attempt_number: 1, character_count: 13, segment_count: 1 }], error: null })
      .mockResolvedValueOnce({ data: true, error: null })
      .mockResolvedValueOnce({ data: [{ notification_id: 11, status: "submitted", provider_message_id: "provider-id", segment_count: 1 }], error: null });
    provider.balance.mockResolvedValueOnce({ ok: true, balance: 100 }).mockResolvedValueOnce({ ok: true, balance: 99 });
    provider.send.mockResolvedValueOnce({ ok: true, message: "تم", providerMessageId: "provider-id" });

    await expect(processNotificationById(11, 7)).resolves.toEqual({ status: "submitted", providerMessageId: "provider-id" });
    expect(state.rpc).toHaveBeenNthCalledWith(1, "powerhub_claim_sms_notification", { p_user_id: 7, p_notification_id: 11 });
    expect(provider.send).toHaveBeenCalledTimes(1);
    expect(state.rpc).toHaveBeenNthCalledWith(3, "powerhub_finish_sms_notification", expect.objectContaining({ p_success: true, p_attempt_number: 1 }));
  });

  it("does not send if the invoice settled after the reminder was claimed", async () => {
    const encrypted = encryptTenantCredential(JSON.stringify({ apiKey: "fixture-only" }));
    state.rpc
      .mockResolvedValueOnce({ data: [{ notification_id: 12, tenant_id: 20, recipient: "+970599000000", rendered_text: "تذكير", api_endpoint: "https://sms.invalid", credential_ciphertext: encrypted.ciphertext, credential_iv: encrypted.iv, sender_name: "PowerHub", attempt_number: 3 }], error: null })
      .mockResolvedValueOnce({ data: null, error: { code: "P0001", message: "SMS_OVERDUE_INVOICE_NO_LONGER_ELIGIBLE" } })
      .mockResolvedValueOnce({ data: [{ notification_id: 12, status: "failed" }], error: null });
    provider.balance.mockResolvedValueOnce({ ok: true, balance: 100 });

    const reason = "لم يُرسل تذكير التأخر لأن الفاتورة لم تعد مستحقة.";
    await expect(processNotificationById(12, 7)).resolves.toEqual({ status: "failed", error: reason });
    expect(provider.send).not.toHaveBeenCalled();
    expect(state.rpc).toHaveBeenNthCalledWith(3, "powerhub_finish_sms_notification",
      expect.objectContaining({ p_success: false, p_attempt_number: 3, p_error: reason }));
  });

  it("يثبت الفشل بعد رفض المزود ولا يعاود محاولة الإرسال تلقائياً", async () => {
    const encrypted = encryptTenantCredential(JSON.stringify({ apiKey: "tenant-key-123" }));
    state.rpc
      .mockResolvedValueOnce({ data: [{ notification_id: 12, tenant_id: 20, recipient: "+970599000000", rendered_text: "فاتورتك جاهزة", api_endpoint: "https://tweetsms.ps", credential_ciphertext: encrypted.ciphertext, credential_iv: encrypted.iv, sender_name: "PowerHup", attempt_number: 3, character_count: 13, segment_count: 1 }], error: null })
      .mockResolvedValueOnce({ data: true, error: null })
      .mockResolvedValueOnce({ data: [{ notification_id: 12, status: "failed", provider_message_id: null, segment_count: 1 }], error: null });
    provider.balance.mockResolvedValueOnce({ ok: true, balance: 100 });
    provider.send.mockResolvedValueOnce({ ok: false, message: "رفض المزود" });

    await expect(processNotificationById(12, 7)).resolves.toMatchObject({ status: "failed", error: "رفض المزود" });
    expect(state.rpc).toHaveBeenNthCalledWith(3, "powerhub_finish_sms_notification", expect.objectContaining({ p_success: false, p_attempt_number: 3 }));
  });

  it("يحمي replay من إرسال المزود مرتين لنفس الإشعار", async () => {
    const encrypted = encryptTenantCredential(JSON.stringify({ apiKey: "tenant-key-123" }));
    state.rpc
      .mockResolvedValueOnce({ data: [{ notification_id: 13, tenant_id: 20, recipient: "+970599000000", rendered_text: "تنبيه", api_endpoint: "https://tweetsms.ps", credential_ciphertext: encrypted.ciphertext, credential_iv: encrypted.iv, sender_name: "PowerHub", attempt_number: 1, character_count: 6, segment_count: 1 }], error: null })
      .mockResolvedValueOnce({ data: true, error: null })
      .mockResolvedValueOnce({ data: [{ notification_id: 13, status: "submitted" }], error: null })
      .mockResolvedValueOnce({ data: [], error: null });
    provider.balance.mockResolvedValueOnce({ ok: true, balance: 10 }).mockResolvedValueOnce({ ok: true, balance: 9 });
    provider.send.mockResolvedValueOnce({ ok: true, providerMessageId: "provider-13" });

    await expect(processNotificationById(13, 7)).resolves.toMatchObject({ status: "submitted" });
    await expect(processNotificationById(13, 7)).resolves.toMatchObject({ status: "skipped" });
    expect(provider.send).toHaveBeenCalledTimes(1);
  });

  it("يعزل الرسالة للمراجعة إذا قُبلت لدى المزود وفشل finish RPC", async () => {
    const encrypted = encryptTenantCredential(JSON.stringify({ apiKey: "tenant-key-123" }));
    state.rpc
      .mockResolvedValueOnce({ data: [{ notification_id: 14, tenant_id: 20, recipient: "+970599000000", rendered_text: "تنبيه", api_endpoint: "https://tweetsms.ps", credential_ciphertext: encrypted.ciphertext, credential_iv: encrypted.iv, sender_name: "PowerHub", attempt_number: 1, character_count: 6, segment_count: 1 }], error: null })
      .mockResolvedValueOnce({ data: true, error: null })
      .mockResolvedValueOnce({ data: [], error: new Error("finish failed") })
      .mockResolvedValueOnce({ data: [{ notification_id: 14, status: "needs_review", attempt_number: 1 }], error: null });
    provider.balance.mockResolvedValueOnce({ ok: true, balance: 10 }).mockResolvedValueOnce({ ok: true, balance: 9 });
    provider.send.mockResolvedValueOnce({ ok: true, providerMessageId: "provider-14" });

    await expect(processNotificationById(14, 7)).resolves.toMatchObject({ status: "needs_review" });
    expect(state.rpc).toHaveBeenNthCalledWith(4, "powerhub_mark_sms_needs_review", expect.objectContaining({ p_notification_id: 14, p_attempt_number: 1 }));
    expect(provider.send).toHaveBeenCalledTimes(1);
  });

  it("يعزل رسالة قبلها المزود عندما يفشل فحص الرصيد اللاحق ولا يصنفها فاشلة قابلة لإعادة الإرسال", async () => {
    const encrypted = encryptTenantCredential(JSON.stringify({ apiKey: "tenant-key-123" }));
    state.rpc
      .mockResolvedValueOnce({ data: [{ notification_id: 15, tenant_id: 20, recipient: "+970599000000", rendered_text: "تنبيه", api_endpoint: "https://tweetsms.ps", credential_ciphertext: encrypted.ciphertext, credential_iv: encrypted.iv, sender_name: "PowerHub", attempt_number: 1, character_count: 6, segment_count: 1 }], error: null })
      .mockResolvedValueOnce({ data: true, error: null })
      .mockResolvedValueOnce({ data: [{ notification_id: 15, status: "needs_review", attempt_number: 1 }], error: null });
    provider.balance.mockResolvedValueOnce({ ok: true, balance: 10 }).mockResolvedValueOnce({ ok: false, balance: undefined });
    provider.send.mockResolvedValueOnce({ ok: true, providerMessageId: "provider-15" });

    await expect(processNotificationById(15, 7)).resolves.toMatchObject({ status: "needs_review" });
    expect(state.rpc).toHaveBeenCalledWith("powerhub_mark_sms_needs_review", expect.objectContaining({ p_notification_id: 15, p_provider_message_id: "provider-15" }));
    expect(state.rpc).not.toHaveBeenCalledWith("powerhub_finish_sms_notification", expect.anything());
    expect(provider.send).toHaveBeenCalledTimes(1);
  });

  it("يعزل نتيجة timeout بعد بدء طلب المزود ولا يحولها إلى فشل قابل للتكرار", async () => {
    const encrypted = encryptTenantCredential(JSON.stringify({ apiKey: "tenant-key-123" }));
    state.rpc
      .mockResolvedValueOnce({ data: [{ notification_id: 16, tenant_id: 20, recipient: "+970599000000", rendered_text: "تنبيه", api_endpoint: "https://tweetsms.ps", credential_ciphertext: encrypted.ciphertext, credential_iv: encrypted.iv, sender_name: "PowerHub", attempt_number: 1, character_count: 6, segment_count: 1 }], error: null })
      .mockResolvedValueOnce({ data: true, error: null })
      .mockResolvedValueOnce({ data: [{ notification_id: 16, status: "needs_review", attempt_number: 1 }], error: null });
    provider.balance.mockResolvedValueOnce({ ok: true, balance: 10 });
    provider.send.mockRejectedValueOnce(new Error("network timeout"));

    await expect(processNotificationById(16, 7)).resolves.toMatchObject({ status: "needs_review" });
    expect(state.rpc).toHaveBeenCalledWith("powerhub_mark_sms_needs_review", expect.objectContaining({ p_notification_id: 16 }));
    expect(state.rpc).not.toHaveBeenCalledWith("powerhub_finish_sms_notification", expect.anything());
  });

  it("يعزل استجابة HTTP 200 ذات رمز TweetSMS مجهول للمراجعة بدل إعادة إرسالها", async () => {
    const encrypted = encryptTenantCredential(JSON.stringify({ apiKey: "tenant-key-123" }));
    state.rpc
      .mockResolvedValueOnce({ data: [{ notification_id: 17, tenant_id: 20, recipient: "+970599000000", rendered_text: "تنبيه", api_endpoint: "https://tweetsms.ps", credential_ciphertext: encrypted.ciphertext, credential_iv: encrypted.iv, sender_name: "PowerHub", attempt_number: 1, character_count: 6, segment_count: 1 }], error: null })
      .mockResolvedValueOnce({ data: true, error: null })
      .mockResolvedValueOnce({ data: [{ notification_id: 17, status: "needs_review", attempt_number: 1 }], error: null });
    provider.balance.mockResolvedValueOnce({ ok: true, balance: 10 });
    provider.send.mockResolvedValueOnce({ ok: false, ambiguous: true, code: 123, message: "HTTP 200: unrecognized provider status" });

    await expect(processNotificationById(17, 7)).resolves.toMatchObject({ status: "needs_review" });
    expect(state.rpc).toHaveBeenCalledWith("powerhub_mark_sms_needs_review", expect.objectContaining({ p_notification_id: 17 }));
    expect(state.rpc).not.toHaveBeenCalledWith("powerhub_finish_sms_notification", expect.anything());
    expect(provider.balance).toHaveBeenCalledTimes(1);
  });

  it("logs safe Supabase diagnostics when the unified worker cannot resolve its platform actor", async () => {
    const now = new Date("2026-10-16T12:41:00.000Z");
    const errorLog = vi.spyOn(console, "error").mockImplementation(() => undefined);
    state.rpc.mockResolvedValueOnce({ data: 0, error: null });
    state.from.mockImplementation((table: string) => {
      const query: any = {
        select() { return query; },
        eq() { return query; },
        in() { return query; },
        neq() { return query; },
        not() { return query; },
        lte() { return query; },
        order() { return query; },
        limit() { return query; },
        maybeSingle: async () => table === "users"
          ? { data: null, error: { code: "42703", message: "column platform_role does not exist; api_key=do-not-log" } }
          : { data: null, error: null },
        then(resolve: (value: unknown) => unknown) {
          return Promise.resolve({ data: [], error: null }).then(resolve);
        },
      };
      return query;
    });

    try {
      await expect(processAutomaticUnifiedNotifications(now)).rejects.toThrow("تعذر تحديد منفذ المعالجة المركزي للمراسلات الموحدة.");
      expect(errorLog).toHaveBeenCalledWith("[notification-worker] unified platform actor lookup failed", {
        code: "42703",
        message: "column platform_role does not exist; api_key=[REDACTED]",
      });
      expect(errorLog.mock.calls.flat().join(" ")).not.toContain("do-not-log");
      expect(provider.send).not.toHaveBeenCalled();
    } finally {
      errorLog.mockRestore();
    }
  });

  it("يعالج الرسائل الموحدة المستحقة ويستثني invoice_issued والمجدولة مستقبلاً", async () => {
    const encrypted = encryptTenantCredential(JSON.stringify({ apiKey: "tenant-key-123" }));
    const now = new Date("2026-10-08T10:00:00.000Z");
    const pendingRows = [
      { id: 21, tenant_id: 20, subscriber_id: 301 },
      { id: 22, tenant_id: 20, subscriber_id: 302, status: "needs_review" },
    ];
    state.rpc.mockImplementation(async (name: string) => {
      if (name === "powerhub_reclaim_stale_sms_notifications") return { data: 0, error: null };
      if (name === "powerhub_claim_sms_notification") return { data: [{ notification_id: 21, tenant_id: 20, recipient: "+970599000000", rendered_text: "تم استلام الدفعة", api_endpoint: "https://tweetsms.ps", credential_ciphertext: encrypted.ciphertext, credential_iv: encrypted.iv, sender_name: "PowerHub", attempt_number: 1, character_count: 15, segment_count: 1 }], error: null };
      if (name === "powerhub_mark_sms_provider_request_started") return { data: true, error: null };
      if (name === "powerhub_finish_sms_notification") return { data: [{ notification_id: 21, status: "submitted" }], error: null };
      throw new Error(`unexpected rpc ${name}`);
    });
    provider.balance.mockResolvedValueOnce({ ok: true, balance: 100 }).mockResolvedValueOnce({ ok: true, balance: 99 });
    provider.send.mockResolvedValueOnce({ ok: true, providerMessageId: "provider-21" });
    state.from.mockImplementation((table: string) => {
      const query: any = {
        select(value: string) { query.selection = value; return query; },
        eq(field: string, value: unknown) { (query.eqCalls ??= []).push([field, value]); return query; },
        in(field: string, value: unknown) { (query.inCalls ??= []).push([field, value]); return query; },
        neq(field: string, value: unknown) { (query.neqCalls ??= []).push([field, value]); return query; },
        not(field: string, operator: string, value: unknown) { (query.notCalls ??= []).push([field, operator, value]); return query; },
        lte(field: string, value: unknown) { (query.lteCalls ??= []).push([field, value]); return query; },
        order() { return query; }, limit() { return query; },
        maybeSingle: async () => table === "users" ? { data: { id: 7 }, error: null } : { data: null, error: null },
        insert: async () => ({ data: null, error: null }),
        then(resolve: (value: unknown) => unknown) {
          if (table === "notification_messages" && query.selection?.includes("tenant_id")) return Promise.resolve({ data: pendingRows, error: null }).then(resolve);
          if (table === "notification_messages") return Promise.resolve({ data: [{ id: 21, subscriber_id: 301 }], error: null }).then(resolve);
          if (table === "subscribers") return Promise.resolve({ data: [{ id: 301, tenant_id: 20, site_id: 30 }], error: null }).then(resolve);
          return Promise.resolve({ data: [], error: null }).then(resolve);
        },
      };
      return query;
    });

    await expect(processAutomaticUnifiedNotifications(now)).resolves.toMatchObject({ dueScan: { observed: 2, limit: 200, limitReached: false }, scanned: 1, submitted: 1, failed: 0, needsReview: 0 });
    const notificationQuery = state.from.mock.results.find((entry: any) => entry.value?.selection?.includes("tenant_id"))?.value;
    expect(notificationQuery?.eqCalls).toEqual(expect.arrayContaining([
      ["channel", "sms"],
      ["status", "pending"],
    ]));
    expect(notificationQuery?.neqCalls).toEqual(expect.arrayContaining([["event_type", "invoice_issued"]]));
    expect(provider.send).toHaveBeenCalledTimes(1);
  });

  it("continues independent unified dispatch scopes when the first audit is unconfirmed", async () => {
    const audit = vi.mocked(writeSupabaseAudit);
    const terminalReads: string[] = [];
    audit.mockReset();
    audit.mockRejectedValueOnce(new Error("audit response unavailable")).mockResolvedValueOnce(undefined);
    state.rpc.mockImplementation(async (name: string) => {
      if (name === "powerhub_reclaim_stale_sms_notifications") return { data: 0, error: null };
      if (name === "powerhub_claim_sms_notification") return { data: [], error: null };
      throw new Error(`unexpected rpc ${name}`);
    });
    state.from.mockImplementation((table: string) => {
      const query: any = {
        selection: "", tenantId: 0,
        select(value: string) { query.selection = value; return query; },
        eq(field: string, value: unknown) { if (field === "tenant_id") query.tenantId = Number(value); return query; },
        in() { return query; }, neq() { return query; }, not() { return query; },
        lte() { return query; }, order() { return query; }, limit() { return query; },
        maybeSingle: async () => { terminalReads.push(table); return { data: { id: 7 }, error: null }; },
        then(resolve: (value: unknown) => unknown) {
          terminalReads.push(table);
          const data = table === "subscribers"
            ? [{ id: 301, tenant_id: 20, site_id: 30 }, { id: 302, tenant_id: 21, site_id: 31 }]
            : query.selection.includes("tenant_id")
              ? [{ id: 21, tenant_id: 20, subscriber_id: 301 }, { id: 22, tenant_id: 21, subscriber_id: 302 }]
              : query.tenantId === 20 ? [{ id: 21, subscriber_id: 301 }] : [{ id: 22, subscriber_id: 302 }];
          return Promise.resolve({ data, error: null }).then(resolve);
        },
      };
      return query;
    });
    const errorLog = vi.spyOn(console, "error").mockImplementation(() => {});
    try {
      const result = await processAutomaticUnifiedNotifications(new Date("2026-10-08T10:00:00Z"));
      expect(result).toMatchObject({ scanned: 2, skipped: 2, submitted: 0, failed: 0, unconfirmedAudits: 1,
        results: [{ tenantId: 20, siteId: 30, auditState: "unconfirmed" }, { tenantId: 21, siteId: 31, auditState: "recorded" }] });
      expect(audit).toHaveBeenCalledTimes(2);
      expect([...terminalReads].sort()).toEqual(["notification_messages", "notification_messages", "notification_messages", "subscribers", "users"].sort());
      // Audit mocks hide internal DB calls. Keep this boundary separate.
      expect({ terminalDbReads: terminalReads.length, rpcAttempts: state.rpc.mock.calls.length,
        auditBoundaryCalls: audit.mock.calls.length, mockProviderCalls: provider.send.mock.calls.length + provider.balance.mock.calls.length })
        .toEqual({ terminalDbReads: 5, rpcAttempts: 3, auditBoundaryCalls: 2, mockProviderCalls: 0 });
      expect(provider.send).not.toHaveBeenCalled();
    } finally {
      audit.mockReset();
      errorLog.mockRestore();
    }
  });

  it.each([
    {mode:"duplicate", rows:[{id:21,subscriber_id:301},{id:21,subscriber_id:301}]},
    {mode:"unexpected", rows:[{id:99,subscriber_id:301}]},
    {mode:"changed-subscriber", rows:[{id:21,subscriber_id:302}]},
    {mode:"malformed", rows:[{id:"021",subscriber_id:301}]},
    {mode:"missing-response", rows:null},
  ])("blocks an unconfirmed unified recheck without sending: $mode", async ({rows}) => {
    state.rpc.mockImplementation(async (name: string) => {
      if(name==="powerhub_reclaim_stale_sms_notifications") return {data:0,error:null};
      throw new Error("Unexpected RPC "+name);
    });
    state.from.mockImplementation((table: string) => {
      const query: any = {
        selection:"", select(value:string){query.selection=value;return query;},
        eq(){return query;}, in(){return query;}, neq(){return query;}, not(){return query;},
        lte(){return query;}, order(){return query;}, limit(){return query;},
        maybeSingle:async()=>({data:{id:7},error:null}),
        then(resolve:(value:unknown)=>unknown){
          const data=table==="subscribers"?[{id:301,tenant_id:20,site_id:30}]
            :query.selection.includes("tenant_id")?[{id:21,tenant_id:20,subscriber_id:301}]:rows;
          return Promise.resolve({data,error:null}).then(resolve);
        },
      };return query;
    });
    await expect(processAutomaticUnifiedNotifications()).resolves.toMatchObject({dueScan:{observed:1,limit:200,limitReached:false},blockedScopes:1,scanned:0,submitted:0});
    expect(state.rpc.mock.calls.map(call=>call[0])).toEqual(["powerhub_reclaim_stale_sms_notifications"]);
    expect(provider.send).not.toHaveBeenCalled();
  });

  it.each([{rows:null},{rows:[{id:true,tenant_id:20}]},{rows:[{id:21,tenant_id:20},{id:21,tenant_id:21}]}])("rejects unconfirmed legacy invoice page %j", async ({rows}) => {
    state.rpc.mockResolvedValue({data:0,error:null});
    state.from.mockImplementation(() => {
      const query:any={select(){return query;},eq(){return query;},or(){return query;},in(){return query;},order(){return query;},limit(){return query;},
        maybeSingle:async()=>({data:{id:7},error:null}),then(resolve:(value:unknown)=>unknown){return Promise.resolve({data:rows,error:null}).then(resolve);}};
      return query;
    });
    await expect(processAutomaticInvoiceNotifications()).rejects.toThrow("تعذر تأكيد هويات طابور فواتير SMS.");
    expect(state.rpc.mock.calls.map(call=>call[0])).toEqual(["powerhub_reclaim_stale_sms_notifications"]);
    expect(provider.send).not.toHaveBeenCalled();
  });

  it("يعالج الدفعات الداخلية بحد 50 دون Promise.all غير محدود", async () => {
    const source = await import("node:fs");
    const worker = source.readFileSync(new URL("./notification-worker.ts", import.meta.url), "utf8");
    expect(worker).toContain(".limit(200)");
    expect(worker).toContain("Array.from(new Set(notificationIds)).slice(0, 50)");
    expect(worker).not.toContain("Promise.all(Array.from(byScope");
  });


  it.each([53, 199])("measures legacy invoice backlog and simulates the bounded candidate prefix (%i)", async firstTenantCount => {
    const now = new Date("2026-12-06T09:00:00.000Z");
    const pendingRows = [
      ...Array.from({ length: firstTenantCount }, (_, i) => ({ id: i + 1, tenant_id: 20 })),
      { id: 1000, tenant_id: 21 },
    ];
    // The legacy pass sees the whole observed page; the candidate simulation
    // below supplies only the planned prefix at this mocked query boundary.
    let suppliedDueRows = pendingRows;
    const claims: number[] = [];
    const orders: Array<[string, boolean]> = [];
    const terminalReads: string[] = [];
    state.rpc.mockImplementation(async (name: string, args: { p_notification_id?: number }) => {
      if (name === "powerhub_reclaim_stale_sms_notifications") return { data: 0, error: null };
      if (name === "powerhub_claim_sms_notification") {
        claims.push(Number(args.p_notification_id));
        return { data: [], error: null };
      }
      throw new Error("Unexpected RPC " + name);
    });
    state.from.mockImplementation((table: string) => {
      const query: any = {
        select() { return query; }, eq() { return query; },
        or() { return query; },
        order(field: string, options: { ascending: boolean }) {
          if (table === "notification_messages") orders.push([field, options.ascending]);
          return query;
        }, limit() { return query; },
        in(field: string, values: string[]) {
          expect(table).toBe("users");
          expect(field).toBe("platform_role");
          expect(values).toEqual(["platform_owner", "platform_admin"]);
          return query;
        },
        maybeSingle: async () => {
          terminalReads.push(table);
          return { data: table === "users" ? { id: 7 } : null, error: null };
        },
        then(resolve: (value: unknown) => unknown) {
          terminalReads.push(table);
          return Promise.resolve({ data: table === "notification_messages" ? suppliedDueRows : [], error: null }).then(resolve);
        },
      };
      return query;
    });
    await expect(processAutomaticInvoiceNotifications(now)).resolves.toMatchObject({
      dueScan: { observed: firstTenantCount + 1, limit: 200, limitReached: firstTenantCount === 199 },
      processedConfigurations: 2, scanned: 51, deferred: firstTenantCount - 50, submitted: 0, skipped: 51,
      results: [
        { tenantId: 20, scanned: 50, deferred: firstTenantCount - 50 },
        { tenantId: 21, scanned: 1, deferred: 0 },
      ],
    });
    expect(claims.sort((a, b) => a - b)).toEqual([...Array.from({ length: 50 }, (_, i) => i + 1), 1000]);
    expect(orders).toEqual([["scheduled_at", true], ["created_at", true], ["id", true]]);
    expect([...terminalReads].sort()).toEqual(["notification_messages", "tenant_messaging_configurations", "tenant_messaging_configurations", "users"].sort());
    // Count synthetic adapter boundaries only, not platform HTTP subrequests.
    expect({ terminalDbReads: terminalReads.length, rpcAttempts: state.rpc.mock.calls.length,
      mockProviderCalls: provider.send.mock.calls.length + provider.balance.mock.calls.length })
      .toEqual({ terminalDbReads: 4, rpcAttempts: 52, mockProviderCalls: 0 });
    expect(provider.send).not.toHaveBeenCalled();
    expect(provider.balance).not.toHaveBeenCalled();

    const legacyObservedCalls = terminalReads.length + state.rpc.mock.calls.length;
    const overBudget = inspectMockExternalScheduleCustody("notification_cycle", [{
      phase: "invoice_dispatch", outcome: "completed_with_deferred", mock: true,
      budget: INVOICE_APPLICATION_CALL_BUDGET, reservedCalls: INVOICE_APPLICATION_CALL_BUDGET,
      observedCalls: legacyObservedCalls,
    }]);
    expect(overBudget).toMatchObject({
      state: "mock-reconciliation-required", reason: "capacity-unverified",
      accepted: [], nextPhasePlanningOnly: null, executionAuthorized: false,
      continuationAuthorized: false, platformSubrequestBoundVerified: false,
    });

    const plan = planInvoiceSchedulerBudgetCandidate(pendingRows);
    expect(plan).toMatchObject({
      selected: [1, 2, 3, 4].map(id => ({ id, tenantId: 20 })),
      observed: firstTenantCount + 1, deferredObserved: firstTenantCount - 3,
      scanLimitReached: firstTenantCount === 199, reservedCalls: 37,
      remainingApplicationCalls: 3, continuation: "fresh_scan_required",
      executionAuthorized: false, cloudflareSubrequestBoundVerified: false,
    });
    // Test-only integration: the complete page was planned above. Supply its
    // selected prefix to the same ordinary worker on the existing mock.
    // This is not a mounted budget switch, actual delivery, or a real fetch
    // count; claim mocks return no claim. Full deferral remains in the plan.
    suppliedDueRows = plan.selected.map(({ id, tenantId }) => ({ id, tenant_id: tenantId }));
    state.rpc.mockClear();
    state.from.mockClear();
    claims.length = 0;
    terminalReads.length = 0;
    orders.length = 0;
    const bounded = await processAutomaticInvoiceNotifications(now);
    expect(bounded).toMatchObject({
      dueScan: { observed: 4, limit: 200, limitReached: false },
      processedConfigurations: 1, scanned: 4, deferred: 0, submitted: 0, skipped: 4,
    });
    expect(claims).toEqual([1, 2, 3, 4]);
    expect([...terminalReads].sort()).toEqual(["notification_messages", "tenant_messaging_configurations", "users"].sort());
    expect({ terminalDbReads: terminalReads.length, rpcAttempts: state.rpc.mock.calls.length,
      mockProviderCalls: provider.send.mock.calls.length + provider.balance.mock.calls.length })
      .toEqual({ terminalDbReads: 3, rpcAttempts: 5, mockProviderCalls: 0 });
    const observedCalls = terminalReads.length + state.rpc.mock.calls.length;
    const custody = inspectMockExternalScheduleCustody("notification_cycle", [{
      phase: "invoice_dispatch", outcome: "completed_with_deferred", mock: true,
      budget: INVOICE_APPLICATION_CALL_BUDGET, reservedCalls: plan.reservedCalls, observedCalls,
    }]);
    expect(custody).toMatchObject({
      state: "mock-phase-pending", knownDeferredPhases: ["invoice_dispatch"],
      nextPhasePlanningOnly: "unified_automation", continuationAuthorized: false,
      automaticRetryAuthorized: false, executionAuthorized: false, releaseAuthorized: false,
      platformSubrequestBoundVerified: false,
    });
    expect(provider.send).not.toHaveBeenCalled();
    expect(provider.balance).not.toHaveBeenCalled();
  });

  it("catches up an already queued invoice after a missed scheduled wake without repeating confirmed work", async () => {
    const delayedWake = new Date("2026-12-11T06:00:00.000Z");
    const laterWake = new Date("2026-12-11T18:00:00.000Z");
    const previousDue = "2026-12-10T17:00:00.000Z";
    const queue = [
      { id: 101, tenant_id: 20, channel: "sms", event_type: "invoice_issued", status: "pending", scheduled_at: previousDue },
      { id: 102, tenant_id: 20, channel: "sms", event_type: "invoice_issued", status: "pending", scheduled_at: laterWake.toISOString() },
      { id: 103, tenant_id: 20, channel: "sms", event_type: "invoice_issued", status: "submitted", scheduled_at: previousDue },
      { id: 104, tenant_id: 20, channel: "sms", event_type: "invoice_issued", status: "needs_review", scheduled_at: previousDue },
    ];
    // This is a synthetic persistent queue, not a DB or provider connection.
    const claims: number[] = [], finished: number[] = [], cutoffs: string[] = [];
    const encrypted = encryptTenantCredential(JSON.stringify({ apiKey: "synthetic-missed-wake-test-key" }));
    state.rpc.mockImplementation(async (name: string, args: Record<string, unknown>) => {
      if (name === "powerhub_reclaim_stale_sms_notifications") return { data: 0, error: null };
      const item = queue.find(row => row.id === args.p_notification_id);
      if (!item) throw new Error("Unexpected synthetic notification");
      if (name === "powerhub_claim_sms_notification") {
        claims.push(item.id);
        if (item.status !== "pending") return { data: [], error: null };
        item.status = "processing";
        return { data: [{
          notification_id: item.id, tenant_id: item.tenant_id, recipient: "+970599000000",
          rendered_text: "Synthetic invoice notification", api_endpoint: "https://example.invalid",
          credential_ciphertext: encrypted.ciphertext, credential_iv: encrypted.iv, sender_name: "Synthetic",
          attempt_number: 1, character_count: 30, segment_count: 1,
        }], error: null };
      }
      if (name === "powerhub_mark_sms_provider_request_started") {
        expect(item.status).toBe("processing");
        return { data: true, error: null };
      }
      if (name === "powerhub_finish_sms_notification") {
        expect(item.status).toBe("processing");
        expect(args.p_success).toBe(true);
        item.status = "submitted";
        finished.push(item.id);
        return { data: [{ notification_id: item.id, status: item.status }], error: null };
      }
      throw new Error("Unexpected synthetic RPC " + name);
    });
    provider.balance.mockResolvedValueOnce({ ok: true, balance: 10 })
      .mockResolvedValueOnce({ ok: true, balance: 9 })
      .mockResolvedValueOnce({ ok: true, balance: 9 })
      .mockResolvedValueOnce({ ok: true, balance: 8 });
    provider.send.mockResolvedValueOnce({ ok: true, providerMessageId: "synthetic-wake-1" })
      .mockResolvedValueOnce({ ok: true, providerMessageId: "synthetic-wake-2" });
    state.from.mockImplementation((table: string) => {
      const filters: Record<string, unknown> = {};
      let cutoff: string | undefined, cap = 0;
      const orders: string[] = [];
      const query: any = {
        select() { return query; },
        eq(key: string, value: unknown) { filters[key] = value; return query; },
        in() { return query; },
        or(value: string) {
          const prefix = "scheduled_at.is.null,scheduled_at.lte.";
          expect(value.startsWith(prefix)).toBe(true);
          cutoff = value.slice(prefix.length); cutoffs.push(cutoff);
          return query;
        },
        order(key: string, options: { ascending: boolean }) {
          expect(options.ascending).toBe(true); orders.push(key); return query;
        },
        limit(value: number) { cap = value; return query; },
        maybeSingle: async () => ({ data: table === "users" ? { id: 7 } : null, error: null }),
        then(resolve: (value: unknown) => unknown) {
          if (table !== "notification_messages") throw new Error("Unexpected synthetic query");
          expect(filters).toEqual({ channel: "sms", event_type: "invoice_issued", status: "pending" });
          expect(orders).toEqual(["scheduled_at", "created_at", "id"]);
          expect(cap).toBe(200);
          expect(cutoff).toBeDefined();
          // Honor the actual requested due cutoff and pending filter; do not
          // force a pre-selected row into every scheduler invocation.
          const data = queue.filter(row => row.channel === filters.channel && row.event_type === filters.event_type &&
            row.status === filters.status && Date.parse(row.scheduled_at) <= Date.parse(cutoff!))
            .sort((a, b) => Date.parse(a.scheduled_at) - Date.parse(b.scheduled_at) || a.id - b.id)
            .slice(0, cap).map(row => ({ id: row.id, tenant_id: row.tenant_id }));
          return Promise.resolve({ data, error: null }).then(resolve);
        },
      };
      return query;
    });
    // There was no wake at the previous day's scheduled instant.
    await expect(processAutomaticInvoiceNotifications(delayedWake)).resolves.toMatchObject({
      scanned: 1, submitted: 1, failed: 0, needsReview: 0, deferred: 0,
    });
    expect(queue.map(row => row.status)).toEqual(["submitted", "pending", "submitted", "needs_review"]);
    await expect(processAutomaticInvoiceNotifications(delayedWake)).resolves.toMatchObject({
      scanned: 0, submitted: 0, failed: 0, deferred: 0,
    });
    expect(provider.send).toHaveBeenCalledTimes(1);
    expect(claims).toEqual([101]);
    await expect(processAutomaticInvoiceNotifications(laterWake)).resolves.toMatchObject({
      scanned: 1, submitted: 1, failed: 0, needsReview: 0, deferred: 0,
    });
    expect(cutoffs).toEqual([delayedWake.toISOString(), delayedWake.toISOString(), laterWake.toISOString()]);
    expect(claims).toEqual([101, 102]);
    expect(finished).toEqual([101, 102]);
    expect(queue.map(row => row.status)).toEqual(["submitted", "submitted", "submitted", "needs_review"]);
    expect(provider.send).toHaveBeenCalledTimes(2);
    expect(provider.balance).toHaveBeenCalledTimes(4);
    expect(state.rpc.mock.calls.filter(([name]) => name === "powerhub_reclaim_stale_sms_notifications")).toHaveLength(3);
    expect(state.rpc.mock.calls.filter(([name]) => name === "powerhub_mark_sms_provider_request_started")).toHaveLength(2);
    expect(state.rpc.mock.calls.filter(([name]) => name === "powerhub_mark_sms_needs_review")).toHaveLength(0);
  });

  it.each(["recorded", "not_configured", "lookup_error", "insert_error", "transport_error"] as const)(
    "reports invoice audit state separately from dispatch outcome: %s", async (scenario) => {
      state.rpc.mockImplementation(async (name: string) => {
        if (name === "powerhub_reclaim_stale_sms_notifications") return { data: 0, error: null };
        if (name === "powerhub_claim_sms_notification") return { data: [], error: null };
        throw new Error("Unexpected RPC " + name);
      });
      const insert = vi.fn(async (_payload: unknown) => {
        if (scenario === "transport_error") throw new Error("lost audit response");
        return { error: scenario === "insert_error" ? { message: "audit unavailable" } : null };
      });
      state.from.mockImplementation((table: string) => {
        const query: any = {
          select() { return query; }, eq() { return query; },
          or() { return query; }, order() { return query; }, limit() { return query; },
          in() { return query; },
          insert,
          maybeSingle: async () => {
            if (table === "users") return { data: { id: 7 }, error: null };
            return {
              data: scenario === "not_configured" || scenario === "lookup_error" ? null : { id: 90 },
              error: scenario === "lookup_error" ? { message: "configuration unavailable" } : null,
            };
          },
          then(resolve: (value: unknown) => unknown) {
            return Promise.resolve({ data: table === "notification_messages" ? [{ id: 21, tenant_id: 20 }] : [], error: null }).then(resolve);
          },
        };
        return query;
      });
      const expected = scenario === "recorded" || scenario === "not_configured" ? scenario : "unconfirmed";
      await expect(processAutomaticInvoiceNotifications(new Date("2026-12-06T09:00:00Z"))).resolves.toMatchObject({
        scanned: 1, skipped: 1, failed: 0, submitted: 0,
        unconfirmedAudits: expected === "unconfirmed" ? 1 : 0,
        results: [{ tenantId: 20, auditState: expected }],
      });
      expect(insert).toHaveBeenCalledTimes(scenario === "not_configured" || scenario === "lookup_error" ? 0 : 1);
      expect(provider.send).not.toHaveBeenCalled();
    }
  );

  it("passes the provider message ID when quarantining an uncertain SMS outcome", async () => {
    const encrypted = encryptTenantCredential(JSON.stringify({ apiKey: "tenant-key-123" }));
    state.rpc
      .mockResolvedValueOnce({ data: [{ notification_id: 18, tenant_id: 20, recipient: "+970599000000", rendered_text: "تنبيه", api_endpoint: "https://tweetsms.ps", credential_ciphertext: encrypted.ciphertext, credential_iv: encrypted.iv, sender_name: "PowerHub", attempt_number: 1, character_count: 6, segment_count: 1 }], error: null })
      .mockResolvedValueOnce({ data: true, error: null })
      .mockResolvedValueOnce({ data: [{ notification_id: 18, status: "needs_review", attempt_number: 1 }], error: null });
    provider.balance.mockResolvedValueOnce({ ok: true, balance: 10 });
    provider.send.mockResolvedValueOnce({ ok: false, ambiguous: true, code: 123, message: "ambiguous", providerMessageId: "provider-18" });

    await expect(processNotificationById(18, 7)).resolves.toMatchObject({ status: "needs_review" });
    expect(state.rpc).toHaveBeenCalledWith("powerhub_mark_sms_needs_review", expect.objectContaining({
      p_notification_id: 18,
      p_provider_message_id: "provider-18",
    }));
  });


  it("keeps an uncertain provider result out of the failed state when quarantine persistence fails", async () => {
    const encrypted = encryptTenantCredential(JSON.stringify({ apiKey: "tenant-key-123" }));
    state.rpc
      .mockResolvedValueOnce({ data: [{ notification_id: 19, tenant_id: 20, recipient: "+970599000000", rendered_text: "تنبيه", api_endpoint: "https://tweetsms.ps", credential_ciphertext: encrypted.ciphertext, credential_iv: encrypted.iv, sender_name: "PowerHub", attempt_number: 1, character_count: 6, segment_count: 1 }], error: null })
      .mockResolvedValueOnce({ data: true, error: null })
      .mockResolvedValueOnce({ data: null, error: new Error("quarantine response lost") });
    state.from.mockImplementation(() => {
      const query: any = {};
      query.select = vi.fn(() => query);
      query.eq = vi.fn(() => query);
      query.maybeSingle = vi.fn().mockResolvedValue({ data: { status: "processing", provider_message_id: null }, error: null });
      return query;
    });
    provider.balance.mockResolvedValueOnce({ ok: true, balance: 10 });
    provider.send.mockRejectedValueOnce(new Error("network timeout"));

    await expect(processNotificationById(19, 7)).resolves.toMatchObject({
      status: "needs_review",
      reviewPersistenceState: "not_persisted",
      error: expect.stringContaining("نتيجة الإرسال غير مؤكدة"),
    });
    expect(state.rpc).toHaveBeenNthCalledWith(3, "powerhub_mark_sms_needs_review", expect.objectContaining({ p_notification_id: 19 }));
    expect(state.rpc).not.toHaveBeenCalledWith("powerhub_finish_sms_notification", expect.anything());
    expect(provider.send).toHaveBeenCalledTimes(1);
  });

  it("does not report a confirmed failure when both finish and quarantine RPCs fail after provider acceptance", async () => {
    const encrypted = encryptTenantCredential(JSON.stringify({ apiKey: "tenant-key-123" }));
    state.rpc
      .mockResolvedValueOnce({ data: [{ notification_id: 20, tenant_id: 20, recipient: "+970599000000", rendered_text: "تنبيه", api_endpoint: "https://tweetsms.ps", credential_ciphertext: encrypted.ciphertext, credential_iv: encrypted.iv, sender_name: "PowerHub", attempt_number: 1, character_count: 6, segment_count: 1 }], error: null })
      .mockResolvedValueOnce({ data: true, error: null })
      .mockResolvedValueOnce({ data: [], error: new Error("finish failed") })
      .mockResolvedValueOnce({ data: null, error: new Error("quarantine failed") });
    state.from.mockImplementation(() => {
      const query: any = {};
      query.select = vi.fn(() => query);
      query.eq = vi.fn(() => query);
      query.maybeSingle = vi.fn().mockResolvedValue({ data: { status: "processing", provider_message_id: null }, error: null });
      return query;
    });
    provider.balance.mockResolvedValueOnce({ ok: true, balance: 10 }).mockResolvedValueOnce({ ok: true, balance: 9 });
    provider.send.mockResolvedValueOnce({ ok: true, providerMessageId: "provider-20" });

    await expect(processNotificationById(20, 7)).resolves.toMatchObject({
      status: "needs_review",
      reviewPersistenceState: "not_persisted",
      error: expect.stringContaining("نتيجة التسليم غير مؤكدة"),
    });
    expect(state.rpc).toHaveBeenNthCalledWith(4, "powerhub_mark_sms_needs_review", expect.objectContaining({
      p_notification_id: 20,
      p_provider_message_id: "provider-20",
    }));
    expect(provider.send).toHaveBeenCalledTimes(1);
  });


  it("recognizes a committed review state when the RPC response is lost", async () => {
    const encrypted = encryptTenantCredential(JSON.stringify({ apiKey: "tenant-key-123" }));
    state.rpc
      .mockResolvedValueOnce({ data: [{ notification_id: 21, tenant_id: 20, recipient: "+970599000000", rendered_text: "تنبيه", api_endpoint: "https://tweetsms.ps", credential_ciphertext: encrypted.ciphertext, credential_iv: encrypted.iv, sender_name: "PowerHub", attempt_number: 1, character_count: 6, segment_count: 1 }], error: null })
      .mockResolvedValueOnce({ data: true, error: null })
      .mockResolvedValueOnce({ data: null, error: new Error("response lost after commit") });
    state.from.mockImplementation(() => {
      const query: any = {};
      query.select = vi.fn(() => query);
      query.eq = vi.fn(() => query);
      query.maybeSingle = vi.fn().mockResolvedValue({ data: { status: "needs_review", provider_message_id: "provider-21" }, error: null });
      return query;
    });
    provider.balance.mockResolvedValueOnce({ ok: true, balance: 10 });
    provider.send.mockRejectedValueOnce(new Error("network timeout"));

    await expect(processNotificationById(21, 7)).resolves.toMatchObject({ status: "needs_review", reviewPersistenceState: "persisted" });
    expect(state.from).toHaveBeenCalledWith("notification_messages");
    expect(provider.send).toHaveBeenCalledTimes(1);
  });

  it.each(["submitted", "unavailable"] as const)("reconciles rejected finish/review promises with %s read-back", async (readback) => {
    const encrypted = encryptTenantCredential(JSON.stringify({ apiKey: "tenant-key-123" }));
    state.rpc
      .mockResolvedValueOnce({ data: [{ notification_id: 23, tenant_id: 20, recipient: "+970599000000", rendered_text: "تنبيه", api_endpoint: "https://tweetsms.ps", credential_ciphertext: encrypted.ciphertext, credential_iv: encrypted.iv, sender_name: "PowerHub", attempt_number: 1, character_count: 6, segment_count: 1 }], error: null })
      .mockResolvedValueOnce({ data: true, error: null })
      .mockRejectedValueOnce(new Error("finish transport lost"))
      .mockRejectedValueOnce(new Error("review transport lost"));
    const query: any = {};
    query.select = vi.fn(() => query);
    query.eq = vi.fn(() => query);
    query.maybeSingle = readback === "submitted"
      ? vi.fn().mockResolvedValue({ data: { status: "submitted", provider_message_id: "provider-23" }, error: null })
      : vi.fn().mockRejectedValue(new Error("read-back transport lost"));
    state.from.mockReturnValue(query);
    provider.balance.mockResolvedValueOnce({ ok: true, balance: 10 }).mockResolvedValueOnce({ ok: true, balance: 9 });
    provider.send.mockResolvedValueOnce({ ok: true, providerMessageId: "provider-23" });

    const result = await processNotificationById(23, 7);
    if (readback === "submitted") {
      expect(result).toMatchObject({ status: "submitted", providerMessageId: "provider-23" });
    } else {
      expect(result).toMatchObject({ status: "needs_review", reviewPersistenceState: "unknown" });
    }
    expect(query.eq).toHaveBeenCalledWith("tenant_id", 20);
    expect(query.eq).toHaveBeenCalledWith("id", 23);
    expect(state.rpc).toHaveBeenCalledTimes(4);
    expect(provider.send).toHaveBeenCalledTimes(1);
  });

  it("reconciles a lost finish response from the committed submitted row", async () => {
    const encrypted = encryptTenantCredential(JSON.stringify({ apiKey: "tenant-key-123" }));
    state.rpc
      .mockResolvedValueOnce({ data: [{ notification_id: 22, tenant_id: 20, recipient: "+970599000000", rendered_text: "تنبيه", api_endpoint: "https://tweetsms.ps", credential_ciphertext: encrypted.ciphertext, credential_iv: encrypted.iv, sender_name: "PowerHub", attempt_number: 1, character_count: 6, segment_count: 1 }], error: null })
      .mockResolvedValueOnce({ data: true, error: null })
      .mockResolvedValueOnce({ data: null, error: new Error("finish response lost after commit") })
      .mockResolvedValueOnce({ data: null, error: new Error("claim already finalized") });
    state.from.mockImplementation(() => {
      const query: any = {};
      query.select = vi.fn(() => query);
      query.eq = vi.fn(() => query);
      query.maybeSingle = vi.fn().mockResolvedValue({ data: { status: "submitted", provider_message_id: "provider-22" }, error: null });
      return query;
    });
    provider.balance.mockResolvedValueOnce({ ok: true, balance: 10 }).mockResolvedValueOnce({ ok: true, balance: 9 });
    provider.send.mockResolvedValueOnce({ ok: true, providerMessageId: "provider-22" });

    await expect(processNotificationById(22, 7)).resolves.toMatchObject({ status: "submitted", providerMessageId: "provider-22" });
    expect(provider.send).toHaveBeenCalledTimes(1);
  });

});
