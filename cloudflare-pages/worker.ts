/**
 * Cloudflare Pages adapter for the existing PowerHub Express/tRPC release.
 * Static files are served by Pages. Protected requests use the original app,
 * with no changes to database contracts or session authorization.
 */
import { createServer } from "node:http";
import { httpServerHandler } from "cloudflare:node";

interface PagesEnv {
  ASSETS: { fetch(request: Request): Promise<Response> };
  VITE_SUPABASE_URL?: string;
  VITE_SUPABASE_PUBLISHABLE_KEY?: string;
  SUPABASE_URL?: string;
  SUPABASE_SERVICE_ROLE_KEY?: string;
  JWT_SECRET?: string;
  POWERHUB_CLOUDFLARE_PAGES?: string;
}

const productionProjectUrl = "https://vvcdiqcyhaloxesvpppc.supabase.co";
const commonHeaders = {
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "strict-origin-when-cross-origin",
  "Permissions-Policy": "camera=(), microphone=(), geolocation=(), payment=()",
  "X-Permitted-Cross-Domain-Policies": "none",
  "Cross-Origin-Opener-Policy": "same-origin",
  "Cross-Origin-Resource-Policy": "same-origin",
  "Strict-Transport-Security": "max-age=31536000; includeSubDomains",
};
const csp = "default-src 'self'; base-uri 'self'; object-src 'none'; FRAME_ANCESTORS; form-action 'self'; script-src 'self'; style-src 'self' 'unsafe-inline' https://fonts.googleapis.com; font-src 'self' data: https://fonts.gstatic.com; img-src 'self' data: blob: https:; connect-src 'self' https://*.supabase.co; worker-src 'self' blob:";
function json(status: number, data: Record<string, unknown>) {
  return new Response(JSON.stringify(data), { status, headers: { ...commonHeaders, "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store", "X-Frame-Options": "DENY" } });
}
function secured(response: Response, invoice: boolean, api: boolean) {
  const headers = new Headers(response.headers);
  for (const [key, value] of Object.entries(commonHeaders)) headers.set(key, value);
  headers.set("X-Frame-Options", invoice ? "SAMEORIGIN" : "DENY");
  headers.set("Content-Security-Policy", csp.replace("FRAME_ANCESTORS", invoice ? "frame-ancestors 'self'" : "frame-ancestors 'none'"));
  if (api || invoice || headers.get("Content-Type")?.includes("text/html")) headers.set("Cache-Control", "no-store, max-age=0");
  return new Response(response.body, { status: response.status, statusText: response.statusText, headers });
}
function configReady(env: PagesEnv) {
  // The release is pinned to the confirmed production project. Never fall back
  // to a different project, anonymous role, or newly generated signing secret.
  return env.POWERHUB_CLOUDFLARE_PAGES === "1"
    && process.env.POWERHUB_CLOUDFLARE_PAGES === "1"
    && env.VITE_SUPABASE_URL === productionProjectUrl
    && env.SUPABASE_URL === productionProjectUrl
    && Boolean(env.VITE_SUPABASE_PUBLISHABLE_KEY && env.SUPABASE_SERVICE_ROLE_KEY && env.JWT_SECRET)
    && process.env.VITE_SUPABASE_URL === env.VITE_SUPABASE_URL
    && process.env.SUPABASE_SERVICE_ROLE_KEY === env.SUPABASE_SERVICE_ROLE_KEY
    && process.env.JWT_SECRET === env.JWT_SECRET;
}
let handler: Promise<ReturnType<typeof httpServerHandler>> | undefined;
function getHandler() {
  // Import after binding validation to avoid booting a partially configured app.
  return handler ??= import("../server/_core/index").then(({ createPowerHubApp }) => {
    const server = createServer(createPowerHubApp());
    return httpServerHandler(server);
  }).catch(error => {
    handler = undefined;
    throw error;
  });
}
export default {
  async fetch(request: Request, env: PagesEnv, ctx: unknown): Promise<Response> {
    const url = new URL(request.url);
    const pathname = url.pathname;
    const api = /^\/(?:api|brand-assets|manus-storage)(?:\/|$)/.test(pathname);
    const invoice = /^\/invoice(?:\.html|\/[^/]+\/?)?$/.test(pathname);
    if (pathname === "/api/health" && request.method === "GET") {
      return json(200, { status: "ok", service: "powerhub-platform", runtime: "cloudflare-pages" });
    }
    if (api) {
      if (!configReady(env)) return json(503, { status: "not_ready", service: "powerhub-platform", error: "server_configuration_required" });
      // The existing Express server handles all API routes, including auth and
      // authorization. No direct database access is added by this adapter.
      try {
        const app = await getHandler();
        return secured(await app.fetch(request, env, ctx), false, true);
      } catch {
        return json(503, { status: "not_ready", service: "powerhub-platform", error: "server_runtime_unavailable" });
      }
    }
    if (request.method !== "GET" && request.method !== "HEAD") return json(405, { error: "method_not_allowed" });
    // Pages uses extensionless HTML URLs; invoice token URLs resolve to the
    // dedicated invoice entry, not the main SPA bundle.
    const assetUrl = invoice ? new URL("/invoice", request.url) : url;
    const assetRequest = new Request(assetUrl, request);
    const result = await env.ASSETS.fetch(assetRequest);
    return secured(result, invoice, false);
  },
};
