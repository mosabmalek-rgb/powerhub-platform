import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import type { AddressInfo } from "node:net";

const workers = vi.hoisted(() => ({
  invoice: vi.fn(), automate: vi.fn(), dispatch: vi.fn(), fuel: vi.fn(),
  maintenance: vi.fn(), subscriber: vi.fn(), images: vi.fn(),
}));
vi.mock("./_core/runtime", async importOriginal => ({
  ...await importOriginal<typeof import("./_core/runtime")>(),
  isVercelRuntime: () => true,
}));
vi.mock("./notification-worker", () => ({
  processAutomaticInvoiceNotifications: workers.invoice,
  processAutomaticUnifiedNotifications: workers.dispatch,
  processAutomaticFuelAlertEvaluation: workers.fuel,
  processAutomaticMaintenanceAlertEvaluation: workers.maintenance,
}));
vi.mock("./powerhub-unified-messaging", async importOriginal => ({
  ...await importOriginal<typeof import("./powerhub-unified-messaging")>(),
  processUnifiedMessagingAutomations: workers.automate,
}));
vi.mock("./subscriber-retention", () => ({ processSubscriberRetention: workers.subscriber }));
vi.mock("./storage-image-retention", () => ({ cleanupExpiredStorageImages: workers.images }));

import { createPowerHubApp } from "./_core/index";

const server = createPowerHubApp();
const secret = "disposable-schedule-contract-not-a-hosted-secret";
const paths = {
  invoice: "process-invoice-notifications",
  subscriber: "subscriber-retention",
  images: "payment-documentation-retention",
};
const alerts = { skipped: false, notificationsCreated: 0 };
const emptyDueScan = { observed: 0, limit: 200, limitReached: false };
const invoiceOK = { failed: 0, needsReview: 0, unconfirmedAudits: 0, scanned: 0, deferred: 0, dueScan: emptyDueScan };
const automationOK = { blockedScopes: 0, unconfirmedAudits: 0, unconfirmedClaims: 0, unconfirmedFinalizations: 0, results: [] };
const dispatchOK = { blockedScopes: 0, failed: 0, needsReview: 0, unconfirmedAudits: 0, scanned: 0, dueScan: emptyDueScan };
const subscriberOK = { claimed: 2, purged: 2, failed: 0, failures: [] };
const imagesDryOK = {
  dryRun: true, failed: 0, claimTrackingFailures: 0, expiredImagesFound: 2,
  claimedForRemoval: 0, deleted: 0, deferredOrAlreadyCompleted: 0, failures: [],
  dryRunEffects: { databaseWrites: 0, storageDeleteRequests: 0 },
};
const imagesWriteOK = { ...imagesDryOK, dryRun: false, claimedForRemoval: 2, deleted: 2 };
let origin: string;
let listener: ReturnType<typeof server.listen>;
beforeAll(async () => {
  listener = server.listen(0, "127.0.0.1");
  await new Promise<void>((resolve, reject) => listener.once("listening", resolve).once("error", reject));
  origin = "http://127.0.0.1:" + (listener.address() as AddressInfo).port;
});
afterAll(async () => {
  listener.closeAllConnections();
  await new Promise<void>((resolve, reject) => listener.close(err => err ? reject(err) : resolve()));
});
beforeEach(() => {
  vi.resetAllMocks();
  vi.stubEnv("CRON_SECRET", secret);
  workers.invoice.mockResolvedValue(invoiceOK);
  workers.automate.mockResolvedValue(automationOK);
  workers.dispatch.mockResolvedValue(dispatchOK);
  workers.fuel.mockResolvedValue(alerts);
  workers.maintenance.mockResolvedValue(alerts);
  workers.subscriber.mockResolvedValue(subscriberOK);
  workers.images.mockResolvedValue(imagesDryOK);
});
afterEach(() => { vi.restoreAllMocks(); vi.unstubAllEnvs(); });

function scheduled(path: string, method: "GET" | "POST", authorization?: string, body?: object) {
  return fetch(origin+"/api/scheduled/"+path, {
    method, signal: AbortSignal.timeout(5000),
    headers: {
      ...(authorization ? { authorization } : {}),
      ...(body ? { "content-type": "application/json" } : {}),
    },
    ...(body ? { body: JSON.stringify(body) } : {}),
  });
}
function assertNoWorker() {
  for (const w of Object.values(workers)) expect(w).not.toHaveBeenCalled();
}

