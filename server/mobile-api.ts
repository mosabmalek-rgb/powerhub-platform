import { parseCanonicalReadingCycle } from "../shared/reading-cycle-instant";
import type { Express, Request, Response } from "express";
import { rateLimit } from "express-rate-limit";
import { createClient } from "@supabase/supabase-js";
import { resolveSupabaseAuthProjectConfig } from "./supabase-project-config";
import { SignJWT, jwtVerify } from "jose";
import { z } from "zod";
import crypto from "node:crypto";
import { can, applyStaffCapabilityOverrides, defaultCapabilitiesForRole, type PowerCapability, type PowerRole } from "../shared/powerhub-rbac";
import { storagePutPrivate, storageRemove } from "./storage";
import { supabaseAdmin } from "./supabase-admin";
import { consumeHttpRateLimit, getClientIp } from "./http-rate-limit";
import { activeTenantMembershipOrFilter, isTenantMembershipUnexpired } from "./tenant-membership-expiry";
import { decodeMobileDeltaCursor, encodeMobileDeltaCursor, MobileCursorError, mobileDeltaScopeVersion, nextMobileDeltaCursor, type MobileDeltaCursor } from "./mobile-delta-protocol";
import { loadMobileDeltaScope, mobileBootstrapIds, mobileDeltaEvents, mobileDeltaFence, mobileDeltaProject } from "./mobile-delta-service";

const ACCESS_TOKEN_TTL_SECONDS = 15 * 60;
const REFRESH_TOKEN_TTL_DAYS = 30;

const jwtSecret = () => {
  const secret = process.env.JWT_SECRET;
  if (!secret) throw new Error("Mobile API authentication is not configured");
  return new TextEncoder().encode(secret);
};

const mobileLoginSchema = z.object({
  email: z.string().email(),
  password: z.string().min(8).max(256),
  tenantId: z.number().int().positive().optional(),
  deviceLabel: z.string().trim().min(1).max(160).optional(),
});
const mobileChangePasswordSchema = z.object({ newPassword: z.string().min(8).max(128) }).strict();
const refreshSchema = z.object({ refreshToken: z.string().min(32).max(256) });
const subscriberQuerySchema = z.object({ branchId: z.coerce.number().int().positive(), limit: z.coerce.number().int().min(1).max(100).default(100), cursor: z.coerce.number().int().min(0).default(0) });

const mobileSubscriberDeltaQuerySchema = z.object({
  branchId: z.coerce.number().int().positive(),
  cursor: z.string().min(1).max(2048).optional(),
  limit: z.coerce.number().int().min(1).max(100).default(100),
  bootstrap: z.enum(["true", "false"]).optional(),
}).strict().refine((input) => !input.cursor || input.bootstrap !== "true", {
  message: "Bootstrap and cursor cannot be combined.",
});
const mobileCycleSyncStatsQuerySchema = z.object({
  branchId: z.coerce.number().int().positive(),
  from: z.string().datetime(),
  to: z.string().datetime(),
}).refine((input) => Date.parse(input.from) < Date.parse(input.to), {
  message: "تاريخ نهاية الدورة يجب أن يأتي بعد تاريخ البداية.",
  path: ["to"],
}).refine((input) => Date.parse(input.to) - Date.parse(input.from) <= 45 * 24 * 60 * 60 * 1000, {
  message: "الفترة المحددة طويلة أكثر من اللازم.",
  path: ["to"],
});

function mobileDateKeyInTimeZone(value: Date, timeZone: string): string {
  const parts = new Intl.DateTimeFormat("en-CA", {
    timeZone, year: "numeric", month: "2-digit", day: "2-digit",
  }).formatToParts(value);
  const get = (type: string) => parts.find((part) => part.type === type)?.value ?? "00";
  return `${get("year")}-${get("month")}-${get("day")}`;
}

function nextMobileDateKey(dateKey: string): string {
  const [year, month, day] = dateKey.split("-").map(Number);
  const next = new Date(Date.UTC(year, month - 1, day + 1));
  return `${next.getUTCFullYear()}-${String(next.getUTCMonth() + 1).padStart(2, "0")}-${String(next.getUTCDate()).padStart(2, "0")}`;
}

function mobileLocalDateBoundary(dateKey: string, timeZone: string): Date {
  const [year, month, day] = dateKey.split("-").map(Number);
  const wallClock = Date.UTC(year, month - 1, day);
  const formatter = new Intl.DateTimeFormat("en-CA", {
    timeZone, year: "numeric", month: "2-digit", day: "2-digit",
    hour: "2-digit", minute: "2-digit", second: "2-digit", hourCycle: "h23",
  });
  let candidate = wallClock;
  for (let attempt = 0; attempt < 6; attempt += 1) {
    const parts = formatter.formatToParts(new Date(candidate));
    const get = (type: string) => Number(parts.find((part) => part.type === type)?.value ?? 0);
    const represented = Date.UTC(get("year"), get("month") - 1, get("day"), get("hour"), get("minute"), get("second"));
    const delta = represented - candidate;
    if (delta === 0) break;
    candidate = wallClock - delta;
  }
  return new Date(candidate);
}

/** UTC instants bounding the branch-local calendar day containing a reading. */
export function mobileReadingDayWindow(readingAt: string | Date, configuredTimeZone = "Asia/Gaza") {
  const value = readingAt instanceof Date ? readingAt : new Date(readingAt);
  if (!Number.isFinite(value.getTime())) throw new Error("Invalid mobile reading timestamp");
  let timeZone = configuredTimeZone || "Asia/Gaza";
  try {
    new Intl.DateTimeFormat("en-US", { timeZone }).format(value);
  } catch {
    timeZone = "Asia/Gaza";
  }
  const dateKey = mobileDateKeyInTimeZone(value, timeZone);
  return {
    start: mobileLocalDateBoundary(dateKey, timeZone),
    end: mobileLocalDateBoundary(nextMobileDateKey(dateKey), timeZone),
    timeZone,
  };
}
function normalizeMobileReadingValue(value: unknown): unknown {
  if (typeof value !== "string" && typeof value !== "number") return value;
  if (typeof value === "number" && (!Number.isFinite(value) || value < 0)) return value;
  const raw = String(value).trim();
  const match = /^(\d+)(?:\.(\d+))?$/.exec(raw);
  if (!match) return value;
  // The field app v1.5.0 sends fixed three-decimal strings (e.g. 125.000).
  // Strip only insignificant trailing zeroes; never round meaningful precision.
  const fraction = (match[2] ?? "").replace(/0+$/, "");
  return fraction ? match[1] + "." + fraction : match[1];
}

const mobileReadingValueSchema = z.preprocess(
  normalizeMobileReadingValue,
  z.string().regex(/^\d+(\.\d{1,2})?$/),
);

const readingSchema = z.object({
  clientOperationId: z.string().uuid(),
  branchId: z.number().int().positive(),
  subscriberId: z.number().int().positive(),
  readingValue: mobileReadingValueSchema,
  readingAt: z.string().datetime(),
  captureMethod: z.enum(["manual", "photo", "smart_meter"]).default("manual"),
  isReadingReset: z.boolean().default(false),
  fieldVerified: z.boolean().default(false),
  latitude: z.number().min(-90).max(90).optional(),
  longitude: z.number().min(-180).max(180).optional(),
  imageData: z.string().max(9_500_000).optional(),
  imageMime: z.enum(["image/jpeg", "image/png", "image/webp"]).optional(),
  notes: z.string().trim().max(1000).optional(),
}).strict();
const syncEventSchema = z.object({
  eventKey: z.string().uuid(),
  branchId: z.number().int().positive(),
  eventType: z.enum(["sync_cycle", "sync_error"]),
  status: z.enum(["success", "partial", "retryable", "needs_review", "failed"]),
  syncedCount: z.number().int().min(0).max(10_000).default(0),
  retryableCount: z.number().int().min(0).max(10_000).default(0),
  needsReviewCount: z.number().int().min(0).max(10_000).default(0),
  errorCode: z.string().trim().max(100).optional(),
  errorMessage: z.string().trim().max(1500).optional(),
  appVersion: z.string().trim().max(64).optional(),
  deviceLabel: z.string().trim().max(160).optional(),
  occurredAt: z.string().datetime().optional(),
  metadata: z.record(z.string(), z.unknown()).optional(),
});

type MobileScope = {
  userId: number;
  userName: string | null;
  tenantId: number;
  branchIds: number[];
  role: PowerRole;
  permissions: string[] | null;
  subscriptionEndsAt: string;
  mustChangePassword: boolean;
};

const toNumber = (value: number | string | null | undefined) => Number(value);
const isoNow = () => new Date().toISOString();

async function resolveMobileFieldReadingDistributionEnabled(tenantId: number, siteId: number) {
  const { data, error } = await supabaseAdmin().from("field_reading_distribution_settings")
    .select("is_enabled").eq("tenant_id", tenantId).eq("site_id", siteId).maybeSingle();
  return { enabled: data?.is_enabled === true, error };
}

