import { generateKeyPair } from "jose";
import { beforeAll, describe, expect, it, vi } from "vitest";
import { verifyOfflineReadingGrant } from "../shared/offline-reading-grant";
import { issueOfflineReadingCandidate } from "./offline-reading-issuer-candidate";

const t = 1_800_000_000;
const at = (s: number) => new Date(s * 1000).toISOString();
const identity = { userPk: 10, userId: "11111111-1111-4111-8111-111111111111" };
const device = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";
const other = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb";
const site = 16;
const cycle = { cycle_key: "MONTHLY:2027-01-01", cycle_start_at: at(t - 1),
  cycle_end_at: at(t + 50).replace(".000Z", ".999999Z") };
let keys: Awaited<ReturnType<typeof generateKeyPair>>;
beforeAll(async () => { keys = await generateKeyPair("ES256"); });

function fixture() {
  const now = vi.fn(() => t);
  const resolveEntitlement = vi.fn(async (_user: number, _site: number): Promise<
    { tenantId: number; siteId: number; entitlementUntil: number } | null
  > => ({ tenantId: 5, siteId: site, entitlementUntil: t + 100 }));
  const resolveCycle = vi.fn(async (_tenant: number, _site: number, _at: string): Promise<unknown> => [cycle]);
  const reserve = vi.fn(async (fence: { userId: string; deviceId: string; expiresAt: number }): Promise<
    { userId: string; deviceId: string; reservedUntil: number } | null
  > => ({ userId: fence.userId, deviceId: fence.deviceId, reservedUntil: fence.expiresAt }));
  const deps = { now, resolveEntitlement, resolveCycle, reserve };
  return { ...deps, issue: () => issueOfflineReadingCandidate(identity, device, site, keys.privateKey, deps) };
}

describe("disposable offline reading issuance composition", () => {
  it("waits for the committed device fence and signs only the server-derived scope and deadline", async () => {
    const f = fixture();
    let commit!: () => void;
    const held = new Promise<void>(resolve => { commit = resolve; });
    f.reserve.mockImplementation(async f => {
      await held;
      return { userId: f.userId, deviceId: f.deviceId, reservedUntil: f.expiresAt + 30 };
    });
    const result = f.issue();
    let completed = false;
    void result.then(() => { completed = true; });
    await vi.waitFor(() => expect(f.reserve).toHaveBeenCalledOnce());
    expect(completed).toBe(false);
    expect(f.resolveEntitlement).toHaveBeenCalledWith(10, site);
    expect(f.resolveCycle).toHaveBeenCalledWith(5, site, at(t));
    expect(f.reserve).toHaveBeenCalledWith({ userId: identity.userId, deviceId: device, issuedAt: t, expiresAt: t + 50 });
    commit();
    const issued = await result;
    expect(issued?.binding).toEqual({ userId: identity.userId, userPk: identity.userPk, deviceId: device, tenantId: 5, siteId: site,
      cycleKey: cycle.cycle_key, cycleStartAt: cycle.cycle_start_at, cycleEndAt: cycle.cycle_end_at });
    expect(await verifyOfflineReadingGrant(issued!.token, keys.publicKey, issued!.binding, t + 49))
      .toEqual({ expiresAt: t + 50 });
    expect(await verifyOfflineReadingGrant(issued!.token, keys.publicKey, issued!.binding, t + 50)).toBeNull();
  });

  it("stops before reservation when identity, branch, entitlement, or canonical cycle is not usable", async () => {
    const f = fixture();
    expect(await issueOfflineReadingCandidate(null, device, site, keys.privateKey, f)).toBeNull();
    expect(await issueOfflineReadingCandidate(identity, device + "\n", site, keys.privateKey, f)).toBeNull();
    expect(f.resolveEntitlement).not.toHaveBeenCalled();
    for (const access of [null, { tenantId: 5, siteId: 99, entitlementUntil: t + 100 },
      { tenantId: 5, siteId: site, entitlementUntil: t }]) {
      f.resolveEntitlement.mockResolvedValueOnce(access);
      expect(await f.issue()).toBeNull();
    }
    expect(f.resolveCycle).not.toHaveBeenCalled();
    for (const data of [[cycle, cycle], [{ ...cycle, cycle_start_at: at(t + 1) }], [{ ...cycle, cycle_key: "unverified" }]]) {
      f.resolveCycle.mockResolvedValueOnce(data);
      expect(await f.issue()).toBeNull();
    }
    expect(f.reserve).not.toHaveBeenCalled();
  });

  it("does not reserve a device if roster preparation fails or consumes the grant window", async () => {
    const f = fixture();
    const prepare = vi.fn(async () => false);
    const issue = () => issueOfflineReadingCandidate(identity, device, site, keys.privateKey, { ...f, prepare });
    expect(await issue()).toBeNull();
    expect(f.reserve).not.toHaveBeenCalled();
    prepare.mockRejectedValueOnce(new Error("roster read unavailable"));
    await expect(issue()).rejects.toThrow("roster read unavailable");
    expect(f.reserve).not.toHaveBeenCalled();
    prepare.mockImplementationOnce(async () => { f.now.mockReturnValue(t + 50); return true; });
    expect(await issue()).toBeNull();
    expect(f.reserve).not.toHaveBeenCalled();

    f.now.mockReturnValue(t);
    prepare.mockImplementationOnce(async () => {
      expect(f.reserve).not.toHaveBeenCalled();
      return true;
    });
    expect((await issue())?.binding.siteId).toBe(site);
    expect(f.reserve).toHaveBeenCalledOnce();
    expect(prepare).toHaveBeenCalledWith(expect.objectContaining({ userPk: identity.userPk, siteId: site }));
  });

  it("rejects device conflicts, partial or wrong receipts and failure to confirm commit", async () => {
    const f = fixture();
    for (const receipt of [null,
      { userId: identity.userId, deviceId: other, reservedUntil: t + 50 },
      { userId: other, deviceId: device, reservedUntil: t + 50 },
      { userId: identity.userId, deviceId: device, reservedUntil: t + 49 }]) {
      f.reserve.mockResolvedValueOnce(receipt);
      expect(await f.issue()).toBeNull();
    }
    f.reserve.mockRejectedValueOnce(new Error("database commit outcome unknown"));
    await expect(f.issue()).rejects.toThrow("database commit outcome unknown");
  });

  it("returns no grant if time rewinds or the effective window expires before or after reservation", async () => {
    for (const sequence of [[t, t - 1], [t, t, t + 50], [t, t, t + 1, t],
      [t, t, t, t + 50], [t, t, t, t, t + 50]]) {
      const f = fixture();
      for (const value of sequence) f.now.mockReturnValueOnce(value);
      expect(await f.issue()).toBeNull();
      if (sequence.length <= 3) expect(f.reserve).not.toHaveBeenCalled();
    }
  });

  it("never extends a shorter entitlement to the cycle or reservation deadline", async () => {
    const f = fixture();
    f.resolveEntitlement.mockResolvedValueOnce({ tenantId: 5, siteId: site, entitlementUntil: t + 10 });
    const issued = await f.issue();
    expect(issued?.expiresAt).toBe(t + 10);
    expect(f.reserve).toHaveBeenCalledWith(expect.objectContaining({ expiresAt: t + 10 }));
  });
});