describe("external scheduler receiver over loopback HTTP (all workers stubbed)", () => {
  it("retires the legacy route with no fallback worker", async () => {
    const response = await scheduled("process-notifications", "POST", "Bearer "+secret);
    expect(response.status).toBe(410);
    await expect(response.json()).resolves.toMatchObject({ error: "scheduled_jobs_disabled" });
    assertNoWorker();
  });
  it.each(Object.values(paths))("checks authentication before method and never invokes unauthorized workers (%s)", async path => {
    const absent = await scheduled(path, "GET");
    const wrong = await scheduled(path, "POST", "Bearer wrong", { dryRun: true });
    const method = await scheduled(path, "GET", "Bearer "+secret);
    expect([absent.status, wrong.status, method.status]).toEqual([401, 401, 405]);
    vi.stubEnv("CRON_SECRET", "");
    expect((await scheduled(path, "POST", "Bearer "+secret)).status).toBe(401);
    assertNoWorker();
  });
  it.each(["true", "", "unexpected"])("pauses all three known routes before any worker even with valid authorization (%j)", async pause => {
    vi.stubEnv("POWERHUB_PAUSE_SCHEDULED_JOBS", pause);
    for (const path of Object.values(paths)) {
      const response = await scheduled(path, "POST", "Bearer "+secret, { dryRun: false });
      expect(response.status).toBe(410);
      await expect(response.json()).resolves.toEqual({ error: "scheduled_jobs_disabled" });
    }
    const liveness=await fetch(origin+"/api/health",{signal:AbortSignal.timeout(5000)});
    expect(liveness.status).toBe(200);
    assertNoWorker();
  });
  it.each([
    ["SUPABASE_URL", "https://wfsaitbkrxjufhihjyim.supabase.co"],
    ["VITE_SUPABASE_URL", "https://wfsaitbkrxjufhihjyim.supabase.co"],
    ["POWERHUB_APPROVED_SUPABASE_ORIGIN", "https://wfsaitbkrxjufhihjyim.supabase.co"],
    ["POWERHUB_CLEAN_LAUNCH_PHASE", ""],
  ])("keeps prepared launch scheduler ingress inert even with explicit unpause (%s)", async (field, value) => {
    vi.stubEnv(field, value);
    vi.stubEnv("POWERHUB_PAUSE_SCHEDULED_JOBS", "false");
    for (const pages of ["1", "0"]) {
      vi.stubEnv("POWERHUB_CLOUDFLARE_PAGES", pages);
      for (const path of Object.values(paths)) {
        const response = await scheduled(path, "POST", "Bearer "+secret, { dryRun: false });
        expect(response.status).toBe(410);
        await expect(response.json()).resolves.toEqual({ error: "scheduled_jobs_disabled" });
      }
    }
    assertNoWorker();
  });
  it("restores the scheduled path only after an explicit unpause without bypassing authorization", async () => {
    vi.stubEnv("POWERHUB_PAUSE_SCHEDULED_JOBS", "false");
    expect((await scheduled(paths.invoice,"POST","Bearer wrong")).status).toBe(401);
    assertNoWorker();
    expect((await scheduled(paths.invoice,"POST","Bearer "+secret)).status).toBe(200);
    expect(workers.invoice).toHaveBeenCalledOnce();
  });
  it("rejects the retired credential after unpause on every legacy scheduled path", async () => {
    vi.stubEnv("POWERHUB_PAUSE_SCHEDULED_JOBS", "false");
    const launchSecret = "new-disposable-schedule-contract";
    vi.stubEnv("CRON_SECRET", launchSecret);
    for (const path of Object.values(paths)) {
      const denied = await scheduled(path, "POST", "Bearer "+secret, { dryRun: false });
      expect(denied.status).toBe(401);
      await expect(denied.json()).resolves.toEqual({ error: "unauthorized" });
    }
    assertNoWorker();
    expect((await scheduled(paths.invoice,"POST","Bearer "+launchSecret)).status).toBe(200);
    expect(workers.invoice).toHaveBeenCalledOnce();
    expect(workers.subscriber).not.toHaveBeenCalled();
    expect(workers.images).not.toHaveBeenCalled();
  });
  it("returns all five successful result groups and invokes each worker once", async () => {
    const response = await scheduled(paths.invoice, "POST", "Bearer "+secret);
    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toEqual({
      ok: true, status: "completed", invoice: invoiceOK, unified: automationOK,
      unifiedDispatch: dispatchOK, fuelAlerts: alerts, maintenanceAlerts: alerts,
    });
    for (const worker of [workers.invoice, workers.automate, workers.dispatch, workers.fuel, workers.maintenance]) expect(worker).toHaveBeenCalledOnce();
    expect(workers.subscriber).not.toHaveBeenCalled();
    expect(workers.images).not.toHaveBeenCalled();
  });
  it.each(["invoice", "claim", "automation", "dispatch"] as const)("keeps unresolved %s visible without retry or a false success", async issue => {
    if (issue === "invoice") workers.invoice.mockResolvedValueOnce({ ...invoiceOK, needsReview: 1 });
    if (issue === "claim") workers.automate.mockResolvedValueOnce({ ...automationOK, unconfirmedClaims: 1 });
    if (issue === "automation") workers.automate.mockResolvedValueOnce({ ...automationOK, results: [{ status: "unconfirmed" }] });
    if (issue === "dispatch") workers.dispatch.mockResolvedValueOnce({ ...dispatchOK, blockedScopes: 1 });
    const response = await scheduled(paths.invoice, "POST", "Bearer "+secret);
    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({ ok: false, status: "completed_with_unresolved" });
    for (const worker of [workers.invoice, workers.automate, workers.dispatch, workers.fuel, workers.maintenance]) expect(worker).toHaveBeenCalledOnce();
  });
  it.each([
    { invoice: { ...invoiceOK, scanned: 50, deferred: 3, dueScan: { observed: 53, limit: 200, limitReached: false } }, dispatch: dispatchOK, ok: true, status: "completed_with_deferred" },
    { invoice: { ...invoiceOK, scanned: 200, dueScan: { observed: 200, limit: 200, limitReached: true } }, dispatch: dispatchOK, ok: true, status: "completed_with_possible_backlog" },
    { invoice: invoiceOK, dispatch: { ...dispatchOK, scanned: 199, dueScan: { observed: 200, limit: 200, limitReached: true } }, ok: true, status: "completed_with_possible_backlog" },
    { invoice: { ...invoiceOK, scanned: 1, deferred: 1, needsReview: 1, dueScan: { observed: 2, limit: 200, limitReached: false } }, dispatch: dispatchOK, ok: false, status: "completed_with_unresolved" },
    { invoice: { ...invoiceOK, deferred: "0" }, dispatch: dispatchOK, ok: false, status: "completed_with_unresolved" },
    { invoice: { ...invoiceOK, dueScan: { observed: 200, limit: 200, limitReached: false } }, dispatch: dispatchOK, ok: false, status: "completed_with_unresolved" },
    { invoice: invoiceOK, dispatch: { ...dispatchOK, scanned: 2, dueScan: { observed: 1, limit: 200, limitReached: false } }, ok: false, status: "completed_with_unresolved" },
  ])("reports observed continuation without starting another pass ($status)", async ({ invoice, dispatch, ok, status }) => {
    workers.invoice.mockResolvedValueOnce(invoice);
    workers.dispatch.mockResolvedValueOnce(dispatch);
    const response = await scheduled(paths.invoice, "POST", "Bearer "+secret);
    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({ ok, status, invoice, unifiedDispatch: dispatch });
    for (const worker of [workers.invoice, workers.automate, workers.dispatch, workers.fuel, workers.maintenance]) {
      expect(worker).toHaveBeenCalledOnce();
    }
  });
  it("fails on thrown worker error without continuing or leaking its detail in HTTP", async () => {
    vi.spyOn(console,"error").mockImplementation(() => {});
    workers.automate.mockRejectedValueOnce(new Error("synthetic private upstream detail"));
    const response = await scheduled(paths.invoice, "POST", "Bearer "+secret);
    expect(response.status).toBe(500);
    await expect(response.json()).resolves.toEqual({ ok: false, error: "invoice_notification_schedule_failed" });
    expect(workers.invoice).toHaveBeenCalledOnce();
    expect(workers.automate).toHaveBeenCalledOnce();
    expect(workers.dispatch).not.toHaveBeenCalled();
    expect(workers.fuel).not.toHaveBeenCalled();
    expect(workers.maintenance).not.toHaveBeenCalled();
  });
  it("confirms complete subscriber retention, preserving counts", async () => {
    const response = await scheduled(paths.subscriber, "POST", "Bearer "+secret);
    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toEqual({ ...subscriberOK, ok: true, status: "completed" });
    expect(workers.subscriber).toHaveBeenCalledOnce();
  });
  it.each([
    { claimed: 2, purged: 1, failed: 1, failures: [] },
    { claimed: 2, purged: 1, failed: 0, failures: [] },
    { ...subscriberOK, purged: 3 }, { ...subscriberOK, failed: "0" },
  ])("keeps partial or invalid subscriber retention unresolved without retry (%j)", async result => {
    workers.subscriber.mockResolvedValueOnce(result);
    const response = await scheduled(paths.subscriber, "POST", "Bearer "+secret);
    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toEqual({ ...result, ok: false, status: "completed_with_unresolved" });
    expect(workers.subscriber).toHaveBeenCalledOnce();
  });
  it("confirms a fully reported image removal batch", async () => {
    workers.images.mockResolvedValueOnce(imagesWriteOK);
    const response = await scheduled(paths.images, "POST", "Bearer "+secret);
    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toEqual({ ...imagesWriteOK, ok: true, status: "completed" });
    expect(workers.images).toHaveBeenCalledOnce();
  });
  it("distinguishes accounted-for deferred images from confirmed removal", async () => {
    const result = { ...imagesWriteOK, claimedForRemoval: 1, deleted: 1, deferredOrAlreadyCompleted: 1 };
    workers.images.mockResolvedValueOnce(result);
    const response = await scheduled(paths.images, "POST", "Bearer "+secret);
    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toEqual({ ...result, ok: true, status: "completed_with_deferred" });
    expect(workers.images).toHaveBeenCalledOnce();
  });
  it.each([
    { ...imagesWriteOK, failed: 1 }, { ...imagesWriteOK, claimTrackingFailures: 1 },
    { ...imagesWriteOK, deleted: 1 },
    { ...imagesWriteOK, claimedForRemoval: 1, deleted: 1 },
    { ...imagesDryOK, deleted: 1 },
    { ...imagesDryOK, dryRunEffects: { databaseWrites: 1, storageDeleteRequests: 0 } },
    { ...imagesWriteOK, failed: "0" },
  ])("keeps image custody gaps or malformed results unresolved (%j)", async result => {
    workers.images.mockResolvedValueOnce(result);
    const response = await scheduled(paths.images, "POST", "Bearer "+secret);
    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toEqual({ ...result, ok: false, status: "completed_with_unresolved" });
    expect(workers.images).toHaveBeenCalledOnce();
  });
  it("keeps a contradictory dry-run response unresolved", async () => {
    workers.images.mockResolvedValueOnce(imagesWriteOK);
    const response = await scheduled(paths.images, "POST", "Bearer "+secret, { dryRun: true });
    expect(response.status).toBe(200);
    await expect(response.json()).resolves.toMatchObject({ ok: false, status: "completed_with_unresolved" });
    expect(workers.images).toHaveBeenCalledOnce();
  });
  it("forwards only a boolean true dry-run request, never a request to force deletion", async () => {
    for (const dryRun of [true, false, "true"]) {
      const response = await scheduled(paths.images, "POST", "Bearer "+secret, { dryRun });
      expect(response.status).toBe(200);
      await expect(response.json()).resolves.toMatchObject({
        ok: true, status: "completed", dryRun: true, dryRunEffects: { databaseWrites: 0, storageDeleteRequests: 0 },
      });
    }
    expect(workers.images.mock.calls.map(args => args[1])).toEqual([{ dryRun: true }, {}, {}]);
    expect(workers.invoice).not.toHaveBeenCalled();
    expect(workers.subscriber).not.toHaveBeenCalled();
  });
});
