// @vitest-environment jsdom
import { afterEach, expect, it, vi } from "vitest";
import { enqueueCandidateGrantReading, type OfflineReadingPins } from "./offline-reading-grant-candidate";

const mock = vi.hoisted(() => ({ now: 1766120400000, expiresAt: 1766120410, floor: 1766120400, retain: vi.fn() }));
vi.mock("@shared/offline-reading-grant", () => ({
  verifyOfflineReadingGrant: async () => ({ expiresAt: mock.expiresAt }),
}));
vi.mock("@shared/offline-reading-roster", () => ({ verifyOfflineReadingRoster: async () => [4] }));
vi.mock("./offline-field-review-store-candidate", () => ({
  retainPendingFieldReading: mock.retain,
  runFieldReadingStore: async () => mock.floor,
}));
afterEach(() => { vi.restoreAllMocks(); vi.unstubAllGlobals(); mock.retain.mockReset(); mock.floor=Math.floor(mock.now/1000); });

const binding = { userId:"u", userPk:1, tenantId:2, siteId:3, deviceId:"d", cycleKey:"c", cycleStartAt:"start", cycleEndAt:"end" };
const pins = { binding, publicKey:{}, expiresAt:mock.expiresAt, roster:{ ids:[4] } } as unknown as OfflineReadingPins;
const draft = { subscriberId:4, clientOperationId:"a0000000-0000-4000-a000-000000000001", readingValue:"1.23", readingAt:new Date(mock.now).toISOString() };

it.each([
  ["grant", 10_000, 60_000, false],
  ["local session", 6_000, 6_000, false],
  ["neither", 5_999, 6_000, true],
] as const)("does not extend %s while the IndexedDB write is waiting after clock rewind", async (_which, elapsed, leaseDuration, allowed) => {
  vi.stubGlobal("navigator",{ onLine:false });
  const wall = vi.spyOn(Date,"now").mockReturnValue(mock.now);
  const elapsedTime = vi.spyOn(performance,"now").mockReturnValue(1000);
  mock.retain.mockImplementationOnce(async (_scope,_draft,mayWrite:()=>boolean) => {
    wall.mockReturnValue(mock.now-300_000);
    elapsedTime.mockReturnValue(1000+elapsed);
    return mayWrite();
  });
  const result = await enqueueCandidateGrantReading("fixture",pins,draft,{
    stillCurrent:()=>true, leaseExpiresAt:async()=>mock.now+leaseDuration,
  });
  expect(mock.retain).toHaveBeenCalledTimes(1);
  expect(result).toBe(allowed);
});

it.each([
 ["signed grant", 20_000],
 ["local session", 9_500],
] as const)("rebases the pending %s deadline on a higher durable clock floor", async (_which, leaseDuration) => {
 vi.stubGlobal("navigator",{onLine:false});
 vi.spyOn(Date,"now").mockReturnValue(mock.now);
 const monotonic=vi.spyOn(performance,"now").mockReturnValue(1000);
 mock.floor=mock.expiresAt-1;
 mock.retain.mockImplementationOnce(async (_scope,_draft,mayWrite:()=>boolean) => {
  monotonic.mockReturnValue(2000);
  return mayWrite();
 });
 const result=await enqueueCandidateGrantReading("fixture",pins,draft,{
  stillCurrent:()=>true,leaseExpiresAt:async()=>mock.now+leaseDuration,
 });
 expect(mock.retain).toHaveBeenCalledTimes(1);
 expect(result).toBe(false);
});
