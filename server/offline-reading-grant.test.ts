import { decodeJwt, generateKeyPair, SignJWT } from "jose";
import { beforeAll, describe, expect, it } from "vitest";
import {
  OFFLINE_READING_GRANT_AUDIENCE,
  OFFLINE_READING_GRANT_MAX_SECONDS,
  OFFLINE_READING_GRANT_TYPE,
  verifyOfflineReadingGrant,
} from "../shared/offline-reading-grant";
import { issueOfflineReadingGrant, signOfflineReadingGrant } from "./offline-reading-grant";

const start = 1_800_000_000;
const end = start + OFFLINE_READING_GRANT_MAX_SECONDS;
const at = (seconds: number) => new Date(seconds * 1000).toISOString();
const scope = {
  userId: "16135613-d524-4dd0-a5b3-b88dea8739c0",
  deviceId: "ff38dc28-6714-4cde-b305-599048d68603",
  userPk: 42, tenantId: 1, siteId: 2,
  cycleKey: "MONTHLY:2027-01-01",
  cycleStartAt: at(start - 60),
  cycleEndAt: at(end + 3600),
};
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
      { userId: scope.deviceId }, { userPk: scope.userPk + 1 }, { deviceId: scope.userId },
      { tenantId: 10 }, { siteId: 20 }, { cycleKey: "MONTHLY:2027-02-01" },
      { cycleStartAt: at(start - 30) }, { cycleEndAt: at(end + 1800) },
    ]) {
      expect(await verifyOfflineReadingGrant(token, keys.publicKey, {...scope, ...change}, start)).toBeNull();
    }
  });

  it("does not accept another signing key, malformed tokens, or widened signed claims", async () => {
    const other = await generateKeyPair("ES256");
    expect(await verifyOfflineReadingGrant(token, other.publicKey, scope, start)).toBeNull();
    expect(await verifyOfflineReadingGrant("malformed", keys.publicKey, scope, start)).toBeNull();
    const claims = decodeJwt(token);
    expect(claims.userPk).toBe(scope.userPk);
    const { userPk: omitted, ...withoutNumericIdentity } = claims;
    const priorVersion = await new SignJWT(withoutNumericIdentity)
      .setProtectedHeader({ alg: "ES256", typ: "powerhub-offline-reading+jwt" }).sign(keys.privateKey);
    expect(await verifyOfflineReadingGrant(priorVersion, keys.publicKey, scope, start)).toBeNull();
    const missingCurrentClaim = await new SignJWT(withoutNumericIdentity)
      .setProtectedHeader({ alg: "ES256", typ: OFFLINE_READING_GRANT_TYPE }).sign(keys.privateKey);
    expect(await verifyOfflineReadingGrant(missingCurrentClaim, keys.publicKey, scope, start)).toBeNull();
    for (const change of [
      { aud: [OFFLINE_READING_GRANT_AUDIENCE, "general-workspace"] },
      { exp: end + 1 },
      { cycleKey: "MONTHLY:2027-02-01" },
      { scope: "manage-payments" },
      { userPk: String(scope.userPk) },
      { permissions: ["manageMessaging"] },
    ]) {
      const signed = await new SignJWT({ ...claims, ...change })
        .setProtectedHeader({ alg: "ES256", typ: OFFLINE_READING_GRANT_TYPE }).sign(keys.privateKey);
      expect(await verifyOfflineReadingGrant(signed, keys.publicKey, scope, start)).toBeNull();
    }
  });

  it("caps expiry by the exact cycle boundaries and the entitlement deadline", async () => {
    const nearEnd = {
      ...scope,
      cycleEndAt: at(start + 60).replace(".000Z", ".999999Z"),
    };
    const narrowed = await issueOfflineReadingGrant(keys.privateKey, nearEnd, start, null);
    expect(narrowed.expiresAt).toBe(start + 60);
    expect(await verifyOfflineReadingGrant(narrowed.token, keys.publicKey, nearEnd, start + 59))
      .toEqual({ expiresAt: start + 60 });
    expect(await verifyOfflineReadingGrant(narrowed.token, keys.publicKey, nearEnd, start + 60)).toBeNull();
    await expect(signOfflineReadingGrant(keys.privateKey, nearEnd, start, start + 61)).rejects.toThrow();
    const signedButBeyondCycle = await new SignJWT({ ...decodeJwt(narrowed.token), exp: start + 61 })
      .setProtectedHeader({ alg: "ES256", typ: OFFLINE_READING_GRANT_TYPE }).sign(keys.privateKey);
    expect(await verifyOfflineReadingGrant(signedButBeyondCycle, keys.publicKey, nearEnd, start)).toBeNull();

    const wider = await issueOfflineReadingGrant(keys.privateKey, scope, start, null);
    expect(wider.expiresAt).toBe(end);
    const entitlement = await issueOfflineReadingGrant(keys.privateKey, scope, start, start + 20);
    expect(entitlement.expiresAt).toBe(start + 20);
    for (const deadline of [start, start - 1, NaN, start + 0.5]) {
      await expect(issueOfflineReadingGrant(keys.privateKey, scope, start, deadline)).rejects.toThrow();
    }
    for (const invalid of [
      { cycleKey: "3" }, { cycleKey: scope.cycleKey + "\n" }, { cycleStartAt: at(start + 1) },
      { cycleStartAt: at(start).replace(".000Z", ".000001Z") },
      { cycleEndAt: "not-a-cycle" }, { cycleEndAt: at(start - 1) },
    ]) {
      await expect(issueOfflineReadingGrant(keys.privateKey, {...scope, ...invalid}, start, null))
        .rejects.toThrow();
    }
  });

  it("will not issue for missing physical scope or invalid validity bounds", async () => {
    await expect(signOfflineReadingGrant(keys.privateKey, {...scope, siteId: 0}, start, end)).rejects.toThrow();
    await expect(signOfflineReadingGrant(keys.privateKey, scope, start, end + 1)).rejects.toThrow();
    await expect(signOfflineReadingGrant(keys.privateKey, scope, start, start)).rejects.toThrow();
  });
});
