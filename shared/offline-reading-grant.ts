import { jwtVerify } from "jose";
import { compareReadingCycleInstants, parseReadingCycleInstant } from "./reading-cycle-instant";

export const OFFLINE_READING_GRANT_MAX_SECONDS = 48 * 60 * 60;
export const OFFLINE_READING_GRANT_ISSUER = "powerhub";
export const OFFLINE_READING_GRANT_AUDIENCE = "powerhub-browser-readings";
export const OFFLINE_READING_GRANT_TYPE = "powerhub-offline-reading-v2+jwt";
export const OFFLINE_READING_GRANT_SCOPE = "queue-meter-reading";

export type OfflineReadingBinding = Readonly<{
  userId: string;
  userPk: number;
  tenantId: number;
  siteId: number;
  deviceId: string;
  cycleKey: string;
  cycleStartAt: string;
  cycleEndAt: string;
}>;

const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}(?![\s\S])/;
const positiveInteger = (value: number) => Number.isSafeInteger(value) && value > 0;

export function validOfflineReadingBinding(binding: OfflineReadingBinding) {
  return typeof binding.userId === "string" && uuid.test(binding.userId) &&
    typeof binding.deviceId === "string" && uuid.test(binding.deviceId) &&
    positiveInteger(binding.userPk) &&
    positiveInteger(binding.tenantId) && positiveInteger(binding.siteId) &&
    typeof binding.cycleKey === "string" &&
    /^(MONTHLY|WEEKLY|EVERY_10_DAYS|EVERY_15_DAYS):\d{4}-\d{2}-\d{2}(?![\s\S])/.test(binding.cycleKey) &&
    canonicalCycleBounds(binding) !== null;
}

function canonicalCycleBounds(binding: OfflineReadingBinding) {
  const start = parseReadingCycleInstant(binding.cycleStartAt);
  const end = parseReadingCycleInstant(binding.cycleEndAt);
  return start && end && compareReadingCycleInstants(start, end) < 0 ? { start, end } : null;
}

export function offlineReadingCycleDeadline(binding: OfflineReadingBinding): number | null {
  const bounds = canonicalCycleBounds(binding);
  // The SQL upper bound is inclusive with microsecond precision; JWT exp is
  // exclusive at whole seconds. Round inward rather than authorizing any
  // part of the next cycle.
  return bounds ? Math.floor(bounds.end.millis / 1000) : null;
}

export function validOfflineReadingWindow(binding: OfflineReadingBinding, issuedAt: number, expiresAt: number) {
  const bounds = canonicalCycleBounds(binding);
  return bounds !== null && positiveInteger(issuedAt) && positiveInteger(expiresAt) &&
    compareReadingCycleInstants({ millis: issuedAt * 1000, subMillisNanos: 0 }, bounds.start) >= 0 &&
    expiresAt <= Math.floor(bounds.end.millis / 1000) &&
    expiresAt > issuedAt && expiresAt - issuedAt <= OFFLINE_READING_GRANT_MAX_SECONDS;
}

/** Dedicated local queue grant only. The verification key must come from trusted
 * application configuration, never from the token or offline workspace data. */
export async function verifyOfflineReadingGrant(
  token: string,
  publicKey: CryptoKey,
  expected: OfflineReadingBinding,
  nowSeconds: number,
): Promise<{ expiresAt: number } | null> {
  if (!positiveInteger(nowSeconds) || !validOfflineReadingBinding(expected) ||
      publicKey.type !== "public" || typeof token !== "string" || token.length > 2048) return null;
  try {
    const { payload, protectedHeader } = await jwtVerify(token, publicKey, {
      algorithms: ["ES256"],
      typ: OFFLINE_READING_GRANT_TYPE,
      issuer: OFFLINE_READING_GRANT_ISSUER,
      audience: OFFLINE_READING_GRANT_AUDIENCE,
      subject: expected.userId,
      currentDate: new Date(nowSeconds * 1000),
      requiredClaims: ["iat", "exp", "scope", "userPk", "tenantId", "siteId", "deviceId", "cycleKey", "cycleStartAt", "cycleEndAt"],
    });
    const { iat, exp } = payload;
    if (
      Object.keys(protectedHeader).sort().join(",") !== "alg,typ" ||
      Object.keys(payload).sort().join(",") !== "aud,cycleEndAt,cycleKey,cycleStartAt,deviceId,exp,iat,iss,scope,siteId,sub,tenantId,userPk" ||
      payload.aud !== OFFLINE_READING_GRANT_AUDIENCE || payload.scope !== OFFLINE_READING_GRANT_SCOPE ||
      payload.userPk !== expected.userPk ||
      payload.tenantId !== expected.tenantId || payload.siteId !== expected.siteId ||
      payload.deviceId !== expected.deviceId || payload.cycleKey !== expected.cycleKey ||
      payload.cycleStartAt !== expected.cycleStartAt || payload.cycleEndAt !== expected.cycleEndAt ||
      typeof iat !== "number" || typeof exp !== "number" ||
      !validOfflineReadingWindow(expected, iat, exp) || nowSeconds < iat || nowSeconds >= exp
    ) return null;
    return { expiresAt: exp };
  } catch {
    return null;
  }
}
