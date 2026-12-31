import { TRPCError } from "@trpc/server";
import { supabaseAdmin } from "../supabase-admin";
import { claimPowerHubDevice } from "../auth-device-claim";
import { measureB5Stage } from "../b5-request-trace";
import { getVerifiedCandidateReadContext } from "./supabase-auth";
import type { TrpcContext } from "./context";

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
