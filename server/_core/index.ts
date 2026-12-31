import "dotenv/config";
import express from "express";
import { createServer } from "http";
import net from "net";
import { createExpressMiddleware } from "@trpc/server/adapters/express";
import { appRouter } from "../routers";
import { createContext } from "./context";
import { serveStatic } from "./static";
import { receiveWhatsAppWebhook, verifyWhatsAppWebhook } from "../messaging-webhooks";
import { httpRateLimitMiddleware } from "../http-rate-limit";
import { rateLimit } from "express-rate-limit";
import { registerMobileApi } from "../mobile-api";
import { isVercelRuntime } from "./runtime";
import { registerBrandAssetProxy } from "./storageProxy";
import { healthHandler, readinessHandler } from "./health";
import { b5TraceMiddleware } from "../b5-request-trace";
import { cleanLaunchMessagingBlocked as cleanLaunchPreparationBlocked } from "../launch-messaging-admission";

// A scheduler invocation can finish without confirming every claimed record.
const validRetentionCount = (value: unknown): value is number =>
  typeof value === "number" && Number.isSafeInteger(value) && value >= 0;

function validDueScan(value: unknown): value is { observed: number; limit: number; limitReached: boolean } {
  if (!value || typeof value !== "object" || Array.isArray(value)) return false;
  const x = value as Record<string, unknown>;
  return validRetentionCount(x.observed) && x.limit === 200 &&
    x.observed <= 200 && x.limitReached === (x.observed === 200);
}

function isPortAvailable(port: number): Promise<boolean> {
  return new Promise(resolve => {
    const server = net.createServer();
    server.listen(port, () => {
      server.close(() => resolve(true));
    });
    server.on("error", () => resolve(false));
  });
}

async function findAvailablePort(startPort: number = 3000): Promise<number> {
  for (let port = startPort; port < startPort + 20; port++) {
    if (await isPortAvailable(port)) {
      return port;
    }
  }
  throw new Error(`No available port found starting from ${startPort}`);
}

