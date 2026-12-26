import { generateKeyPair } from "jose";
import { describe, expect, it } from "vitest";
import {
  OFFLINE_READING_ROSTER_LIMIT,
  signOfflineReadingRoster,
  verifyOfflineReadingRoster,
} from "../shared/offline-reading-roster";

describe("signed candidate offline roster", () => {
  it("accepts the exact ordered IDs, not added, removed, replaced or reordered IDs", async () => {
    const { privateKey, publicKey } = await generateKeyPair("ES256");
    const source = [2, 10, 50];
    const roster = await signOfflineReadingRoster(privateKey, "grant-a", source);
    source.push(200);
    expect(await verifyOfflineReadingRoster(publicKey, "grant-a", roster)).toEqual([2, 10, 50]);
    for (const ids of [[2, 10, 50, 200], [2, 10], [2, 10, 51], [10, 2, 50]]) {
      expect(await verifyOfflineReadingRoster(publicKey, "grant-a", { ...roster, ids })).toBeNull();
    }
  });

  it("rejects a different grant, key or malformed signature; empty rosters grant no membership", async () => {
    const { privateKey, publicKey } = await generateKeyPair("ES256");
    const other = await generateKeyPair("ES256");
    const roster = await signOfflineReadingRoster(privateKey, "grant-a", []);
    expect(await verifyOfflineReadingRoster(publicKey, "grant-a", roster)).toEqual([]);
    expect(await verifyOfflineReadingRoster(publicKey, "grant-b", roster)).toBeNull();
    expect(await verifyOfflineReadingRoster(other.publicKey, "grant-a", roster)).toBeNull();
    expect(await verifyOfflineReadingRoster(publicKey, "grant-a", { ...roster, signature: "0".repeat(128) })).toBeNull();
    expect(await verifyOfflineReadingRoster(publicKey, "grant-a", { ...roster, signature: roster.signature + "\n" })).toBeNull();
  });

  it("fails closed on oversized rosters, holes, duplicates and unsafe IDs", async () => {
    const { privateKey } = await generateKeyPair("ES256");
    for (const ids of [
      Array.from({ length: OFFLINE_READING_ROSTER_LIMIT + 1 }, (_, i) => i + 1),
      [1, , 3] as number[], [1, 1], [0], [NaN], [1.5], [Number.MAX_SAFE_INTEGER + 1],
    ]) {
      await expect(signOfflineReadingRoster(privateKey, "grant-a", ids)).rejects.toThrow(/invalid/i);
    }
  });
});
