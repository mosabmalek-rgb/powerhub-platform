import { TRPCError } from "@trpc/server";
import { supabaseAdmin } from "../supabase-admin";
import { claimPowerHubDevice } from "../auth-device-claim";
import { measureB5Stage } from "../b5-request-trace";
import { getVerifiedCandidateReadContext } from "./supabase-auth";
import type { TrpcContext } from "./context";
import { activeTenantMembershipOrFilter, isTenantMembershipUnexpired } from "../tenant-membership-expiry";

type Pinned = NonNullable<ReturnType<typeof getVerifiedCandidateReadContext>>;
type RequestContext = Pick<TrpcContext, "req" | "user">;
type Mode = "legacy" | "verified-candidate";
const legacy = Object.freeze({});

// A request and its exact verified context jointly own a cache entry.
// A legacy invocation never shares a decision with a verified context.
class RequestMemo<T> {
  private cache = new WeakMap<object, WeakMap<object, Map<string, Promise<T>>>>();
  get(req: object, binding: object, key: string, load: () => Promise<T>): Promise<T> {
    let byBinding = this.cache.get(req);
    if (!byBinding) {
      byBinding = new WeakMap();
      this.cache.set(req, byBinding);
    }
    let entries = byBinding.get(binding);
    if (!entries) {
      entries = new Map();
      byBinding.set(binding, entries);
    }
    let pending = entries.get(key);
    if (!pending) {
      pending = load();
      entries.set(key, pending);
    }
    return pending;
  }
}

const deniedBinding = () => new TRPCError({
  code: "FORBIDDEN", message: "تعذر التحقق من جلسة الدخول.",
});
function assertPinned(ctx: RequestContext, pinned?: Pinned) {
  if (!pinned) return;
  if (!ctx.req?.headers || ctx.user !== pinned.user ||
      getVerifiedCandidateReadContext(ctx.req) !== pinned) throw deniedBinding();
}
function bindingFor(ctx: RequestContext, mode: Mode) {
  if (mode === "legacy") return undefined;
  // Internal server-only selection. Missing/stale exact lookup never falls
  // back to legacy. No mounted route supplies verified-candidate mode.
  if (mode !== "verified-candidate" || !ctx.req?.headers) throw deniedBinding();
  const pinned = getVerifiedCandidateReadContext(ctx.req);
  if (!pinned) throw deniedBinding();
  assertPinned(ctx, pinned);
  return pinned;
}

const deviceClaims = new RequestMemo<void>();
export async function enforceSingleDeviceSession(ctx: RequestContext, mode: Mode = "legacy") {
  const pinned = bindingFor(ctx, mode);
  assertPinned(ctx, pinned);
  // Preserve the existing isolated legacy context behavior.
  if (!ctx.req?.headers) return;
  const deviceId = ctx.req.headers["x-powerhub-device-id"];
  if (typeof deviceId !== "string" || !/^[0-9a-f-]{36}$/i.test(deviceId)) {
    throw new TRPCError({ code: "FORBIDDEN", message: "تعذر التحقق من جهاز الدخول. أعد تحميل PowerHub وحاول مرة أخرى." });
  }
  const input = {
    operation: "authenticatedProcedure.deviceClaim" as const,
    userId: ctx.user!.openId,
    deviceId,
    rpcErrorMessage: "تعذر التحقق من جلسة الجهاز.",
    timeoutMessage: "انتهت مهلة التحقق من جلسة الجهاز. أعد المحاولة.",
  };
  const assertDeviceCurrent = () => {
    assertPinned(ctx, pinned);
    if (pinned && (ctx.req?.headers?.["x-powerhub-device-id"] !== deviceId ||
        ctx.user?.openId !== input.userId)) throw deniedBinding();
  };
  const pending = deviceClaims.get(ctx.req, pinned ?? legacy, `${input.userId}:${deviceId}`, () =>
    measureB5Stage("deviceClaim", () => {
      assertDeviceCurrent();
      return pinned ? claimPowerHubDevice(input, pinned.admin) : claimPowerHubDevice(input);
    }));
  try { await pending; } finally { assertDeviceCurrent(); }
}