export async function resolveMobileReadingCycle(tenantId: number, siteId: number, readingAt: Date | string,pinnedAdmin?:ReturnType<typeof supabaseAdmin>) {
  const at = readingAt instanceof Date ? readingAt.toISOString() : readingAt;
  const { data, error } = await (pinnedAdmin??supabaseAdmin()).rpc("powerhub_cycle_for_reading", {
    p_tenant_id: tenantId,
    p_site_id: siteId,
    p_reading_at: at,
  });
  if (error) return { cycle: null, error };
  const cycle = parseCanonicalReadingCycle(data, at);
  if (!cycle) {
    return { cycle: null, error: { message: "Canonical reading-cycle boundaries were not returned or were invalid." } };
  }
  return { cycle, error: null };
}


export function hashMobileToken(value: string) {
  return crypto.createHash("sha256").update(value).digest("hex");
}

export function hasFieldAppAccess(role: PowerRole, permissions: readonly PowerCapability[] | null | undefined) {
  return role === "technician" && can(role, "recordReadings", permissions) && can(role, "accessFieldApp", permissions);
}

function newRefreshToken() {
  return crypto.randomBytes(48).toString("base64url");
}

async function issueAccessToken(input: { userId: number; tenantId: number; sessionId: number }) {
  return new SignJWT({ tenantId: input.tenantId, sessionId: input.sessionId, tokenUse: "mobile_access" })
    .setProtectedHeader({ alg: "HS256" })
    .setSubject(String(input.userId))
    .setIssuedAt()
    .setExpirationTime(`${ACCESS_TOKEN_TTL_SECONDS}s`)
    .sign(jwtSecret());
}

function sendError(res: Response, status: number, code: string, message: string, retryable = false, details?: Record<string, unknown>) {
  return res.status(status).json({ error: { code, message, retryable, ...(details ? { details } : {}) } });
}

function sendSupabaseError(res: Response, error: { message: string } | null, message = "تعذر الوصول إلى قاعدة البيانات.") {
  if (error) console.error("[Mobile API] Supabase error:", error.message);
  return sendError(res, 503, "DATABASE_UNAVAILABLE", message, true);
}

function readBearerToken(req: Request) {
  const value = req.headers.authorization;
  return typeof value === "string" && value.startsWith("Bearer ") ? value.slice(7) : null;
}

async function syncMobileProfile(input: { id: string; email: string; name?: string | null }) {
  const admin = supabaseAdmin();
  const email = input.email.trim().toLowerCase();
  const { data, error } = await admin.from("users")
    .upsert({ auth_user_id: input.id, email, name: input.name?.trim() || email.split("@")[0], login_method: "supabase", last_signed_in: isoNow() }, { onConflict: "auth_user_id" })
    .select("id, name, account_status, must_change_password")
    .single();
  if (error || !data) throw new Error(error?.message || "Supabase user profile was not returned");
  return { id: toNumber(data.id), name: data.name as string | null, accountStatus: data.account_status as string, mustChangePassword: Boolean(data.must_change_password) };
}

async function resolveMobileScope(userId: number, tenantId: number, allowPasswordChange = false): Promise<MobileScope | null> {
  const admin = supabaseAdmin();
  const [userResult, membershipResult, tenantResult, profilesResult, policyResult] = await Promise.all([
    admin.from("users").select("id, name, account_status, must_change_password").eq("id", userId).maybeSingle(),
    admin.from("tenant_members").select("id, expires_at").eq("user_id", userId).eq("tenant_id", tenantId).eq("is_active", true).eq("membership_status", "active").or(activeTenantMembershipOrFilter()).maybeSingle(),
    admin.from("tenants").select("id, status").eq("id", tenantId).maybeSingle(),
    admin.from("staff_profiles").select("id, site_id, role, permissions, custom_role_id, suspension_started_at, suspension_ends_at").eq("user_id", userId).eq("tenant_id", tenantId).eq("is_active", true).is("archived_at", null),
    admin.from("platform_role_policies").select("role,capability,is_allowed")
      .eq("role","technician").eq("is_allowed",false),
  ]);
  if (userResult.error || membershipResult.error || tenantResult.error ||
      profilesResult.error || policyResult.error) throw new Error("Supabase mobile scope lookup failed");
  const user = userResult.data;
  if (!user || user.account_status !== "active" || (!allowPasswordChange && user.must_change_password) || !isTenantMembershipUnexpired(membershipResult.data) || tenantResult.data?.status !== "active") return null;

  const profiles = profilesResult.data ?? [];
  const ids=profiles.map(profile=>Number(profile.id)).filter(id=>Number.isSafeInteger(id) && id>0);
  const customIds=profiles.map(profile=>Number(profile.custom_role_id)).filter(id=>Number.isSafeInteger(id) && id>0);
  const [overridesResult,customRolesResult] = await Promise.all([
    ids.length
      ? admin.from("staff_profile_capability_overrides").select("profile_id,capability,is_allowed")
        .eq("tenant_id",tenantId).in("profile_id",ids)
      : Promise.resolve({data:[],error:null}),
    customIds.length
      ? admin.from("custom_permission_roles").select("id,permissions,is_active")
        .eq("tenant_id",tenantId).in("id",customIds).eq("is_active",true)
      : Promise.resolve({data:[],error:null}),
  ]);
  if(overridesResult.error || customRolesResult.error) throw new Error("Supabase mobile permission lookup failed");
  const deniedPolicy=new Set((policyResult.data??[])
    .filter(x=>x.is_allowed===false).map(x=>String(x.capability)));
  const effectiveRights=(profile: (typeof profiles)[number]): PowerCapability[] => {
    const role=profile.role as PowerRole;
    const explicit=profile.permissions!==null && profile.permissions!==undefined;
    let rights:PowerCapability[]=explicit
      ? (Array.isArray(profile.permissions)?profile.permissions:[])
      : defaultCapabilitiesForRole(role);
    if(!explicit && profile.custom_role_id){
      const custom=(customRolesResult.data??[]).find(x=>Number(x.id)===Number(profile.custom_role_id));
      rights=Array.isArray(custom?.permissions)?custom.permissions:[];
    }
    rights=applyStaffCapabilityOverrides(rights,(overridesResult.data??[])
      .filter(x=>Number(x.profile_id)===Number(profile.id)));
    return rights.filter(right=>!deniedPolicy.has(right));
  };
  const now = new Date();
  const permitted = profiles.filter((profile) => {
    const suspendedAt = profile.suspension_started_at ? new Date(profile.suspension_started_at) : null;
    const suspensionEndsAt = profile.suspension_ends_at ? new Date(profile.suspension_ends_at) : null;
    const suspended = Boolean(suspendedAt && suspendedAt <= now && (!suspensionEndsAt || suspensionEndsAt >= now));
    return !suspended && hasFieldAppAccess(profile.role as PowerRole, effectiveRights(profile));
  });
  if (!permitted.length) return null;

  const allBranches = permitted.some((profile) => profile.site_id === null);
  const { data: activeSites, error: sitesError } = await admin.from("sites").select("id").eq("tenant_id", tenantId).eq("status", "active");
  if (sitesError) throw new Error(`Supabase active site lookup failed: ${sitesError.message}`);
  // A site-scoped staff profile is not sufficient by itself: disabled or
  // removed sites must never remain reachable through an otherwise valid
  // mobile session. Intersect every profile assignment with this tenant's
  // currently active sites, just as the all-branches path already does.
  const activeSiteIds = new Set((activeSites ?? []).map((site) => toNumber(site.id)));
  const branchIds = allBranches
    ? Array.from(activeSiteIds)
    : Array.from(new Set(
        permitted.flatMap((profile) => profile.site_id ? [toNumber(profile.site_id)] : [])
          .filter((siteId) => activeSiteIds.has(siteId)),
      ));
  if (!branchIds.length) return null;
  const { data: subscription, error: subscriptionError } = await admin.from("tenant_subscriptions")
    .select("status, ends_at")
    .eq("tenant_id", tenantId)
    .order("created_at", { ascending: false })
    .limit(1)
    .maybeSingle();
  if (subscriptionError) throw new Error(`Supabase subscription lookup failed: ${subscriptionError.message}`);
  const subscriptionEndsAt = subscription?.ends_at as string | null;
  const subscriptionActive = Boolean(subscription && ["trial", "active"].includes(String(subscription.status)) && (!subscriptionEndsAt || new Date(subscriptionEndsAt).getTime() > Date.now()));
  if (!subscriptionActive || !subscriptionEndsAt) return null;
  const selected = permitted[0];
  return { userId, userName: user.name as string | null, tenantId, branchIds, role: selected.role as PowerRole, permissions: effectiveRights(selected), subscriptionEndsAt, mustChangePassword: Boolean(user.must_change_password) };
}

