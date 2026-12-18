import { jwtVerify } from "jose";

export const OFFLINE_READING_GRANT_MAX_SECONDS = 48 * 60 * 60;
export const OFFLINE_READING_GRANT_ISSUER = "powerhub";
export const OFFLINE_READING_GRANT_AUDIENCE = "powerhub-browser-readings";
export const OFFLINE_READING_GRANT_TYPE = "powerhub-offline-reading+jwt";
export const OFFLINE_READING_GRANT_SCOPE = "queue-meter-reading";

export type OfflineReadingBinding = Readonly<{
  userId: string;
  tenantId: number;
  siteId: number;
  deviceId: string;
  cycleId: number;
}>;

const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const positiveInteger = (value: number) => Number.isSafeInteger(value) && value > 0;

export function validOfflineReadingBinding(binding: OfflineReadingBinding) {
  return typeof binding.userId === "string" && uuid.test(binding.userId) &&
    typeof binding.deviceId === "string" && uuid.test(binding.deviceId) &&
    positiveInteger(binding.tenantId) && positiveInteger(binding.siteId) &&
    positiveInteger(binding.cycleId);
}

export function validOfflineReadingWindow(issuedAt: number, expiresAt: number) {
  return positiveInteger(issuedAt) && positiveInteger(expiresAt) &&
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
      publicKey.type !== "public" || token.length > 2048) return null;
  try {
    const { payload, protectedHeader } = await jwtVerify(token, publicKey, {
      algorithms: ["ES256"],
      typ: OFFLINE_READING_GRANT_TYPE,
      issuer: OFFLINE_READING_GRANT_ISSUER,
      audience: OFFLINE_READING_GRANT_AUDIENCE,
      subject: expected.userId,
      currentDate: new Date(nowSeconds * 1000),
      requiredClaims: ["iat", "exp", "scope", "tenantId", "siteId", "deviceId", "cycleId"],
    });
    const { iat, exp } = payload;
    if (
      Object.keys(protectedHeader).sort().join(",") !== "alg,typ" ||
      Object.keys(payload).sort().join(",") !== "aud,cycleId,deviceId,exp,iat,iss,scope,siteId,sub,tenantId" ||
      payload.aud !== OFFLINE_READING_GRANT_AUDIENCE || payload.scope !== OFFLINE_READING_GRANT_SCOPE ||
      payload.tenantId !== expected.tenantId || payload.siteId !== expected.siteId ||
      payload.deviceId !== expected.deviceId || payload.cycleId !== expected.cycleId ||
      typeof iat !== "number" || typeof exp !== "number" ||
      !validOfflineReadingWindow(iat, exp) || nowSeconds < iat || nowSeconds >= exp
    ) return null;
    return { expiresAt: exp };
  } catch {
    return null;
  }
}
