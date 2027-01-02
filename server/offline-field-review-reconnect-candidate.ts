// Candidate adapter only. The host must authenticate the online request and
// enforce its active device before invoking it. A queue grant is not a login.
import { TRPCError } from "@trpc/server";
import { z } from "zod";
import { verifyOfflineReadingGrant, type OfflineReadingBinding } from "../shared/offline-reading-grant";
import { verifyOfflineReadingRoster, type OfflineReadingRoster } from "../shared/offline-reading-roster";

export const offlineFieldReviewDraft = z.object({
  siteId: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
  subscriberId: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
  clientOperationId: z.string().uuid(),
  readingValue: z.string().regex(/^\d{1,16}(?:\.\d{1,2})?(?![\s\S])/),
  readingAt: z.string().datetime({ precision: 3 }),
}).strict();

type FieldGrant = {
  token: string;
  binding: OfflineReadingBinding;
  expiresAt: number;
  roster: OfflineReadingRoster;
};
type Draft = z.infer<typeof offlineFieldReviewDraft>;
type WriterScope = Readonly<{ tenantId: number; siteId: number; userPk: number }>;

export async function reconnectFieldReviewCandidate(
  online: Readonly<{ userId: string; userPk: number; deviceId: string }>,
  input: Draft,
  grant: FieldGrant,
  deps: {
    now: () => number;
    key: CryptoKey;
    resolveEntitlement: (userPk: number, siteId: number) => Promise<{ tenantId: number; siteId: number; entitlementUntil: number }>;
    resolveCycle: (tenantId: number, siteId: number, at: string) => Promise<{ key: string; startAt: string; endAt: string } | null>;
    writePendingReview: (scope: WriterScope, draft: Draft) => Promise<{ id: number; status: string; replayed: boolean }>;
  },
  recoveryGrant?: FieldGrant,
) {
  const validated=offlineFieldReviewDraft.safeParse(input);
  if(!validated.success)throw new TRPCError({code:"BAD_REQUEST"});
  const { binding } = grant;
  if (online.userId !== binding.userId || online.userPk !== binding.userPk ||
      online.deviceId !== binding.deviceId || input.siteId !== binding.siteId) {
    throw new TRPCError({ code: "FORBIDDEN" });
  }
  const now = deps.now();
  const captured = Date.parse(input.readingAt);
  if (!Number.isSafeInteger(now) || now<=0 || now>8_640_000_000_000 || !Number.isFinite(captured) || new Date(captured).toISOString() !== input.readingAt || Math.floor(captured / 1000) > now) {
    throw new TRPCError({ code: "BAD_REQUEST" });
  }
  // Recovery is explicit, with a currently valid grant for the exact same
  // actor/device/site/cycle. The expired grant proves only historical capture
  // scope; it never authorizes a new write or extends its original lifetime.
  if (recoveryGrant && (now < grant.expiresAt || recoveryGrant.token === grant.token ||
      recoveryGrant.expiresAt <= grant.expiresAt ||
      Object.entries(binding).some(([key,value])=>recoveryGrant.binding[key as keyof OfflineReadingBinding]!==value))) {
    throw new TRPCError({code:"FORBIDDEN"});
  }
  const active = recoveryGrant ?? grant;
  const [valid, atCapture, roster, activeRoster, overlappingGrant] = await Promise.all([
    verifyOfflineReadingGrant(active.token, deps.key, binding, now),
    verifyOfflineReadingGrant(grant.token, deps.key, binding, Math.floor(captured / 1000)),
    verifyOfflineReadingRoster(deps.key, grant.token, grant.roster),
    recoveryGrant ? verifyOfflineReadingRoster(deps.key, active.token, active.roster) : Promise.resolve(null),
    // A previously overlapping grant is not a new recovery authorization.
    recoveryGrant ? verifyOfflineReadingGrant(active.token, deps.key, binding, grant.expiresAt-1) : Promise.resolve(null),
  ]);
  if (valid?.expiresAt !== active.expiresAt || atCapture?.expiresAt !== grant.expiresAt || !roster?.includes(input.subscriberId) ||
      (recoveryGrant && (!activeRoster?.includes(input.subscriberId) || overlappingGrant !== null))) {
    throw new TRPCError({ code: "FORBIDDEN" });
  }
  const fresh = await deps.resolveEntitlement(online.userPk, input.siteId);
  if (!fresh || fresh.tenantId !== binding.tenantId || fresh.siteId !== input.siteId || !Number.isSafeInteger(fresh.entitlementUntil) || fresh.entitlementUntil<=now) throw new TRPCError({ code: "FORBIDDEN" });
  const cycle = await deps.resolveCycle(fresh.tenantId, input.siteId, new Date(now * 1000).toISOString());
  const confirmedAt = deps.now();
  if (!cycle || cycle.key !== binding.cycleKey || cycle.startAt !== binding.cycleStartAt ||
      cycle.endAt !== binding.cycleEndAt || !Number.isSafeInteger(confirmedAt) || confirmedAt < now ||
      confirmedAt >= active.expiresAt || confirmedAt >= fresh.entitlementUntil) {
    throw new TRPCError({ code: "PRECONDITION_FAILED" });
  }
  const saved = await deps.writePendingReview({ tenantId: fresh.tenantId, siteId: input.siteId, userPk: online.userPk }, input);
  if (!Number.isSafeInteger(saved.id) || saved.id <= 0 || !["pending_review", "approved", "rejected"].includes(saved.status) ||
      (!saved.replayed && saved.status !== "pending_review") || typeof saved.replayed !== "boolean") {
    throw new TRPCError({ code: "SERVICE_UNAVAILABLE", message: "Reading result unconfirmed; keep the original operation identifier." });
  }
  return { ...input, readingId: saved.id, status: saved.status, replayed: saved.replayed };
}