type MaintenanceSetting = { is_enabled: boolean; message: string | null } | null;
const maintenanceReads = new RequestMemo<MaintenanceSetting>();
export async function readMaintenanceSettingForRequest(ctx: RequestContext, mode: Mode = "legacy") {
  const pinned = bindingFor(ctx, mode);
  assertPinned(ctx, pinned);
  const read = async () => {
    assertPinned(ctx, pinned);
    const { data, error } = await (pinned ? pinned.admin : supabaseAdmin()).from("platform_settings")
      .select("is_enabled, message").eq("setting_key", "maintenance_mode").maybeSingle();
    if (error) throw new TRPCError({
      code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من وضع الصيانة في Supabase.",
    });
    return data as MaintenanceSetting;
  };
  if (!ctx.req) return read();
  const pending = maintenanceReads.get(ctx.req, pinned ?? legacy, "maintenance", () =>
    measureB5Stage("maintenanceRead", read));
  try { return await pending; } finally { assertPinned(ctx, pinned); }
}

function canonicalPositiveId(value: unknown): number | null {
  if (typeof value !== "number" &&
      !(typeof value === "string" && value === value.trim() && /^[1-9][0-9]*$/.test(value))) return null;
  const id = Number(value);
  return Number.isSafeInteger(id) && id > 0 ? id : null;
}
function validNullableTimestamp(value: unknown): boolean {
  if (value === null) return true;
  if (typeof value !== "string") return false;
  const match = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.\d{1,6})?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)$/.exec(value);
  if (!match || value !== value.trim()) return false;
  const [, y, m, d, h, min, sec] = match.map(Number);
  const leap = y % 4 === 0 && (y % 100 !== 0 || y % 400 === 0);
  const days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
  return y > 0 && m >= 1 && m <= 12 && d >= 1 && d <= days[m - 1] &&
    h <= 23 && min <= 59 && sec <= 59 && Number.isFinite(Date.parse(value));
}
const knownSubscriptionStatuses = new Set(["trial", "active", "overdue", "suspended", "cancelled"]);

/**
 * Retention check only, not site/tenant authorization. The mounted caller
 * keeps the original legacy behavior. A future verified route must pass
 * its already-parsed authoritative siteId (including a nested draft's site).
 * Candidate mode cannot use a single-membership guess or an unverified row.
 */
