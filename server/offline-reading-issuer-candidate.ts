// Server-only composition for the disposable acceptance harness. No router,
// production storage adapter or activation flag imports this module.
import { parseCanonicalReadingCycle } from "../shared/reading-cycle-instant";
import {
  OFFLINE_READING_GRANT_MAX_SECONDS,
  type OfflineReadingBinding,
  offlineReadingCycleDeadline,
  validOfflineReadingBinding,
  validOfflineReadingWindow,
} from "../shared/offline-reading-grant";
import { signOfflineReadingGrant } from "./offline-reading-grant";

type FenceRequest = Readonly<{
  userId: string;
  deviceId: string;
  issuedAt: number;
  expiresAt: number;
}>;

type Dependencies = {
  now: () => number;
  resolveEntitlement: (userPk: number, siteId: number) => Promise<{
    tenantId: number; siteId: number; entitlementUntil: number;
  } | null>;
  resolveCycle: (tenantId: number, siteId: number, at: string) => Promise<unknown>;
  // Read-only readiness can fail before acquiring the exclusive lease.
  // The adapter must revalidate mutable scope before delivering a grant.
  prepare?: (binding: OfflineReadingBinding) => Promise<boolean>;
  // The eventual DB adapter must validate the actual online device row
  // transactionally and return only after committing the exclusive fence.
  // A header or an online lease claim on its own is not this receipt.
  reserve: (request: FenceRequest) => Promise<{
    userId: string; deviceId: string; reservedUntil: number;
  } | null>;
};

const validUuid = (s: string) =>
  /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}(?![\s\S])/.test(s);
const positiveInteger = (x: number) => Number.isSafeInteger(x) && x > 0;
const validClock = (x: number) => positiveInteger(x) && x <= 8_640_000_000_000;

export async function issueOfflineReadingCandidate(
  identity: Readonly<{ userPk: number; userId: string }> | null,
  deviceId: string,
  siteId: number,
  privateKey: CryptoKey,
  deps: Dependencies,
) {
  if (!identity || !positiveInteger(identity.userPk) || !validUuid(identity.userId) ||
      !validUuid(deviceId) || !positiveInteger(siteId) || privateKey.type !== "private") return null;
  const { userPk, userId } = identity;
  const startedAt = deps.now();
  if (!validClock(startedAt)) return null;
  const entitlement = await deps.resolveEntitlement(userPk, siteId);
  if (!entitlement || entitlement.siteId !== siteId || !positiveInteger(entitlement.tenantId) ||
      !positiveInteger(entitlement.entitlementUntil)) return null;
  const { tenantId, entitlementUntil } = entitlement;
  const issuedAt = deps.now();
  if (!validClock(issuedAt) || issuedAt < startedAt || entitlementUntil <= issuedAt) return null;
  const at = new Date(issuedAt * 1000).toISOString();
  const cycle = parseCanonicalReadingCycle(await deps.resolveCycle(tenantId, siteId, at), at);
  if (!cycle) return null;
  const binding = { userId, userPk, deviceId, tenantId, siteId, cycleKey: cycle.key,
    cycleStartAt: cycle.startAt, cycleEndAt: cycle.endAt };
  const cycleDeadline = offlineReadingCycleDeadline(binding);
  if (!validOfflineReadingBinding(binding) || cycleDeadline === null) return null;
  const expiresAt = Math.min(issuedAt + OFFLINE_READING_GRANT_MAX_SECONDS, entitlementUntil, cycleDeadline);
  if (!validOfflineReadingWindow(binding, issuedAt, expiresAt)) return null;
  if (deps.prepare && !await deps.prepare(Object.freeze({ ...binding }))) return null;
  const beforeReserve = deps.now();
  if (!validClock(beforeReserve) || beforeReserve < issuedAt || beforeReserve >= expiresAt) return null;
  const receipt = await deps.reserve(Object.freeze({ userId, deviceId, issuedAt, expiresAt }));
  if (!receipt || receipt.userId !== userId || receipt.deviceId !== deviceId ||
      !validClock(receipt.reservedUntil) || receipt.reservedUntil < expiresAt) return null;
  const committedAt = deps.now();
  if (!validClock(committedAt) || committedAt < beforeReserve || committedAt >= expiresAt) return null;
  const token = await signOfflineReadingGrant(privateKey, binding, issuedAt, expiresAt);
  const afterSigning = deps.now();
  if (!validClock(afterSigning) || afterSigning < committedAt || afterSigning >= expiresAt) return null;
  return { token, binding, expiresAt };
}