export function createPowerHubApp() {
  const app = express();
  app.disable("x-powered-by");
  app.set("trust proxy", 1);
  app.use((req, res, next) => {
    res.setHeader("X-Content-Type-Options", "nosniff");
    res.setHeader("Referrer-Policy", "strict-origin-when-cross-origin");
    res.setHeader("X-Frame-Options", "DENY");
    res.setHeader("Permissions-Policy", "camera=(self), microphone=(), geolocation=()");
    if (req.secure || req.headers["x-forwarded-proto"] === "https") {
      res.setHeader("Strict-Transport-Security", "max-age=31536000; includeSubDomains");
    }
    next();
  });
  app.use((req, res, next) => {
    if (req.path.startsWith("/api/webhooks/whatsapp/") && Number(req.headers["content-length"] ?? 0) > 256 * 1024) {
      return res.status(413).json({ error: "webhook_payload_too_large" });
    }
    return next();
  });
  // The clean launch can leave legacy scheduled ingress paused even if an
  // old scheduler still has a valid bearer or reaches the new app origin.
  // Only unrelated non-Pages deployments retain the legacy unset default.
  // The selected launch target stays inert even with a valid legacy secret
  // and explicit unpause; a separate cutover must replace this admission.
  app.use("/api/scheduled", (_req, res, next) => {
    const pause = process.env.POWERHUB_PAUSE_SCHEDULED_JOBS;
    if (!cleanLaunchPreparationBlocked() &&
        (pause === "false" || (pause === undefined && process.env.POWERHUB_CLOUDFLARE_PAGES !== "1"))) return next();
    return res.status(410).json({ error: "scheduled_jobs_disabled" });
  });
  // Keep the same Express route for admission and both existing handlers.
  const whatsappWebhookPath = "/api/webhooks/whatsapp/:tenantId";
  app.all(whatsappWebhookPath, (_req, res, next) => {
    if (cleanLaunchPreparationBlocked() || (process.env.POWERHUB_CLOUDFLARE_PAGES === "1" &&
        process.env.POWERHUB_PAGES_WHATSAPP_INGRESS !== "enabled")) {
      return res.status(410).json({ error: "whatsapp_ingress_disabled" });
    }
    return next();
  });
  // Configure body parser with larger size limit for file uploads
  app.use(express.json({ limit: "15mb", verify: (req, _res, buffer) => { (req as express.Request & { rawBody?: Buffer }).rawBody = buffer; } }));
  app.use(express.urlencoded({ limit: "2mb", extended: true }));
  app.get("/api/health", healthHandler);
  app.get("/api/ready", readinessHandler);
  registerBrandAssetProxy(app);
  registerMobileApi(app);
  app.get(whatsappWebhookPath, rateLimit({
    windowMs: 300_000, limit: 60, standardHeaders: "draft-8", legacyHeaders: false,
  }), httpRateLimitMiddleware({
    scope: "whatsapp-webhook-verify-ip", windowSeconds: 300, maxAttempts: 30,
  }), verifyWhatsAppWebhook);
  app.post(whatsappWebhookPath, rateLimit({
    windowMs: 300_000, limit: 600, standardHeaders: "draft-8", legacyHeaders: false,
  }), httpRateLimitMiddleware({
    scope: "whatsapp-webhook-delivery-ip", windowSeconds: 300, maxAttempts: 300,
  }), receiveWhatsAppWebhook);
  app.all("/api/scheduled/process-invoice-notifications", async (req, res) => {
    const configuredSecret = process.env.CRON_SECRET;
    const authorization = req.headers.authorization ?? "";
    if (!configuredSecret || authorization !== `Bearer ${configuredSecret}`) {
      return res.status(401).json({ error: "unauthorized" });
    }
    if (req.method !== "POST") return res.status(405).json({ error: "method_not_allowed" });
    try {
      const { processAutomaticInvoiceNotifications, processAutomaticUnifiedNotifications, processAutomaticFuelAlertEvaluation, processAutomaticMaintenanceAlertEvaluation } = await import("../notification-worker");
      const { processUnifiedMessagingAutomations } = await import("../powerhub-unified-messaging");
      const invoiceResult = await processAutomaticInvoiceNotifications();
      const unifiedAutomationResult = await processUnifiedMessagingAutomations();
      const unifiedDispatchResult = await processAutomaticUnifiedNotifications();
      const fuelAlertEvaluationResult = await processAutomaticFuelAlertEvaluation();
      const maintenanceAlertEvaluationResult = await processAutomaticMaintenanceAlertEvaluation();
      const result = {
        invoice: invoiceResult,
        unified: unifiedAutomationResult,
        unifiedDispatch: unifiedDispatchResult,
        fuelAlerts: fuelAlertEvaluationResult,
        maintenanceAlerts: maintenanceAlertEvaluationResult,
      };
      // A completed scheduler invocation is not proof that every automation,
      // dispatch, or audit succeeded. Preserve the completed work and avoid
      // treating an ambiguous delivery as a request to resend it.
      const scanUnverified =
        !validDueScan(invoiceResult.dueScan) || !validDueScan(unifiedDispatchResult.dueScan) ||
        !validRetentionCount(invoiceResult.scanned) || !validRetentionCount(invoiceResult.deferred) ||
        invoiceResult.scanned + invoiceResult.deferred !== invoiceResult.dueScan.observed ||
        !validRetentionCount(unifiedDispatchResult.scanned) || !validRetentionCount(unifiedDispatchResult.blockedScopes) ||
        unifiedDispatchResult.scanned + unifiedDispatchResult.blockedScopes > unifiedDispatchResult.dueScan.observed;
      const requiresReview = scanUnverified ||
        invoiceResult.failed > 0 || invoiceResult.needsReview > 0 ||
        invoiceResult.unconfirmedAudits > 0 ||
        unifiedAutomationResult.blockedScopes > 0 ||
        unifiedAutomationResult.unconfirmedAudits > 0 ||
        unifiedAutomationResult.unconfirmedClaims > 0 ||
        unifiedAutomationResult.unconfirmedFinalizations > 0 ||
        unifiedAutomationResult.results.some(row =>
          row.status === "failed" || row.status === "unconfirmed" ||
          (typeof row.failed === "number" && row.failed > 0)) ||
        unifiedDispatchResult.blockedScopes > 0 ||
        unifiedDispatchResult.failed > 0 || unifiedDispatchResult.needsReview > 0 ||
        unifiedDispatchResult.unconfirmedAudits > 0;
      return res.status(200).json({
        ok: !requiresReview,
        status: requiresReview ? "completed_with_unresolved"
          : invoiceResult.deferred > 0 ? "completed_with_deferred"
          : invoiceResult.dueScan.limitReached || unifiedDispatchResult.dueScan.limitReached
            ? "completed_with_possible_backlog" : "completed",
        ...result,
      });
    } catch (error) {
      console.error("[process-invoice-notifications] scheduled run failed", error);
      return res.status(500).json({ ok: false, error: "invoice_notification_schedule_failed" });
    }
  });
  app.all("/api/scheduled/subscriber-retention", async (req, res) => {
    const configuredSecret = process.env.CRON_SECRET;
    const authorization = req.headers.authorization ?? "";
    if (!configuredSecret || authorization !== `Bearer ${configuredSecret}`) return res.status(401).json({ error: "unauthorized" });
    if (req.method !== "POST") return res.status(405).json({ error: "method_not_allowed" });
    try {
      const { processSubscriberRetention } = await import("../subscriber-retention");
      const result = await processSubscriberRetention();
      const requiresReview = !result ||
        ![result.claimed, result.purged, result.failed].every(validRetentionCount) ||
        result.purged !== result.claimed || result.failed !== 0 ||
        !Array.isArray(result.failures) || result.failures.length !== 0;
      return res.status(200).json({
        ...result, ok: !requiresReview,
        status: requiresReview ? "completed_with_unresolved" : "completed",
      });
    } catch (error) {
      console.error("[subscriber-retention] scheduled run failed", error);
      return res.status(500).json({ ok: false, error: "subscriber_retention_failed" });
    }
  });
  app.all("/api/scheduled/payment-documentation-retention", async (req, res) => {
    const configuredSecret = process.env.CRON_SECRET;
    const authorization = req.headers.authorization ?? "";
    if (!configuredSecret || authorization !== `Bearer ${configuredSecret}`) {
      return res.status(401).json({ error: "unauthorized" });
    }
    if (req.method !== "POST") return res.status(405).json({ error: "method_not_allowed" });
    try {
      const { cleanupExpiredStorageImages } = await import("../storage-image-retention");
      // A caller holding CRON_SECRET may explicitly request a read-only dry run,
      // even after scheduled cleanup is enabled for actual deletion.
      const requestedDryRun = req.body && typeof req.body === "object" && (req.body as { dryRun?: unknown }).dryRun === true;
      const result = await cleanupExpiredStorageImages(new Date(), requestedDryRun ? { dryRun: true } : {});
      // A deferred/already-completed claim is not itself a failed deletion,
      // but it cannot establish that every eligible object was removed in this run.
      const requiresReview = !result || typeof result.dryRun !== "boolean" ||
        ![result.failed, result.claimTrackingFailures, result.expiredImagesFound,
          result.claimedForRemoval, result.deleted, result.deferredOrAlreadyCompleted].every(validRetentionCount) ||
        result.failed !== 0 || result.claimTrackingFailures !== 0 ||
        !Array.isArray(result.failures) || result.failures.length !== 0 ||
        (requestedDryRun && result.dryRun !== true) ||
        (result.dryRun
          ? result.claimedForRemoval !== 0 || result.deleted !== 0 ||
            result.deferredOrAlreadyCompleted !== 0 ||
            result.dryRunEffects?.databaseWrites !== 0 || result.dryRunEffects?.storageDeleteRequests !== 0
          : result.claimedForRemoval !== result.deleted ||
            !Number.isSafeInteger(result.claimedForRemoval + result.deferredOrAlreadyCompleted) ||
            result.claimedForRemoval + result.deferredOrAlreadyCompleted !== result.expiredImagesFound);
      return res.status(200).json({
        ...result, ok: !requiresReview,
        status: requiresReview ? "completed_with_unresolved"
          : result.deferredOrAlreadyCompleted > 0 ? "completed_with_deferred" : "completed",
      });
    } catch (error) {
      console.error("[storage-image-retention] cleanup failed", error);
      return res.status(500).json({ ok: false, error: "storage_image_retention_failed" });
    }
  });
  app.all("/api/scheduled/*", (_req, res) => res.status(410).json({
    error: "scheduled_jobs_disabled",
    message: "هذا المسار قديم؛ تتم الجدولة حالياً عبر Supabase Cron.",
  }));
  // tRPC API
  // Emit low-volume latency telemetry for slow API requests only. Never log
  // request bodies, authorization headers, cookies, or user-supplied values.
  app.use("/api/trpc", (req, res, next) => {
    const startedAt = performance.now();
    res.once("finish", () => {
      const durationMs = Math.round(performance.now() - startedAt);
      if (durationMs < 800) return;
      // Use only the pathname (never the query string, which can contain input).
      // Express strips the mounted prefix from req.path, so originalUrl is needed
      // to capture tRPC procedure names in batched requests.
      const route = req.originalUrl
        .split("?", 1)[0]
        .replace(/^\/api\/trpc\/?/, "")
        .split(",")
        .map((part) => part.replace(/[^a-zA-Z0-9_.$/-]/g, "").slice(0, 120))
        .filter(Boolean)
        .join(",");
      console.warn("[PowerHub API latency]", {
        route: route || "unknown",
        method: req.method,
        status: res.statusCode,
        durationMs,
        responseBytes: Number(res.getHeader("content-length") ?? 0) || undefined,
        vercelRegion: process.env.VERCEL_REGION ?? "local",
      });
    });
    next();
  });
  app.use("/api/trpc", b5TraceMiddleware);
  app.use(
    "/api/trpc",
    createExpressMiddleware({
      router: appRouter,
      createContext,
    })
  );
  return app;
}

async function startServer() {
  const app = createPowerHubApp();
  const server = createServer(app);
  // development mode uses Vite, production mode uses static files
  if (process.env.NODE_ENV === "development") {
    const viteModulePath = process.env.POWERHUB_VITE_MODULE ?? "./vite";
    const { setupVite } = await import(viteModulePath);
    await setupVite(app, server);
  } else {
    serveStatic(app);
  }

  const preferredPort = parseInt(process.env.PORT || "3000");
  const port = await findAvailablePort(preferredPort);

  if (port !== preferredPort) {
    console.log(`Port ${preferredPort} is busy, using port ${port} instead`);
  }

  server.listen(port, () => {
    console.log(`Server running on http://localhost:${port}/`);
  });
}

if (!isVercelRuntime() && process.env.POWERHUB_CLOUDFLARE_PAGES !== "1") {
  startServer().catch(console.error);
}
