import { SignJWT } from "jose";
import {
  OFFLINE_READING_GRANT_AUDIENCE,
  OFFLINE_READING_GRANT_ISSUER,
  OFFLINE_READING_GRANT_MAX_SECONDS,
  OFFLINE_READING_GRANT_SCOPE,
  OFFLINE_READING_GRANT_TYPE,
  type OfflineReadingBinding,
  offlineReadingCycleDeadline,
  validOfflineReadingBinding,
  validOfflineReadingWindow,
} from "../shared/offline-reading-grant";

/**
 * Signing primitive, not an RPC or authorization decision. The future caller
 * must resolve current identity, permission, device and open cycle server-side
 * before providing this binding. Keep the signing key server-only.
 */
export async function signOfflineReadingGrant(
  privateKey: CryptoKey,
  binding: OfflineReadingBinding,
  issuedAt: number,
  expiresAt: number,
): Promise<string> {
  if (privateKey.type !== "private" || !validOfflineReadingBinding(binding) ||
      !validOfflineReadingWindow(binding, issuedAt, expiresAt)) {
    throw new Error("Invalid offline reading grant");
  }
  return new SignJWT({
    scope: OFFLINE_READING_GRANT_SCOPE,
    userPk: binding.userPk,
    tenantId: binding.tenantId,
    siteId: binding.siteId,
    cycleKey: binding.cycleKey,
    cycleStartAt: binding.cycleStartAt,
    cycleEndAt: binding.cycleEndAt,
    deviceId: binding.deviceId,
  })
    .setProtectedHeader({ alg: "ES256", typ: OFFLINE_READING_GRANT_TYPE })
    .setSubject(binding.userId)
    .setIssuer(OFFLINE_READING_GRANT_ISSUER)
    .setAudience(OFFLINE_READING_GRANT_AUDIENCE)
    .setIssuedAt(issuedAt)
    .setExpirationTime(expiresAt)
    .sign(privateKey);
}

/** Call after verifying current access, the active device, and the cycle
 * server-side. entitlementUntil is a server-derived whole-second deadline,
 * or null only when verified policy has no earlier entitlement deadline. */
export async function issueOfflineReadingGrant(
  privateKey: CryptoKey,
  binding: OfflineReadingBinding,
  issuedAt: number,
  entitlementUntil: number | null,
) {
  if (entitlementUntil !== null && !Number.isSafeInteger(entitlementUntil)) {
    throw new Error("Invalid offline reading entitlement deadline");
  }
  const cycleDeadline = offlineReadingCycleDeadline(binding);
  if (cycleDeadline === null) throw new Error("Invalid offline reading cycle");
  const expiresAt = Math.min(
    issuedAt + OFFLINE_READING_GRANT_MAX_SECONDS,
    cycleDeadline,
    entitlementUntil ?? Infinity,
  );
  return { token: await signOfflineReadingGrant(privateKey, binding, issuedAt, expiresAt), expiresAt };
}