async function authenticateMobile(req: Request, allowPasswordChange = false): Promise<{ scope: MobileScope; sessionId: number } | null> {
  const token = readBearerToken(req);
  if (!token) return null;
  try {
    const { payload } = await jwtVerify(token, jwtSecret(), { algorithms: ["HS256"] });
    if (payload.tokenUse !== "mobile_access" || !payload.sub || typeof payload.sessionId !== "number" || typeof payload.tenantId !== "number") return null;
    const userId = Number(payload.sub);
    if (![userId, payload.tenantId, payload.sessionId].every(id => Number.isSafeInteger(id) && id > 0)) return null;
    const scope = await resolveMobileScope(userId, payload.tenantId, allowPasswordChange);
    if (!scope) return null;

    // One conditional UPDATE both records activity and re-validates session state.
    // PostgreSQL serializes this row update with stale-session reclamation. If a
    // competing login revoked the row first, this UPDATE returns no row and the
    // old device is rejected; if this touch wins first, the stale predicate no
    // longer matches and the current device keeps its claim.
    const touchedAt = isoNow();
    const { data: activeSession, error: touchError } = await supabaseAdmin()
      .from("mobile_api_sessions")
      .update({ last_used_at: touchedAt })
      .eq("id", payload.sessionId)
      .eq("user_id", userId)
      .eq("tenant_id", payload.tenantId)
      .is("revoked_at", null)
      .gt("expires_at", touchedAt)
      .select("id")
      .maybeSingle();
    if (touchError || !activeSession || String(activeSession.id) !== String(payload.sessionId)) return null;
    return { scope, sessionId: payload.sessionId };
  } catch {
    return null;
  }
}

async function availableTenantsForUser(userId: number) {
  const admin = supabaseAdmin();
  const { data: memberships, error } = await admin.from("tenant_members").select("tenant_id, expires_at, tenants!inner(id, name, status)")
    .eq("user_id", userId).eq("is_active", true).eq("membership_status", "active").eq("tenants.status", "active").or(activeTenantMembershipOrFilter());
  if (error) throw new Error(error.message);
  return (memberships ?? []).filter((membership: any) => isTenantMembershipUnexpired(membership))
    .map((membership: any) => ({ id: toNumber(membership.tenants.id), name: membership.tenants.name as string }));
}

async function createSession(scope: MobileScope, deviceLabel?: string) {
  const refreshToken = newRefreshToken();
  const expiresAt = new Date(Date.now() + REFRESH_TOKEN_TTL_DAYS * 24 * 60 * 60 * 1000).toISOString();
  const { data, error } = await supabaseAdmin().rpc("powerhub_mobile_create_single_device_session", {
    p_user_id: scope.userId,
    p_tenant_id: scope.tenantId,
    p_refresh_token_hash: hashMobileToken(refreshToken),
    p_device_label: deviceLabel?.trim() || "Android Field Reader",
    p_expires_at: expiresAt,
    p_now: isoNow(),
  });
  if (error) throw new Error(error.message || "تعذر إنشاء جلسة التطبيق الميداني.");
  const session = Array.isArray(data) ? data[0] : data;
  if (!session || session.session_status !== "created" || session.session_id == null) {
    return null;
  }
  const sessionId = toNumber(session.session_id);
  return {
    accessToken: await issueAccessToken({ userId: scope.userId, tenantId: scope.tenantId, sessionId }),
    refreshToken,
    expiresIn: ACCESS_TOKEN_TTL_SECONDS,
    sessionId,
  };
}

function mobileUserPayload(scope: MobileScope) {
  return { id: scope.userId, name: scope.userName, role: scope.role, tenantId: scope.tenantId, branchIds: scope.branchIds, subscriptionEndsAt: scope.subscriptionEndsAt, mustChangePassword: scope.mustChangePassword };
}

async function writeAudit(input: { tenantId: number; branchId: number; userId: number; role: string; entityType: string; entityId: string; action: string; afterData: Record<string, unknown> }) {
  const { error } = await supabaseAdmin().from("audit_logs").insert({
    tenant_id: input.tenantId,
    site_id: input.branchId,
    user_id: input.userId,
    actor_tenant_role: input.role,
    entity_type: input.entityType,
    entity_id: input.entityId,
    action: input.action,
    after_data: input.afterData,
  });
  if (error) throw new Error(`Supabase audit write failed: ${error.message}`);
}

