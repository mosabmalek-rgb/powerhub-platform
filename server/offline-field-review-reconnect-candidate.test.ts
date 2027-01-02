import { describe, expect, it, vi } from "vitest";
import { generateKeyPair } from "jose";
import { signOfflineReadingGrant } from "./offline-reading-grant";
import { signOfflineReadingRoster } from "../shared/offline-reading-roster";
import { offlineFieldReviewDraft, reconnectFieldReviewCandidate } from "./offline-field-review-reconnect-candidate";

const time = 1_800_000_000;
const at = (s: number) => new Date(s * 1000).toISOString();
const binding = {
  userId: "16135613-d524-4dd0-a5b3-b88dea8739c0", deviceId: "ff38dc28-6714-4cde-b305-599048d68603",
  userPk: 42, tenantId: 9, siteId: 11, cycleKey: "MONTHLY:2027-01-01",
  cycleStartAt: at(time-100), cycleEndAt: at(time+120),
};
const draft = { siteId: 11, subscriberId: 123, readingValue: "8.52", readingAt: at(time-1),
  clientOperationId: "3d5a9b8d-c675-4435-8263-3eae80c2d465" };

async function setup() {
  const keys = await generateKeyPair("ES256");
  const expiresAt = time + 90;
  const token = await signOfflineReadingGrant(keys.privateKey, binding, time-10, expiresAt);
  const roster = await signOfflineReadingRoster(keys.privateKey, token, [123]);
  const grant = { token, binding, expiresAt, roster };
  const deps = { key: keys.publicKey, now: vi.fn(() => time),
    resolveEntitlement: vi.fn(async () => ({ tenantId: 9, siteId: 11, entitlementUntil: time+100 })),
    resolveCycle: vi.fn(async () => ({ key: binding.cycleKey, startAt: binding.cycleStartAt, endAt: binding.cycleEndAt })),
    writePendingReview: vi.fn(async () => ({ id: 31, status: "pending_review", replayed: false })) };
  return { grant, deps, keys };
}

describe("disposable field-review reconnect contract", () => {
  it("routes only the authorized draft through the review writer", async () => {
    const { grant, deps } = await setup();
    await expect(reconnectFieldReviewCandidate(binding, draft, grant, deps))
      .resolves.toEqual({ ...draft, readingId: 31, status: "pending_review", replayed: false });
    expect(deps.writePendingReview).toHaveBeenCalledExactlyOnceWith({ tenantId: 9, siteId: 11, userPk: 42 }, draft);
    expect(offlineFieldReviewDraft.safeParse({ ...draft, offlineInvoiceNumberClaim: {} }).success).toBe(false);
  });

  it("does not let an old grant replace current tenant, device, roster, expiry, or cycle checks", async () => {
    const { grant, deps } = await setup();
    for (const [actor, input] of [
      [{ ...binding, userPk: 41 }, draft], [{ ...binding, deviceId: binding.userId }, draft],
      [binding, { ...draft, subscriberId: 124 }], [binding, { ...draft, siteId: 12 }],
      [binding, { ...draft, readingAt: at(time-11) }],
    ] as const) await expect(reconnectFieldReviewCandidate(actor, input, grant, deps)).rejects.toMatchObject({ code: "FORBIDDEN" });
    deps.resolveEntitlement.mockResolvedValueOnce({ tenantId: 8, siteId: 11, entitlementUntil: time+100 });
    await expect(reconnectFieldReviewCandidate(binding,draft,grant,deps)).rejects.toMatchObject({ code: "FORBIDDEN" });
    deps.resolveCycle.mockResolvedValueOnce({ key: "MONTHLY:2027-02-01", startAt: binding.cycleStartAt, endAt: binding.cycleEndAt });
    await expect(reconnectFieldReviewCandidate(binding,draft,grant,deps)).rejects.toMatchObject({ code: "PRECONDITION_FAILED" });
    deps.now.mockReturnValueOnce(time).mockReturnValueOnce(grant.expiresAt);
    await expect(reconnectFieldReviewCandidate(binding,draft,grant,deps)).rejects.toMatchObject({ code: "PRECONDITION_FAILED" });
    expect(deps.writePendingReview).not.toHaveBeenCalled();
  });

  it("does not acknowledge an unexpected approval; permits an exact replay of an already reviewed reading", async () => {
    const { grant, deps } = await setup();
    deps.writePendingReview.mockResolvedValueOnce({ id: 31, status: "approved", replayed: false });
    await expect(reconnectFieldReviewCandidate(binding,draft,grant,deps)).rejects.toMatchObject({ code: "SERVICE_UNAVAILABLE" });
    deps.writePendingReview.mockResolvedValueOnce({ id: 31, status: "approved", replayed: true });
    await expect(reconnectFieldReviewCandidate(binding,draft,grant,deps)).resolves.toEqual({ ...draft, readingId: 31, status: "approved", replayed: true });
  });
});