export async function enforceTenantWritableForRequest(
  ctx: RequestContext, input: unknown, mode: Mode = "legacy",
) {
  const pinned = bindingFor(ctx, mode);
  assertPinned(ctx, pinned);
  const user = ctx.user;
  if (!user) return; // current legacy middleware skips this case
  const record = input && typeof input === "object" ? input as Record<string, unknown> : null;
  let tenantId = typeof record?.tenantId === "number" ? record.tenantId : null;
  const siteId = typeof record?.siteId === "number" ? record.siteId : null;
  const requestedTenant = tenantId;
  const unresolved = () => new TRPCError({
    code: "FORBIDDEN", message: "تعذر تحديد مساحة صاحب المولد للتحقق من حالة الاشتراك.",
  });
  const siteFailure = () => new TRPCError({
    code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من مساحة صاحب المولد.",
  });
  const subscriptionFailure = () => new TRPCError({
    code: "INTERNAL_SERVER_ERROR", message: "تعذر التحقق من حالة الاشتراك.",
  });
  if (pinned) {
    if (!record || Array.isArray(record) || siteId === null || canonicalPositiveId(siteId) === null ||
      (Object.prototype.hasOwnProperty.call(record, "tenantId") &&
        (tenantId === null || canonicalPositiveId(tenantId) === null))) throw unresolved();
    tenantId = null;
  }
  const read = async <T>(query: (admin: ReturnType<typeof supabaseAdmin>) => PromiseLike<T>): Promise<T> => {
    assertPinned(ctx, pinned);
    try { return await query(pinned ? pinned.admin : supabaseAdmin()); }
    finally { assertPinned(ctx, pinned); }
  };
  if (!tenantId && siteId) {
    if (pinned) {
      const { data: site, error: siteError } = await read(admin =>
        admin.from("sites").select("id,tenant_id").eq("id", siteId).maybeSingle());
      if (siteError) throw siteFailure();
      if (!site) throw unresolved();
      if (Array.isArray(site) || typeof site !== "object") throw unresolved();
      const siteRow = site as unknown as Record<string, unknown>;
      if (canonicalPositiveId(siteRow.id) !== siteId ||
          canonicalPositiveId(siteRow.tenant_id) === null) throw unresolved();
      tenantId = canonicalPositiveId(siteRow.tenant_id);
      if (requestedTenant !== null && requestedTenant !== tenantId) throw unresolved();
    } else {
      const { data: site, error: siteError } = await read(admin =>
        admin.from("sites").select("tenant_id").eq("id", siteId).maybeSingle());
      if (siteError) throw siteFailure();
      tenantId = site?.tenant_id ? Number(site.tenant_id) : null;
    }
  }

  if (!tenantId && !pinned) {
    const { data: memberships, error: membershipError } = await read(admin => admin.from("tenant_members")
      .select("tenant_id,expires_at")
      .eq("user_id", user.id)
      .eq("is_active", true)
      .eq("membership_status", "active")
      .or(activeTenantMembershipOrFilter())
      .limit(10));
    if (membershipError) throw siteFailure();
    const validMemberships = (memberships ?? []).filter(membership => isTenantMembershipUnexpired(membership));
    if (validMemberships.length === 1) tenantId = Number(validMemberships[0].tenant_id);
  }
  if (!tenantId) throw unresolved();
  if (pinned) {
    const { data: subscription, error: subscriptionError } = await read(admin => admin.from("tenant_subscriptions")
      .select("tenant_id,status,read_only_until")
      .eq("tenant_id", tenantId!)
      .order("created_at", { ascending: false })
      .limit(1)
      .maybeSingle());
    if (subscriptionError || !subscription || typeof subscription !== "object" || Array.isArray(subscription)) throw subscriptionFailure();
    const row = subscription as unknown as Record<string, unknown>;
    if (canonicalPositiveId(row.tenant_id) !== tenantId || typeof row.status !== "string" ||
        !knownSubscriptionStatuses.has(row.status) ||
        !Object.prototype.hasOwnProperty.call(row, "read_only_until") ||
        !validNullableTimestamp(row.read_only_until)) throw subscriptionFailure();
    if (row.status === "cancelled" && typeof row.read_only_until === "string" &&
        new Date(row.read_only_until) > new Date()) {
      throw new TRPCError({
        code: "FORBIDDEN",
        message: `الحساب في فترة احتفاظ للقراءة فقط حتى ${new Date(row.read_only_until).toLocaleString("ar-PS")}.`,
      });
    }
    assertPinned(ctx, pinned);
    return;
  }
  // Preserve the legacy literal query and retention semantics unchanged.
  const { data: subscription, error: subscriptionError } = await read(admin => admin.from("tenant_subscriptions")
    .select("status,read_only_until")
    .eq("tenant_id", tenantId!)
    .order("created_at", { ascending: false })
    .limit(1)
    .maybeSingle());
  if (subscriptionError) throw subscriptionFailure();
  if (subscription?.status === "cancelled" && subscription.read_only_until &&
      new Date(subscription.read_only_until) > new Date()) {
    throw new TRPCError({
      code: "FORBIDDEN",
      message: `الحساب في فترة احتفاظ للقراءة فقط حتى ${new Date(subscription.read_only_until).toLocaleString("ar-PS")}.`,
    });
  }
  assertPinned(ctx, pinned);
}
