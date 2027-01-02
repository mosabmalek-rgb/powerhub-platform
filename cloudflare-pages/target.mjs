import { cleanSupabaseOrigin } from "../scripts/pr359-cba-supabase-origins.mjs";

const isPublishable = value => typeof value === "string" && /^sb_publishable_[A-Za-z0-9_-]+$/.test(value);

const isSupabaseSecret = value => typeof value === "string" && /^sb_secret_[A-Za-z0-9_-]+$/.test(value);

const isRuntimeSecret = value => typeof value === "string" && value.length > 0 && value === value.trim();

// The API uses JWT_SECRET for both signed sessions and HMAC rate-limit
// identities. A short key may boot the worker but every protected login
// request then fails in the rate limiter. Keep the signing key independent
// of the two Supabase credentials so provider key rotation is not a session
// key change or a reset of the admission buckets.
const independentSigningSecret = env => isRuntimeSecret(env.JWT_SECRET)
 && env.JWT_SECRET.length >= 32
 && !/^sb_(?:publishable|secret)_/.test(env.JWT_SECRET)
 && env.JWT_SECRET !== env.SUPABASE_SERVICE_ROLE_KEY
 && env.JWT_SECRET !== env.VITE_SUPABASE_PUBLISHABLE_KEY;

// Auth/API traffic and Realtime must use the same approved project. HTTPS
// does not grant cross-origin WSS in CSP, so list the secure socket explicitly.
export function pagesSupabaseConnectSources(buildTarget) {
 const target=cleanSupabaseOrigin(buildTarget);
 if (buildTarget!==target) throw new Error("Pages CSP requires the canonical build target");
 return target+" "+target.replace(/^https:\/\//,"wss://");
}

export function resolvePagesBuildTarget(env) {
 const target = cleanSupabaseOrigin(env.POWERHUB_APPROVED_SUPABASE_ORIGIN);
 if (env.VITE_SUPABASE_URL !== target || !isPublishable(env.VITE_SUPABASE_PUBLISHABLE_KEY)) {
  throw new Error("Browser build configuration must match the approved clean target");
 }
 return { target, publishableKey: env.VITE_SUPABASE_PUBLISHABLE_KEY };
}

export function pagesRuntimeReady(env, runtime, buildTarget, buildPublishableKey) {
 let target;
 try { target = cleanSupabaseOrigin(buildTarget); } catch { return false; }
 return target === buildTarget
  && env.POWERHUB_CLOUDFLARE_PAGES === "1" && runtime.POWERHUB_CLOUDFLARE_PAGES === "1"
  && env.POWERHUB_APPROVED_SUPABASE_ORIGIN === target && runtime.POWERHUB_APPROVED_SUPABASE_ORIGIN === target
  && env.SUPABASE_URL === target && runtime.SUPABASE_URL === target
  && env.VITE_SUPABASE_URL === target && runtime.VITE_SUPABASE_URL === target
  && isPublishable(buildPublishableKey) && env.VITE_SUPABASE_PUBLISHABLE_KEY === buildPublishableKey
  && runtime.VITE_SUPABASE_PUBLISHABLE_KEY === buildPublishableKey
  && isSupabaseSecret(env.SUPABASE_SERVICE_ROLE_KEY) && independentSigningSecret(env)
  && runtime.SUPABASE_SERVICE_ROLE_KEY === env.SUPABASE_SERVICE_ROLE_KEY
  && runtime.JWT_SECRET === env.JWT_SECRET;
}

/** Pages must not inherit an implicit enabled default from the legacy Express routes. */
export function pagesSchedulerConfigAllowsHandoff(env, runtime) {
 const pause = env.POWERHUB_PAUSE_SCHEDULED_JOBS;
 if (pause !== runtime.POWERHUB_PAUSE_SCHEDULED_JOBS) return false;
 if (pause === "true") return true; // Express must still enforce the pause.
 if (pause !== "false") return false;
 const secret = env.CRON_SECRET;
 return isRuntimeSecret(secret) && secret === runtime.CRON_SECRET;
}
