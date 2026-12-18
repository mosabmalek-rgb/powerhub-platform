import { SignJWT } from "jose";
import {
  OFFLINE_READING_GRANT_AUDIENCE,
  OFFLINE_READING_GRANT_ISSUER,
  OFFLINE_READING_GRANT_SCOPE,
  OFFLINE_READING_GRANT_TYPE,
  type OfflineReadingBinding,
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
      !validOfflineReadingWindow(issuedAt, expiresAt)) {
    throw new Error("Invalid offline reading grant");
  }
  return new SignJWT({
    scope: OFFLINE_READING_GRANT_SCOPE,
    tenantId: binding.tenantId,
    siteId: binding.siteId,
    cycleId: binding.cycleId,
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
