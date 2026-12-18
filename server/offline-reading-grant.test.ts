import { decodeJwt, generateKeyPair, SignJWT } from "jose";
import { beforeAll, describe, expect, it } from "vitest";
import {
  OFFLINE_READING_GRANT_AUDIENCE,
  OFFLINE_READING_GRANT_MAX_SECONDS,
  OFFLINE_READING_GRANT_TYPE,
  verifyOfflineReadingGrant,
} from "../shared/offline-reading-grant";
import { signOfflineReadingGrant } from "./offline-reading-grant";

const scope = {
  userId: "16135613-d524-4dd0-a5b3-b88dea8739c0",
  deviceId: "ff38dc28-6714-4cde-b305-599048d68603",
  tenantId: 1, siteId: 2, cycleId: 3,
};
const start = 1_800_000_000;
const end = start + OFFLINE_READING_GRANT_MAX_SECONDS;
let keys: Awaited<ReturnType<typeof generateKeyPair>>;
let token: string;

describe("server-signed offline reading queue grant", () => {
  beforeAll(async () => {
    keys = await generateKeyPair("ES256");
    token = await signOfflineReadingGrant(keys.privateKey, scope, start, end);
  });

  it("accepts only the verified scope within its exact 48-hour window", async () => {
    for (const now of [start, end - 1]) {
      expect(await verifyOfflineReadingGrant(token, keys.publicKey, scope, now))
        .toEqual({ expiresAt: end });
    }
    for (const now of [start - 1, end, end + 1, NaN]) {
      expect(await verifyOfflineReadingGrant(token, keys.publicKey, scope, now)).toBeNull();
    }
  });

  it("does not transfer across identity, organization, branch, device or cycle", async () => {
    for (const change of [
      { userId: scope.deviceId }, { deviceId: scope.userId },
      { tenantId: 10 }, { siteId: 20 }, { cycleId: 30 },
    ]) {
      expect(await verifyOfflineReadingGrant(token, keys.publicKey, {...scope, ...change}, start)).toBeNull();
    }
  });

  it("does not accept another signing key, malformed tokens, or widened signed claims", async () => {
    const other = await generateKeyPair("ES256");
    expect(await verifyOfflineReadingGrant(token, other.publicKey, scope, start)).toBeNull();
    expect(await verifyOfflineReadingGrant("malformed", keys.publicKey, scope, start)).toBeNull();
    const claims = decodeJwt(token);
    for (const change of [
      { aud: [OFFLINE_READING_GRANT_AUDIENCE, "general-workspace"] },
      { exp: end + 1 },
      { scope: "manage-payments" },
      { permissions: ["manageMessaging"] },
    ]) {
      const signed = await new SignJWT({ ...claims, ...change })
        .setProtectedHeader({ alg: "ES256", typ: OFFLINE_READING_GRANT_TYPE }).sign(keys.privateKey);
      expect(await verifyOfflineReadingGrant(signed, keys.publicKey, scope, start)).toBeNull();
    }
  });

  it("will not issue for missing physical scope or invalid validity bounds", async () => {
    await expect(signOfflineReadingGrant(keys.privateKey, {...scope, siteId: 0}, start, end)).rejects.toThrow();
    await expect(signOfflineReadingGrant(keys.privateKey, scope, start, end + 1)).rejects.toThrow();
    await expect(signOfflineReadingGrant(keys.privateKey, scope, start, start)).rejects.toThrow();
  });
});