it("rejects unparsed or widened drafts and invalid clock or entitlement before any database write",async()=>{
 const {grant,deps}=await setup();
 for(const input of [{...draft,readingValue:"-1"},{...draft,readingValue:"1.234"},{...draft,offlineInvoiceNumberClaim:{}},{...draft,clientOperationId:"invalid"}]){
  await expect(reconnectFieldReviewCandidate(binding,input,grant,deps)).rejects.toMatchObject({code:"BAD_REQUEST"});
 }
 deps.now.mockReturnValueOnce(NaN);
 await expect(reconnectFieldReviewCandidate(binding,draft,grant,deps)).rejects.toMatchObject({code:"BAD_REQUEST"});
 deps.resolveEntitlement.mockResolvedValueOnce({tenantId:9,siteId:11,entitlementUntil:NaN});
 await expect(reconnectFieldReviewCandidate(binding,draft,grant,deps)).rejects.toMatchObject({code:"FORBIDDEN"});
 expect(deps.writePendingReview).not.toHaveBeenCalled();
});

describe("explicit expired draft recovery",()=>{
 async function recoverySetup(){
  const {grant,deps,keys}=await setup();
  const current=grant.expiresAt+2;
  deps.now.mockReturnValue(current);
  const expiresAt=time+119;
  const token=await signOfflineReadingGrant(keys.privateKey,binding,current-1,expiresAt);
  const roster=await signOfflineReadingRoster(keys.privateKey,token,[123]);
  return {grant,deps,keys,current,fresh:{token,binding,expiresAt,roster}};
 }
 it("requires current authorization and preserves the historical capture and operation",async()=>{
  const {grant,deps,fresh}=await recoverySetup();
  await expect(reconnectFieldReviewCandidate(binding,draft,grant,deps)).rejects.toMatchObject({code:"FORBIDDEN"});
  expect(deps.writePendingReview).not.toHaveBeenCalled();
  await expect(reconnectFieldReviewCandidate(binding,draft,grant,deps,fresh)).resolves.toEqual({...draft,readingId:31,status:"pending_review",replayed:false});
  expect(deps.writePendingReview).toHaveBeenCalledExactlyOnceWith({tenantId:9,siteId:11,userPk:42},draft);
 });
 it("rejects recovery with old, mismatched, forged, unassigned or expired fresh grant",async()=>{
  const {grant,deps,keys,current,fresh}=await recoverySetup();
  const wrongRoster=await signOfflineReadingRoster(keys.privateKey,fresh.token,[124]);
  const overlapToken=await signOfflineReadingGrant(keys.privateKey,binding,grant.expiresAt-1,fresh.expiresAt);
  const overlap={...fresh,token:overlapToken,roster:await signOfflineReadingRoster(keys.privateKey,overlapToken,[123])};
  for(const bad of [grant,overlap,{...fresh,token:grant.token},{...fresh,expiresAt:fresh.expiresAt+1},
   {...fresh,binding:{...binding,deviceId:binding.userId}},{...fresh,binding:{...binding,tenantId:8}},
   {...fresh,binding:{...binding,cycleKey:"MONTHLY:2027-02-01"}},{...fresh,roster:wrongRoster}]){
   await expect(reconnectFieldReviewCandidate(binding,draft,grant,deps,bad)).rejects.toMatchObject({code:"FORBIDDEN"});
  }
  deps.now.mockReturnValue(fresh.expiresAt);
  await expect(reconnectFieldReviewCandidate(binding,draft,grant,deps,fresh)).rejects.toMatchObject({code:"FORBIDDEN"});
  deps.now.mockReturnValue(current);
  await expect(reconnectFieldReviewCandidate(binding,{...draft,readingAt:at(grant.expiresAt)},grant,deps,fresh)).rejects.toMatchObject({code:"FORBIDDEN"});
  expect(deps.writePendingReview).not.toHaveBeenCalled();
 });
 it("rejects changed entitlement, cycle or expiry during recovery",async()=>{
  const {grant,deps,fresh,current}=await recoverySetup();
  deps.resolveEntitlement.mockResolvedValueOnce({tenantId:8,siteId:11,entitlementUntil:time+100});
  await expect(reconnectFieldReviewCandidate(binding,draft,grant,deps,fresh)).rejects.toMatchObject({code:"FORBIDDEN"});
  deps.resolveCycle.mockResolvedValueOnce({key:"MONTHLY:2027-02-01",startAt:binding.cycleStartAt,endAt:binding.cycleEndAt});
  await expect(reconnectFieldReviewCandidate(binding,draft,grant,deps,fresh)).rejects.toMatchObject({code:"PRECONDITION_FAILED"});
  deps.now.mockReturnValueOnce(current).mockReturnValueOnce(fresh.expiresAt);
  await expect(reconnectFieldReviewCandidate(binding,draft,grant,deps,fresh)).rejects.toMatchObject({code:"PRECONDITION_FAILED"});
  expect(deps.writePendingReview).not.toHaveBeenCalled();
 });
});