export function registerMobileApi(app: Express) {
  app.post("/api/mobile/v1/auth/login", async (req, res) => {
    const parsed = mobileLoginSchema.safeParse(req.body);
    const ip = getClientIp(req);
    const limiterUnavailable = () => {
      res.setHeader("Retry-After", "30");
      return sendError(res, 503, "RATE_LIMIT_UNAVAILABLE", "تعذر التحقق من محاولات الدخول مؤقتًا. حاول لاحقًا.", true);
    };
    const loginIpAllowed = await consumeHttpRateLimit({
      req,
      scope: "mobile-login-ip",
      windowSeconds: 600,
      maxAttempts: 20,
    }).catch(() => null);
    if (loginIpAllowed === null) return limiterUnavailable();
    if (!loginIpAllowed) {
      res.setHeader("Retry-After", "600");
      return sendError(res, 429, "RATE_LIMITED", "تم تجاوز عدد محاولات تسجيل الدخول المسموح بها. حاول لاحقاً.", true);
    }
    if (!parsed.success) return sendError(res, 400, "INVALID_LOGIN_INPUT", "بيانات الدخول غير صالحة.");
    const emailKeyAllowed = await consumeHttpRateLimit({
      req,
      scope: "mobile-login-email-ip",
      keyMaterial: `${parsed.data.email.trim().toLowerCase()}|${ip}`,
      windowSeconds: 900,
      maxAttempts: 8,
    }).catch(() => null);
    if (emailKeyAllowed === null) return limiterUnavailable();
    if (!emailKeyAllowed) {
      res.setHeader("Retry-After", "900");
      return sendError(res, 429, "RATE_LIMITED", "تم تجاوز عدد محاولات تسجيل الدخول لهذا الحساب. حاول لاحقاً.", true);
    }
    if (!parsed.success) return sendError(res, 400, "INVALID_LOGIN_INPUT", "بيانات الدخول غير صالحة.");
    let authConfig: ReturnType<typeof resolveSupabaseAuthProjectConfig>;
    try {
      authConfig = resolveSupabaseAuthProjectConfig(process.env, { requireBrowserUrl: true });
    } catch {
      return sendError(res, 503, "AUTH_NOT_CONFIGURED", "مصادقة الموبايل غير مهيأة.");
    }
    const supabase = createClient(authConfig.url, authConfig.publishableKey, { auth: { persistSession: false, autoRefreshToken: false } });
    const { data, error } = await supabase.auth.signInWithPassword({ email: parsed.data.email.trim().toLowerCase(), password: parsed.data.password });
    if (error || !data.user?.email) return sendError(res, 401, "INVALID_CREDENTIALS", "بيانات الدخول غير صحيحة.");
    try {
      const user = await syncMobileProfile({ id: data.user.id, email: data.user.email, name: (data.user.user_metadata?.name as string | undefined) ?? null });
      const memberships = await availableTenantsForUser(user.id);
      const tenantId = parsed.data.tenantId ?? (memberships.length === 1 ? memberships[0].id : undefined);
      if (!tenantId) return res.status(409).json({ error: { code: "TENANT_SELECTION_REQUIRED", message: "اختر مساحة الشركة قبل المتابعة.", retryable: false }, tenants: memberships });
      const scope = await resolveMobileScope(user.id, tenantId, true);
      if (!scope) return sendError(res, 403, "MOBILE_ACCESS_DENIED", "لا يملك هذا الحساب صلاحية الدخول للتطبيق الميداني.");
      const session = await createSession(scope, parsed.data.deviceLabel);
      if (!session) {
        return sendError(
          res,
          409,
          "MOBILE_SESSION_ALREADY_ACTIVE",
          "هذا الحساب لديه جلسة ميدانية نشطة بالفعل. سجّل الخروج من الجهاز الذي يستخدم الحساب أولاً، ثم أعد المحاولة.",
        );
      }
      return res.json({ ...session, user: mobileUserPayload(scope) });
    } catch (profileError) {
      return sendSupabaseError(res, profileError instanceof Error ? profileError : null, "تعذر تهيئة حساب الموبايل.");
    }
  });

  app.post("/api/mobile/v1/auth/change-password", rateLimit({
    windowMs: 900000,
    limit: 60,
    standardHeaders: "draft-8",
    legacyHeaders: false,
    message: { error: { code: "RATE_LIMITED", message: "تم تجاوز محاولات تغيير كلمة المرور من هذا الاتصال. حاول لاحقاً.", retryable: true } },
  }), async (req, res, next) => {
    const ipAllowed = await consumeHttpRateLimit({
      req, scope: "mobile-change-password-ip", windowSeconds: 900, maxAttempts: 30,
    });
    if (!ipAllowed) {
      res.setHeader("Retry-After", "900");
      return sendError(res, 429, "RATE_LIMITED", "تم تجاوز محاولات تغيير كلمة المرور من هذا الاتصال. حاول لاحقاً.", true);
    }
    return next();
  }, async (req, res) => {
    const parsed = mobileChangePasswordSchema.safeParse(req.body);
    if (!parsed.success) return sendError(res, 400, "INVALID_PASSWORD_INPUT", "كلمة المرور الجديدة غير صالحة.");
    const context = await authenticateMobile(req, true);
    if (!context) return sendError(res, 401, "UNAUTHORIZED", "جلسة الموبايل غير صالحة.");
    const changePasswordAllowed = await consumeHttpRateLimit({
      req, scope: "mobile-change-password-session",
      keyMaterial: `${context.scope.tenantId}:${context.scope.userId}:${context.sessionId}`,
      windowSeconds: 900, maxAttempts: 5,
    });
    if (!changePasswordAllowed) {
      res.setHeader("Retry-After", "900");
      return sendError(res, 429, "RATE_LIMITED", "تم تجاوز محاولات تغيير كلمة المرور. حاول لاحقاً.", true);
    }
    if (!context.scope.mustChangePassword) return sendError(res, 409, "PASSWORD_CHANGE_NOT_REQUIRED", "لا توجد كلمة مرور مؤقتة معلقة.");
    const admin = supabaseAdmin();
    const { data: user, error: userError } = await admin.from("users").select("auth_user_id").eq("id", context.scope.userId).maybeSingle();
    if (userError) return sendSupabaseError(res, userError);
    if (!user?.auth_user_id) return sendError(res, 409, "AUTH_PROFILE_MISSING", "تعذر ربط حساب الموبايل بحساب المصادقة.");
    const { error: authError } = await admin.auth.admin.updateUserById(user.auth_user_id, { password: parsed.data.newPassword });
    if (authError) return sendError(res, 400, "PASSWORD_CHANGE_FAILED", "تعذر تغيير كلمة المرور.");
    const { error: profileError } = await admin.from("users").update({ must_change_password: false, temporary_password_issued_at: null, updated_at: isoNow() }).eq("id", context.scope.userId);
    if (profileError) return sendSupabaseError(res, profileError, "تم تغيير كلمة المرور لكن تعذر تحديث حالة الحساب.");
    // authenticateMobile already performed the scoped active-session touch.
    // Do not refresh a possibly revoked session after the external Auth call.
    return res.json({ success: true });
  });

  app.post("/api/mobile/v1/auth/refresh", async (req, res) => {
    const allowed = await consumeHttpRateLimit({ req, scope: "mobile-refresh-ip", windowSeconds: 300, maxAttempts: 30 });
    if (!allowed) {
      res.setHeader("Retry-After", "300");
      return sendError(res, 429, "RATE_LIMITED", "تم تجاوز عدد محاولات تجديد الجلسة. حاول لاحقاً.", true);
    }
    const parsed = refreshSchema.safeParse(req.body);
    if (!parsed.success) return sendError(res, 400, "INVALID_REFRESH_TOKEN", "رمز التجديد غير صالح.");
    try {
      const refreshToken = newRefreshToken();
      const { data: rows, error } = await supabaseAdmin().rpc("powerhub_mobile_rotate_refresh_session", {
        p_old_refresh_token_hash: hashMobileToken(parsed.data.refreshToken),
        p_new_refresh_token_hash: hashMobileToken(refreshToken),
        p_now: isoNow(),
      });
      if (error) return sendSupabaseError(res, error);
      const session = Array.isArray(rows) ? rows[0] : rows;
      if (!session) return sendError(res, 401, "REFRESH_TOKEN_EXPIRED", "انتهت جلسة الموبايل. سجّل الدخول مجدداً.");
      const scope = await resolveMobileScope(toNumber(session.user_id), toNumber(session.tenant_id));
      if (!scope) return sendError(res, 403, "MOBILE_ACCESS_DENIED", "لا يمكن متابعة جلسة هذا الحساب.");
      return res.json({ accessToken: await issueAccessToken({ userId: scope.userId, tenantId: scope.tenantId, sessionId: toNumber(session.id) }), refreshToken, expiresIn: ACCESS_TOKEN_TTL_SECONDS, user: mobileUserPayload(scope) });
    } catch (scopeError) {
      return sendSupabaseError(res, scopeError instanceof Error ? scopeError : null);
    }
  });

  app.post("/api/mobile/v1/auth/logout", rateLimit({
    windowMs: 60000,
    limit: 120,
    standardHeaders: "draft-8",
    legacyHeaders: false,
    message: { error: { code: "RATE_LIMITED", message: "تم تجاوز محاولات تسجيل الخروج من هذا الاتصال. حاول لاحقاً.", retryable: true } },
  }), async (req, res, next) => {
    const ipAllowed = await consumeHttpRateLimit({
      req, scope: "mobile-logout-ip", windowSeconds: 60, maxAttempts: 60,
    });
    if (!ipAllowed) {
      res.setHeader("Retry-After", "60");
      return sendError(res, 429, "RATE_LIMITED", "تم تجاوز محاولات تسجيل الخروج من هذا الاتصال. حاول لاحقاً.", true);
    }
    return next();
  }, async (req, res) => {
    const context = await authenticateMobile(req);
    if (!context) return sendError(res, 401, "UNAUTHORIZED", "جلسة الموبايل غير صالحة.");
    const logoutAllowed = await consumeHttpRateLimit({
      req, scope: "mobile-logout-session",
      keyMaterial: `${context.scope.tenantId}:${context.scope.userId}:${context.sessionId}`,
      windowSeconds: 60, maxAttempts: 10,
    });
    if (!logoutAllowed) {
      res.setHeader("Retry-After", "60");
      return sendError(res, 429, "RATE_LIMITED", "تم تجاوز محاولات تسجيل الخروج. حاول لاحقاً.", true);
    }
    const revokedAt = isoNow();
    const { error } = await supabaseAdmin().from("mobile_api_sessions")
      .update({ revoked_at: revokedAt })
      .eq("id", context.sessionId)
      .eq("user_id", context.scope.userId)
      .eq("tenant_id", context.scope.tenantId)
      .is("revoked_at", null);
    if (error) return sendSupabaseError(res, error);
    return res.status(204).send();
  });

  app.get("/api/mobile/v1/auth/me", rateLimit({
    windowMs: 60000,
    limit: 480,
    standardHeaders: "draft-8",
    legacyHeaders: false,
    message: { error: { code: "RATE_LIMITED", message: "تم تجاوز عدد طلبات الجلسة من هذا الاتصال. حاول لاحقاً.", retryable: true } },
  }), async (req, res, next) => {
    const ipAllowed = await consumeHttpRateLimit({
      req, scope: "mobile-me-ip", windowSeconds: 60, maxAttempts: 240,
    });
    if (!ipAllowed) {
      res.setHeader("Retry-After", "60");
      return sendError(res, 429, "RATE_LIMITED", "تم تجاوز عدد طلبات الجلسة من هذا الاتصال. حاول لاحقاً.", true);
    }
    return next();
  }, async (req, res) => {
    const context = await authenticateMobile(req);
    if (!context) return sendError(res, 401, "UNAUTHORIZED", "جلسة الموبايل غير صالحة أو منتهية.");
    const meAllowed = await consumeHttpRateLimit({
      req, scope: "mobile-me-session",
      keyMaterial: `${context.scope.tenantId}:${context.scope.userId}:${context.sessionId}`,
      windowSeconds: 60, maxAttempts: 120,
    });
    if (!meAllowed) {
      res.setHeader("Retry-After", "60");
      return sendError(res, 429, "RATE_LIMITED", "تم تجاوز عدد طلبات الجلسة. حاول لاحقاً.", true);
    }
    return res.json({ user: mobileUserPayload(context.scope) });
  });

  app.get("/api/mobile/v1/reading-cycle", rateLimit({
    windowMs: 60000,
    limit: 240,
    standardHeaders: "draft-8",
    legacyHeaders: false,
    message: { error: { code: "RATE_LIMITED", message: "تم تجاوز عدد طلبات دورة القراءة من هذا الاتصال. حاول لاحقاً.", retryable: true } },
  }), async (req, res, next) => {
    const ipAllowed = await consumeHttpRateLimit({
      req, scope: "mobile-reading-cycle-ip", windowSeconds: 60, maxAttempts: 120,
    });
    if (!ipAllowed) {
      res.setHeader("Retry-After", "60");
      return sendError(res, 429, "RATE_LIMITED", "تم تجاوز عدد طلبات دورة القراءة من هذا الاتصال. حاول لاحقاً.", true);
    }
    return next();
  }, async (req, res) => {
    const context = await authenticateMobile(req);
    if (!context) return sendError(res, 401, "UNAUTHORIZED", "جلسة الموبايل غير صالحة أو منتهية.");
    const cycleAllowed = await consumeHttpRateLimit({
      req, scope: "mobile-reading-cycle-session",
      keyMaterial: `${context.scope.tenantId}:${context.scope.userId}:${context.sessionId}`,
      windowSeconds: 60, maxAttempts: 60,
    });
    if (!cycleAllowed) {
      res.setHeader("Retry-After", "60");
      return sendError(res, 429, "RATE_LIMITED", "تم تجاوز عدد طلبات دورة القراءة. حاول لاحقاً.", true);
    }

    const branchId = Number(req.query.branchId);
    if (!Number.isInteger(branchId) || branchId <= 0) return sendError(res, 400, "INVALID_BRANCH", "الفرع المحدد غير صالح.");
    if (!context.scope.branchIds.includes(branchId)) return sendError(res, 403, "BRANCH_ACCESS_DENIED", "لا تملك صلاحية الوصول إلى هذا الفرع.");

    const { data, error } = await supabaseAdmin().rpc("powerhub_get_reading_cycle", {
      p_tenant_id: context.scope.tenantId,
      p_site_id: branchId,
    });
    if (error) return sendSupabaseError(res, error, "تعذر تحميل دورة القراءات من PowerHub.");

    const currentCycleResult = await resolveMobileReadingCycle(context.scope.tenantId, branchId, isoNow());
    if (currentCycleResult.error || !currentCycleResult.cycle) {
      return sendSupabaseError(res, currentCycleResult.error, "تعذر تحديد حدود دورة القراءات الحالية.");
    }

    const row = Array.isArray(data) ? data[0] : data;
    return res.json({
      cycle: {
        cycleType: row?.cycle_type ?? "MONTHLY",
        weeklyStartDay: Number(row?.weekly_start_day ?? 7),
        monthlyStartDay: Number(row?.monthly_start_day ?? 1),
        timezone: row?.timezone ?? "Asia/Gaza",
      },
      currentCycle: currentCycleResult.cycle,
    });
  });

  app.get("/api/mobile/v1/reading-cycle-sync-stats", rateLimit({
    windowMs: 60000,
    limit: 60,
    standardHeaders: "draft-8",
    legacyHeaders: false,
    message: { error: { code: "RATE_LIMITED", message: "تم تجاوز عدد طلبات إحصاءات الدورة من هذا الاتصال. حاول لاحقاً.", retryable: true } },
  }), async (req, res, next) => {
    const ipAllowed = await consumeHttpRateLimit({
      req, scope: "mobile-cycle-stats-ip", windowSeconds: 60, maxAttempts: 30,
    });
    if (!ipAllowed) {
      res.setHeader("Retry-After", "60");
      return sendError(res, 429, "RATE_LIMITED", "تم تجاوز عدد طلبات إحصاءات الدورة من هذا الاتصال. حاول لاحقاً.", true);
    }
    return next();
  }, async (req, res) => {
    const context = await authenticateMobile(req);
    if (!context) return sendError(res, 401, "UNAUTHORIZED", "جلسة الموبايل غير صالحة أو منتهية.");
    const cycleStatsAllowed = await consumeHttpRateLimit({
      req, scope: "mobile-cycle-stats-session",
      keyMaterial: `${context.scope.tenantId}:${context.scope.userId}:${context.sessionId}`,
      windowSeconds: 60, maxAttempts: 12,
    });
    if (!cycleStatsAllowed) {
      res.setHeader("Retry-After", "60");
      return sendError(res, 429, "RATE_LIMITED", "تم تجاوز عدد طلبات إحصاءات الدورة. حاول لاحقاً.", true);
    }
    const parsed = mobileCycleSyncStatsQuerySchema.safeParse(req.query);
    if (!parsed.success) {
      return sendError(res, 400, "INVALID_CYCLE_SYNC_STATS_QUERY", "بيانات الفترة المحددة غير صالحة.");
    }
    const { branchId, from, to } = parsed.data;
    if (!context.scope.branchIds.includes(branchId)) {
      return sendError(res, 403, "BRANCH_ACCESS_DENIED", "لا تملك صلاحية الوصول إلى هذا الفرع.");
    }

    // Count distinct persisted field readings, not aggregate sync events:
    // a retried sync can emit another event for the same client operation.
    // The mobile API writes one audit row per accepted reading with the actual
    // readingAt in after_data, allowing offline readings to count in their cycle.
    const admin = supabaseAdmin();
    let offset = 0;
    const pageSize = 500;
    const readingIds = new Set<string>();
    while (true) {
      const { data: auditRows, error } = await admin.from("audit_logs")
        .select("entity_id, after_data")
        .eq("tenant_id", context.scope.tenantId)
        .eq("site_id", branchId)
        .eq("entity_type", "meter_reading")
        .eq("action", "mobile_create")
        .gte("after_data->>readingAt", from)
        .lt("after_data->>readingAt", to)
        .order("id", { ascending: true })
        .range(offset, offset + pageSize - 1);
      if (error) return sendSupabaseError(res, error, "تعذر تحميل إحصاءات مزامنة الدورة.");
      for (const row of auditRows ?? []) {
        if (typeof row.entity_id === "string" || typeof row.entity_id === "number") {
          readingIds.add(String(row.entity_id));
        }
      }
      if ((auditRows ?? []).length < pageSize) break;
      offset += pageSize;
    }

    return res.json({ branchId, from, to, syncedReadingCount: readingIds.size });
  });

  // E51: stable per-session scoped bootstrap/delta; v1 offset endpoint remains
  // available to older Android installs. A missing or stale cursor is NEVER
  // interpreted as an offset or as authority to switch tenant or branch.
  app.get("/api/mobile/v1/subscribers/delta", rateLimit({
    windowMs: 60_000, limit: 240,
    standardHeaders: "draft-8", legacyHeaders: false,
  }), async (req, res, next) => {
    const allowed = await consumeHttpRateLimit({
      req, scope: "mobile-delta-ip", windowSeconds: 60, maxAttempts: 120,
    });
    if (!allowed) {
      res.setHeader("Retry-After", "60");
      return sendError(res, 429, "RATE_LIMITED", "طلبات تحديث المشتركين متكررة للغاية.", true);
    }
    return next();
  }, async (req, res) => {
    const context = await authenticateMobile(req);
    if (!context) return sendError(res, 401, "UNAUTHORIZED", "جلسة الموبايل غير صالحة أو منتهية.");
    const allowed = await consumeHttpRateLimit({
      req, scope: "mobile-delta-session",
      keyMaterial: `${context.scope.tenantId}:${context.scope.userId}:${context.sessionId}`,
      windowSeconds: 60, maxAttempts: 60,
    });
    if (!allowed) return sendError(res, 429, "RATE_LIMITED", "تم تجاوز حد المزامنة.", true);
    const parsed = mobileSubscriberDeltaQuerySchema.safeParse(req.query);
    if (!parsed.success) return sendError(res, 400, "INVALID_DELTA_QUERY", "طلب Delta غير صالح.");
    const { branchId, limit } = parsed.data;
    if (!context.scope.branchIds.includes(branchId)) {
      return sendError(res, 403, "BRANCH_ACCESS_DENIED", "الفرع خارج صلاحيات الحساب.");
    }
    try {
      const [scope,cycleResult]=await Promise.all([
        loadMobileDeltaScope(context.scope.tenantId,context.scope.userId,branchId),
        resolveMobileReadingCycle(context.scope.tenantId,branchId,isoNow()),
      ]);
      if(cycleResult.error || !cycleResult.cycle) {
        return sendSupabaseError(res,cycleResult.error,"تعذر تحديد الدورة الحالية للمزامنة.");
      }
      // Cycle rollover can change the per-subscriber read/completed flags
      // without touching a subscriber or reading row. It is a scope change:
      // require a safe full bootstrap once per cycle rather than stale flags.
      const binding = {
        tenantId:context.scope.tenantId,userId:context.scope.userId,
        branchId,sessionId:context.sessionId,
        scopeVersion:mobileDeltaScopeVersion({
          access:scope.scopeVersion,cycleKey:cycleResult.cycle.key,
          start:cycleResult.cycle.startAt,end:cycleResult.cycle.endAt,
        }),
      };
      let cursor: MobileDeltaCursor;
      let retainedFloor: number;
      if (parsed.data.cursor) {
        cursor = decodeMobileDeltaCursor(parsed.data.cursor,binding);
        const fence = await mobileDeltaFence(binding.tenantId,branchId);
        retainedFloor=fence.retainedFloor;
        if (cursor.mode==="bootstrap" && cursor.highwater<retainedFloor ||
            cursor.mode==="delta" && cursor.after<retainedFloor) {
          return res.status(409).json({
            requiresBootstrap:true,error:{code:"CURSOR_EXPIRED",
              message:"تجاوز المؤشر حدود سجل التغييرات المحتفظ به.",retryable:false},
          });
        }
        if (cursor.mode==="delta" && cursor.after===cursor.highwater) {
          cursor = {...cursor,highwater:fence.highwater,issuedAt:Date.now()};
        }
      } else if (parsed.data.bootstrap === "true") {
        const fence=await mobileDeltaFence(binding.tenantId,branchId);
        retainedFloor=fence.retainedFloor;
        cursor={v:1,mode:"bootstrap",...binding,
          highwater:fence.highwater,after:0,ceiling:fence.ceiling,issuedAt:Date.now()};
      } else {
        return res.status(409).json({
          requiresBootstrap:true,error:{code:"BOOTSTRAP_REQUIRED",
            message:"يجب تهيئة بيانات هذا الفرع لأول مرة.",retryable:false},
        });
      }
      let ids: number[];
      let hasMore: boolean;
      let nextAfter: number;
      if (cursor.mode==="bootstrap") {
        const page=await mobileBootstrapIds({
          tenantId:binding.tenantId,branchId,userId:binding.userId,
          distributed:scope.distributionEnabled,after:cursor.after,
          ceiling:cursor.ceiling,limit,
        });
        ids=page.ids;
        hasMore=page.hasMore;
        nextAfter=ids.at(-1)??cursor.after;
      } else {
        const page=await mobileDeltaEvents({
          tenantId:binding.tenantId,branchId,userId:binding.userId,
          distributed:scope.distributionEnabled,after:cursor.after,
          highwater:cursor.highwater,limit,
        });
        ids=[...new Set(page.events.map(e=>e.id))];
        hasMore=page.hasMore;
        nextAfter=page.events.at(-1)?.sequence??cursor.after;
        if(!hasMore)nextAfter=cursor.highwater;
      }
      const upserts=await mobileDeltaProject({
        tenantId:binding.tenantId,branchId,userId:binding.userId,
        distributed:scope.distributionEnabled,ids,
        cycleStart:cycleResult.cycle.startAt,cycleEnd:cycleResult.cycle.endAt,
      });
      const projectedIds=new Set(upserts.map(x=>x.id));
      const deletes=ids.filter(id=>!projectedIds.has(id));
      // A scope may be revoked while a page is being prepared. Recheck after
      // projection and never emit the page under a changed entitlement.
      const [refreshed,refreshedCycle]=await Promise.all([
        loadMobileDeltaScope(binding.tenantId,binding.userId,branchId),
        resolveMobileReadingCycle(binding.tenantId,branchId,isoNow()),
      ]);
      if(refreshedCycle.error || !refreshedCycle.cycle) {
        return sendSupabaseError(res,refreshedCycle.error,"تعذر إعادة التحقق من الدورة الحالية.");
      }
      const finalVersion=mobileDeltaScopeVersion({
        access:refreshed.scopeVersion,cycleKey:refreshedCycle.cycle.key,
        start:refreshedCycle.cycle.startAt,end:refreshedCycle.cycle.endAt,
      });
      if(finalVersion!==binding.scopeVersion) {
        return res.status(409).json({
          requiresBootstrap:true,error:{code:"CURSOR_SCOPE_CHANGED",
            message:"تغيرت صلاحيات الحساب؛ يلزم إعادة تهيئة الفرع.",retryable:false},
        });
      }
      const next=nextMobileDeltaCursor(cursor,nextAfter,hasMore);
      return res.json({
        tenantId:binding.tenantId,userId:binding.userId,branchId,
        mode:cursor.mode,scopeVersion:binding.scopeVersion,
        currentCycle:cycleResult.cycle,
        upserts,deletes,nextCursor:encodeMobileDeltaCursor(next),
        hasMore,requiresBootstrap:false,serverTime:isoNow(),
        transferredCount:upserts.length+deletes.length,
      });
    } catch (error) {
      if(error instanceof MobileCursorError) {
        return res.status(error.code==="CURSOR_INVALID"?400:409).json({
          requiresBootstrap:true,error:{code:error.code,
            message:"مؤشر المزامنة لم يعد صالحاً لهذا الحساب أو الفرع.",retryable:false},
        });
      }
      return sendSupabaseError(res,
        error instanceof Error?error:null,"تعذر تنفيذ Delta؛ بقي المؤشر المحلي دون تغيير.");
    }
  });

  app.get("/api/mobile/v1/subscribers", rateLimit({
    windowMs: 60000,
    limit: 240,
    standardHeaders: "draft-8",
    legacyHeaders: false,
    message: { error: { code: "RATE_LIMITED", message: "تم تجاوز عدد طلبات المشتركين من هذا الاتصال. حاول لاحقاً.", retryable: true } },
  }), async (req, res, next) => {
    const ipAllowed = await consumeHttpRateLimit({
      req, scope: "mobile-subscribers-ip", windowSeconds: 60, maxAttempts: 120,
    });
    if (!ipAllowed) {
      res.setHeader("Retry-After", "60");
      return sendError(res, 429, "RATE_LIMITED", "تم تجاوز عدد طلبات المشتركين من هذا الاتصال. حاول لاحقاً.", true);
    }
    return next();
  }, async (req, res) => {
    const context = await authenticateMobile(req);
    if (!context) return sendError(res, 401, "UNAUTHORIZED", "جلسة الموبايل غير صالحة أو منتهية.");
    const subscribersAllowed = await consumeHttpRateLimit({
      req, scope: "mobile-subscribers-session",
      keyMaterial: `${context.scope.tenantId}:${context.scope.userId}:${context.sessionId}`,
      windowSeconds: 60, maxAttempts: 30,
    });
    if (!subscribersAllowed) {
      res.setHeader("Retry-After", "60");
      return sendError(res, 429, "RATE_LIMITED", "تم تجاوز عدد طلبات المشتركين. حاول لاحقاً.", true);
    }
    const parsed = subscriberQuerySchema.safeParse(req.query);
    if (!parsed.success) return sendError(res, 400, "INVALID_QUERY", "بيانات طلب المشتركين غير صالحة.");
    if (!context.scope.branchIds.includes(parsed.data.branchId)) return sendError(res, 403, "BRANCH_ACCESS_DENIED", "لا تملك صلاحية الوصول إلى هذا الفرع.");
    const admin = supabaseAdmin();
    const distribution = await resolveMobileFieldReadingDistributionEnabled(context.scope.tenantId, parsed.data.branchId);
    if (distribution.error) return sendSupabaseError(res, distribution.error, "تعذر التحقق من توزيع المشتركين على مدخلي القراءة.");
    let subscribersQuery = admin.from("subscribers").select("id, subscriber_no, full_name, phone, address, site_id")
      .eq("tenant_id", context.scope.tenantId).eq("site_id", parsed.data.branchId).eq("service_status", "active");
    if (distribution.enabled) subscribersQuery = subscribersQuery.eq("assigned_reader_user_id", context.scope.userId);
    const { data: rows, error } = await subscribersQuery.order("id", { ascending: true }).range(parsed.data.cursor, parsed.data.cursor + parsed.data.limit - 1);
    if (error) return sendSupabaseError(res, error);

    const currentCycleResult = await resolveMobileReadingCycle(context.scope.tenantId, parsed.data.branchId, isoNow());
    if (currentCycleResult.error || !currentCycleResult.cycle) {
      return sendSupabaseError(res, currentCycleResult.error, "تعذر تحديد حدود دورة القراءات الحالية.");
    }

    const cycleReadingsBySubscriber = new Map<number, {
      readingId: number;
      readingValue: string;
      readingAt: string;
      status: string;
    }>();
    const subscriberIds = (rows ?? []).map((row) => toNumber(row.id));
    if (subscriberIds.length > 0) {
      const { data: cycleReadings, error: cycleReadingsError } = await admin.from("meter_readings")
        .select("id, subscriber_id, reading_value, reading_at, status")
        .eq("tenant_id", context.scope.tenantId)
        .in("subscriber_id", subscriberIds)
        .eq("is_opening_baseline", false)
        .neq("status", "rejected")
        .gte("reading_at", currentCycleResult.cycle.startAt)
        .lte("reading_at", currentCycleResult.cycle.endAt)
        .order("reading_at", { ascending: false })
        .limit(1000);
      if (cycleReadingsError) return sendSupabaseError(res, cycleReadingsError, "تعذر تحميل قراءات المشتركين في الدورة الحالية.");
      for (const reading of cycleReadings ?? []) {
        const subscriberId = toNumber(reading.subscriber_id);
        if (!cycleReadingsBySubscriber.has(subscriberId)) {
          cycleReadingsBySubscriber.set(subscriberId, {
            readingId: toNumber(reading.id),
            readingValue: String(reading.reading_value),
            readingAt: reading.reading_at,
            status: reading.status,
          });
        }
      }
    }

    try {
      const items = await Promise.all((rows ?? []).map(async (row) => {
        // Keep the opening baseline as the meter-value starting point, but do not
        // use its timestamp to mark the operational reading cycle as completed.
        const [lastApprovedResult, lastOperationalResult] = await Promise.all([
          admin.from("meter_readings").select("reading_value")
            .eq("subscriber_id", row.id).eq("status", "approved")
            .order("reading_at", { ascending: false }).limit(1).maybeSingle(),
          admin.from("meter_readings").select("reading_at")
            .eq("subscriber_id", row.id).eq("status", "approved")
            .eq("is_opening_baseline", false)
            .order("reading_at", { ascending: false }).limit(1).maybeSingle(),
        ]);
        if (lastApprovedResult.error) throw new Error(lastApprovedResult.error.message);
        if (lastOperationalResult.error) throw new Error(lastOperationalResult.error.message);
        return {
          id: toNumber(row.id), subscriberNo: row.subscriber_no, fullName: row.full_name,
          phone: row.phone, address: row.address, branchId: toNumber(row.site_id),
          lastReading: lastApprovedResult.data?.reading_value == null ? null : normalizeMobileReadingValue(lastApprovedResult.data.reading_value),
          lastReadingAt: lastOperationalResult.data?.reading_at ?? null,
          hasReadingInCurrentCycle: cycleReadingsBySubscriber.has(toNumber(row.id)),
          currentCycleReading: cycleReadingsBySubscriber.get(toNumber(row.id)) ?? null,
        };
      }));
      return res.json({
        items,
        currentCycle: currentCycleResult.cycle,
        nextCursor: (rows?.length ?? 0) === parsed.data.limit ? String(parsed.data.cursor + parsed.data.limit) : null,
      });
    } catch (lastReadingError) {
      return sendSupabaseError(res, lastReadingError instanceof Error ? lastReadingError : null);
    }
  });

  app.post("/api/mobile/v1/readings", rateLimit({
    windowMs: 60000,
    limit: 240,
    standardHeaders: "draft-8",
    legacyHeaders: false,
    message: { error: { code: "RATE_LIMITED", message: "تم تجاوز عدد عمليات تسجيل القراءة من هذا الاتصال. حاول لاحقاً.", retryable: true } },
  }), async (req, res, next) => {
    const ipAllowed = await consumeHttpRateLimit({
      req, scope: "mobile-reading-write-ip", windowSeconds: 60, maxAttempts: 120,
    });
    if (!ipAllowed) {
      res.setHeader("Retry-After", "60");
      return sendError(res, 429, "RATE_LIMITED", "تم تجاوز عدد عمليات تسجيل القراءة من هذا الاتصال. حاول لاحقاً.", true);
    }
    return next();
  }, async (req, res) => {
    const context = await authenticateMobile(req);
    if (!context) return sendError(res, 401, "UNAUTHORIZED", "جلسة الموبايل غير صالحة أو منتهية.");
    const readingAllowed = await consumeHttpRateLimit({
      req, scope: "mobile-reading-write-session",
      keyMaterial: `${context.scope.tenantId}:${context.scope.userId}:${context.sessionId}`,
      windowSeconds: 60, maxAttempts: 30,
    });
    if (!readingAllowed) {
      res.setHeader("Retry-After", "60");
      return sendError(res, 429, "RATE_LIMITED", "تم تجاوز عدد عمليات تسجيل القراءة. حاول لاحقاً.", true);
    }
    const parsed = readingSchema.safeParse(req.body);
    if (!parsed.success) {
      return sendError(res, 400, "INVALID_READING", "بيانات القراءة غير صالحة.", false, {
        issues: parsed.error.issues.map((issue) => ({ path: issue.path.map(String).join("."), code: issue.code, message: issue.message })),
      });
    }
    const input = parsed.data;
    if (!context.scope.branchIds.includes(input.branchId)) return sendError(res, 403, "BRANCH_ACCESS_DENIED", "لا تملك صلاحية تسجيل قراءة لهذا الفرع.");

    const admin = supabaseAdmin();
    // Avoid duplicate uploads for committed operations. The RPC proves exact
    // original intent under the operation-key lock, including concurrent retries.
    const { data: prior, error: priorError } = await admin.from("meter_readings")
      .select("id,status,consumption_kwh,subscriber_id,entered_by_user_id")
      .eq("tenant_id", context.scope.tenantId)
      .eq("client_operation_id", input.clientOperationId)
      .maybeSingle();
    if (priorError) return sendSupabaseError(res, priorError);
    if (prior) {
      if (Number(prior.subscriber_id) !== input.subscriberId || Number(prior.entered_by_user_id) !== context.scope.userId) {
        return sendError(res, 409, "IDEMPOTENCY_KEY_REUSED", "معرف العملية مستخدم لعملية أخرى.");
      }
      // Existing row is only an upload optimization, never proof of equivalent
      // intent. The atomic RPC checks the original request fingerprint.
    }

    let imageKey: string | undefined;
    let imageHash: string | undefined;
    if (input.imageData) {
      if (!input.imageMime) return sendError(res, 400, "IMAGE_MIME_REQUIRED", "حدد نوع صورة القراءة.");
      const imageBytes = Buffer.from(input.imageData, "base64");
      if (!imageBytes.byteLength || imageBytes.byteLength > 7 * 1024 * 1024) return sendError(res, 413, "IMAGE_TOO_LARGE", "يجب ألا يتجاوز حجم صورة القراءة 7 ميغابايت.");
      imageHash = crypto.createHash("sha256").update(imageBytes).digest("hex");
      const extension = input.imageMime === "image/png" ? "png" : input.imageMime === "image/webp" ? "webp" : "jpg";
      if (!prior) {
        try {
          imageKey = (await storagePutPrivate(`subscriber-readings/mobile/${context.scope.userId}/${input.subscriberId}-${input.clientOperationId}.${extension}`, imageBytes, input.imageMime)).key;
        } catch (storageError) {
          return sendSupabaseError(res, storageError instanceof Error ? storageError : null, "تعذر حفظ صورة القراءة.");
        }
      }
    }

    const outcome = await (async () => {
      try {
        return await admin.rpc("powerhub_mobile_create_field_reading", {
      p_tenant_id: context.scope.tenantId,
      p_site_id: input.branchId,
      p_user_id: context.scope.userId,
      p_subscriber_id: input.subscriberId,
      p_client_operation_id: input.clientOperationId,
      p_reading_at: input.readingAt,
      p_reading_value: input.readingValue,
      p_capture_method: input.captureMethod,
      p_image_key: imageKey ?? null,
      p_image_hash: imageHash ?? null,
      p_notes: input.notes ?? null,
      p_is_reading_reset: input.isReadingReset,
      p_field_verified: input.fieldVerified,
      p_actor_tenant_role: context.scope.role,
      p_latitude: input.latitude ?? null,
      p_longitude: input.longitude ?? null,
        });
      } catch {
        return null;
      }
    })();
    if (!outcome) {
      // A rejected request is not proof of rollback. Retain the original
      // photo and let the client retry the same operation identifier.
      return sendError(res, 503, "READING_OUTCOME_UNCONFIRMED", "لم يتأكد حفظ القراءة. أعد المزامنة بنفس العملية.", true);
    }
    const { data, error } = outcome;
    const row = Array.isArray(data) ? (data.length === 1 ? data[0] : null) : data;
    if (!error && (!row || !(typeof row.reading_id === "number" || (typeof row.reading_id === "string" && /^[1-9][0-9]*$/.test(row.reading_id))) ||
        !Number.isSafeInteger(Number(row.reading_id)) ||
        Number(row.reading_id) <= 0 || !["draft", "pending_review", "approved", "rejected"].includes(row.status) ||
        typeof row.replayed !== "boolean")) {
      return sendError(res, 503, "READING_OUTCOME_UNCONFIRMED", "لم يتأكد حفظ القراءة. أعد المزامنة بنفس العملية.", true);
    }
    if (error || !row) {
      // A transport or schema-cache failure does not prove the write rolled back.
      // Preserve the uploaded evidence unless PostgreSQL explicitly rejected the statement.
      const code = typeof error?.code === "string" ? error.code : "";
      const definitiveFailure = /^[0-9A-Z]{5}$/.test(code) &&
        !new Set(["08", "40", "57", "58", "XX"]).has(code.slice(0, 2));
      if (imageKey && definitiveFailure) {
        try { await storageRemove(imageKey); } catch (cleanupError) { console.error("[Mobile API] rejected reading image cleanup failed", cleanupError); }
      } else if (imageKey) {
        console.warn("[Mobile API] reading outcome unconfirmed; preserving uploaded evidence");
      }
      const message = String(error?.message ?? "");
      if (message.includes("FIELD_READER_ASSIGNMENT_CHANGED") || message.includes("MOBILE_FIELD_READER_NOT_ELIGIBLE")) {
        return sendError(res, 403, "FIELD_READER_ASSIGNMENT_CHANGED", "لم تعد تملك إسناد هذا المشترك أو انتهت صلاحية عضويتك.", false);
      }
      if (message.includes("READING_ALREADY_EXISTS_IN_CYCLE") || message.includes("meter_readings_one_operational_reading_per_cycle")) {
        return sendError(res, 409, "READING_ALREADY_EXISTS_IN_CYCLE", "توجد قراءة غير مرفوضة لهذا المشترك في دورة القراءة نفسها.");
      }
      if (code === "P0001" && message === "MOBILE_READING_OUT_OF_ORDER") return sendError(res, 409, "MOBILE_READING_OUT_OF_ORDER", "توجد قراءة معتمدة أحدث من تاريخ القراءة الحالية؛ يلزم مراجعة التاريخ دون تغيير المسودة.");
      if (message.includes("READING_BELOW_PREVIOUS")) return sendError(res, 409, "READING_BELOW_PREVIOUS", "القراءة الحالية أقل من القراءة المعتمدة السابقة.");
      if (message.includes("READING_RESET_NOTES_REQUIRED")) return sendError(res, 400, "READING_RESET_NOTE_REQUIRED", "أدخل ملاحظة تشرح إعادة ضبط سجل القراءة.");
      if (message.includes("MOBILE_READING_IDEMPOTENCY_KEY_REUSED")) return sendError(res, 409, "IDEMPOTENCY_KEY_REUSED", "معرف العملية مستخدم لعملية أخرى.");
      if (message.includes("SUBSCRIBER_OUT_OF_SCOPE_OR_INACTIVE")) return sendError(res, 404, "SUBSCRIBER_NOT_FOUND", "المشترك لا يتبع للفرع المحدد أو أن خدمته غير نشطة.");
      return sendSupabaseError(res, error, "تعذر تسجيل القراءة.");
    }

    if (row.replayed && imageKey) {
      try { await storageRemove(imageKey); } catch (cleanupError) { console.error("[Mobile API] replay image cleanup failed", cleanupError); }
    }
    return res.status(row.replayed ? 200 : 201).json({
      id: toNumber(row.reading_id),
      status: row.status,
      consumptionKwh: row.consumption_kwh == null ? null : String(row.consumption_kwh),
      replayed: Boolean(row.replayed),
    });
  });

  app.post("/api/mobile/v1/sync-events", rateLimit({
    windowMs: 60000,
    limit: 240,
    standardHeaders: "draft-8",
    legacyHeaders: false,
    message: { error: { code: "RATE_LIMITED", message: "تم تجاوز عدد أحداث المزامنة من هذا الاتصال. حاول لاحقاً.", retryable: true } },
  }), async (req, res, next) => {
    const ipAllowed = await consumeHttpRateLimit({
      req, scope: "mobile-sync-events-ip", windowSeconds: 60, maxAttempts: 120,
    });
    if (!ipAllowed) {
      res.setHeader("Retry-After", "60");
      return sendError(res, 429, "RATE_LIMITED", "تم تجاوز عدد أحداث المزامنة من هذا الاتصال. حاول لاحقاً.", true);
    }
    return next();
  }, async (req, res) => {
    const context = await authenticateMobile(req);
    if (!context) return sendError(res, 401, "UNAUTHORIZED", "جلسة الموبايل غير صالحة أو منتهية.");
    const syncEventsAllowed = await consumeHttpRateLimit({
      req, scope: "mobile-sync-events-session",
      keyMaterial: `${context.scope.tenantId}:${context.scope.userId}:${context.sessionId}`,
      windowSeconds: 60, maxAttempts: 30,
    });
    if (!syncEventsAllowed) {
      res.setHeader("Retry-After", "60");
      return sendError(res, 429, "RATE_LIMITED", "تم تجاوز عدد أحداث المزامنة. حاول لاحقاً.", true);
    }
    const parsed = syncEventSchema.safeParse(req.body);
    if (!parsed.success) return sendError(res, 400, "INVALID_SYNC_EVENT", "بيانات حدث المزامنة غير صالحة.");
    const input = parsed.data;
    if (!context.scope.branchIds.includes(input.branchId)) return sendError(res, 403, "BRANCH_ACCESS_DENIED", "لا تملك صلاحية تسجيل حدث لهذا الفرع.");
    const admin = supabaseAdmin();
    const confirmedEventId = (value: unknown) => {
      if (typeof value !== "number" && !(typeof value === "string" && /^[1-9][0-9]*$/.test(value))) return null;
      const id = Number(value);
      return Number.isSafeInteger(id) && id > 0 ? id : null;
    };
    const findExisting = () => admin.from("mobile_sync_events")
      .select("id,tenant_id,site_id,user_id,event_type,status,synced_count,retryable_count,needs_review_count,error_code,error_message,occurred_at")
      .eq("tenant_id", context.scope.tenantId).eq("event_key", input.eventKey).maybeSingle();
    const confirmExisting = (row: NonNullable<Awaited<ReturnType<typeof findExisting>>["data"]>) => {
      const id = confirmedEventId(row.id);
      if (id === null) return sendError(res, 503, "SYNC_EVENT_OUTCOME_UNCONFIRMED", "لم يتأكد حفظ حدث المزامنة؛ أعد المحاولة بنفس المعرف.", true);
      if (confirmedEventId(row.tenant_id) !== context.scope.tenantId ||
          confirmedEventId(row.site_id) !== input.branchId || confirmedEventId(row.user_id) !== context.scope.userId ||
          row.event_type !== input.eventType || row.status !== input.status ||
          row.synced_count !== input.syncedCount || row.retryable_count !== input.retryableCount || row.needs_review_count !== input.needsReviewCount ||
          (row.error_code ?? null) !== (input.errorCode ?? null) || (row.error_message ?? null) !== (input.errorMessage ?? null) ||
          (input.occurredAt !== undefined && new Date(row.occurred_at).getTime() !== new Date(input.occurredAt).getTime())) {
        return sendError(res, 409, "SYNC_EVENT_OPERATION_CONFLICT", "بيانات الحدث لا تطابق عملية المزامنة الأصلية.");
      }
      return res.status(200).json({ id, replayed: true });
    };
    const { data: existing, error: existingError } = await findExisting();
    if (existingError) return sendSupabaseError(res, existingError);
    if (existing) return confirmExisting(existing);
    const { data: inserted, error: insertError } = await admin.from("mobile_sync_events").insert({
      tenant_id: context.scope.tenantId, site_id: input.branchId, user_id: context.scope.userId, session_id: context.sessionId, event_key: input.eventKey, event_type: input.eventType, status: input.status,
      synced_count: input.syncedCount, retryable_count: input.retryableCount, needs_review_count: input.needsReviewCount, error_code: input.errorCode, error_message: input.errorMessage,
      app_version: input.appVersion, device_label: input.deviceLabel, metadata: input.metadata, occurred_at: input.occurredAt ?? isoNow(),
    }).select("id").single();
    if (insertError?.code === "23505") {
      // A competing attempt can commit between lookup and insert. Only the
      // exact existing event in the same scope may acknowledge that replay.
      const { data: concurrent, error: concurrentError } = await findExisting();
      if (!concurrentError && concurrent) return confirmExisting(concurrent);
    }
    if (insertError) return sendSupabaseError(res, insertError, "تعذر تسجيل حدث المزامنة.");
    const eventId = confirmedEventId(inserted?.id);
    if (eventId === null) return sendError(res, 503, "SYNC_EVENT_OUTCOME_UNCONFIRMED", "لم يتأكد حفظ حدث المزامنة؛ أعد المحاولة بنفس المعرف.", true);
    try {
      await writeAudit({ tenantId: context.scope.tenantId, branchId: input.branchId, userId: context.scope.userId, role: context.scope.role, entityType: "mobile_sync_event", entityId: String(eventId), action: input.eventType, afterData: { status: input.status, syncedCount: input.syncedCount, retryableCount: input.retryableCount, needsReviewCount: input.needsReviewCount, errorCode: input.errorCode } });
      return res.status(201).json({ id: eventId, replayed: false });
    } catch (auditError) {
      return sendSupabaseError(res, auditError instanceof Error ? auditError : null, "تم تسجيل الحدث لكن تعذر تسجيل التدقيق.");
    }
  });
}

export const mobileApiSchemas = { login: mobileLoginSchema, changePassword: mobileChangePasswordSchema, refresh: refreshSchema, subscribers: subscriberQuerySchema, subscriberDelta: mobileSubscriberDeltaQuerySchema, cycleSyncStats: mobileCycleSyncStatsQuerySchema, reading: readingSchema, syncEvent: syncEventSchema };
