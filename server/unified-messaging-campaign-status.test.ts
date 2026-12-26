import { describe, expect, it, vi } from "vitest";
import { loadCompleteCampaignStatuses, parseCompleteCampaignRecipientIds, selectCampaignStatusIds, parseCampaignRequestedCount, requireCompleteDispatchBatch, parsePreparedCampaign, planNotificationDispatchBatches } from "./unified-messaging-campaign-status";

describe("complete campaign status aggregation", () => {
  it("reads 500 notifications in five bounded requests", async () => {
    const ids = Array.from({ length: 500 }, (_, i) => 100001 + i);
    const read = vi.fn(async (batch: number[]) => [...batch].reverse().map(id => ({ id, status: id % 2 ? "submitted" : "pending" })));
    const rows = await loadCompleteCampaignStatuses(ids, read);
    expect(read.mock.calls.map(([batch]) => batch.length)).toEqual([100, 100, 100, 100, 100]);
    expect(new Set(rows.map(row => row.id))).toEqual(new Set(ids));
    expect(rows.filter(row => row.status === "submitted")).toHaveLength(250);
    expect(rows.filter(row => row.status === "pending")).toHaveLength(250);
  });
  it("accepts every accounted notification state", async () => {
    const rows = ["pending", "queued", "processing", "submitted", "delivered", "read", "failed", "needs_review"].map((status, i) => ({ id: i + 1, status }));
    expect(await loadCompleteCampaignStatuses(rows.map(row => row.id), async () => rows)).toEqual(rows);
  });
  it("does not issue an empty request", async () => {
    const read = vi.fn(async () => []);
    expect(await loadCompleteCampaignStatuses([], read)).toEqual([]);
    expect(read).not.toHaveBeenCalled();
  });
  it.each([[1, 1], [0], [1.5], [Number.MAX_SAFE_INTEGER + 1]].map(ids => ({ ids })))("rejects invalid identities $ids", async ({ ids }) => {
    const read = vi.fn(async () => []);
    await expect(loadCompleteCampaignStatuses(ids, read)).rejects.toThrow();
    expect(read).not.toHaveBeenCalled();
  });
  it.each([
    null, [],
    [{ id: 1, status: "submitted" }, { id: 1, status: "pending" }],
    [{ id: 1, status: "submitted" }, { id: 3, status: "pending" }],
    [{ id: 1, status: "submitted" }, { id: 2, status: "" }],
    [{ id: 1, status: "submitted" }, { id: 2, status: "pending " }],
    [{ id: 1, status: "submitted" }, { id: 2, status: "unknown" }],
  ].map(rows => ({ rows })))("rejects incomplete or malformed result $rows", async ({ rows }) => {
    await expect(loadCompleteCampaignStatuses([1, 2], async () => rows)).rejects.toThrow();
  });
  it("propagates later batch failure rather than reporting partial success", async () => {
    const ids = Array.from({ length: 101 }, (_, i) => i + 1);
    const read = vi.fn(async (batch: number[]) => {
      if (batch[0] === 101) throw new Error("Read interrupted");
      return batch.map(id => ({ id, status: "pending" }));
    });
    await expect(loadCompleteCampaignStatuses(ids, read)).rejects.toThrow("Read interrupted");
    expect(read).toHaveBeenCalledTimes(2);
  });
});

describe("campaign recipient and resume contract", () => {
  it("validates the stored count and accepts canonical bigint strings", () => {
    expect(parseCompleteCampaignRecipientIds([{ notification_id: "12" }, { notification_id: 15 }], 2)).toEqual([12, 15]);
    expect(parseCompleteCampaignRecipientIds([], 0)).toEqual([]);
  });
  it.each([
    {rows: [], queued: 1}, {rows: null, queued: 0}, {rows: [], queued: null},
    {rows: [{notification_id: 1}, {notification_id: "1"}], queued: 2},
    {rows: [{notification_id: true}], queued: 1},
    {rows: [{notification_id: "01"}], queued: 1},
    {rows: [{notification_id: "9007199254740992"}], queued: 1},
  ])("rejects malformed or incomplete recipient sets %#", ({rows, queued}) => {
    expect(() => parseCompleteCampaignRecipientIds(rows, queued)).toThrow();
  });
  it("selects only the intended current state, never submitted or uncertain rows", () => {
    const rows = ["pending", "failed", "needs_review", "submitted", "processing", "queued", "delivered", "read"]
      .map((status, index) => ({id:index+1, status}));
    expect(selectCampaignStatusIds(rows, "pending")).toEqual([1]);
    expect(selectCampaignStatusIds(rows, "failed")).toEqual([2]);
  });
  it("rejects a noncanonical returned identity rather than coercing it", async () => {
    await expect(loadCompleteCampaignStatuses([1], async () => [{id:true,status:"pending"}])).rejects.toThrow();
  });
});

describe("campaign count and dispatch reconciliation", () => {
  it("requires the persisted requested count to cover every queued recipient", () => {
    expect(parseCampaignRequestedCount(500, 499)).toBe(500);
    expect(parseCampaignRequestedCount(0, 0)).toBe(0);
    for (const value of [null, undefined, "3", 2, 501, 3.5, NaN]) {
      expect(() => parseCampaignRequestedCount(value, 3)).toThrow();
    }
  });
  it("accepts each complete dispatch state, independent of result order", () => {
    const rows = ["submitted", "failed", "skipped", "needs_review"].map((status, i) => ({notificationId:i+1,status})).reverse();
    expect(requireCompleteDispatchBatch([1,2,3,4],rows)).toEqual(rows);
  });
  it.each([
    [],
    [{notificationId:1,status:"submitted"}],
    [{notificationId:1,status:"submitted"},{notificationId:1,status:"failed"}],
    [{notificationId:1,status:"submitted"},{notificationId:3,status:"failed"}],
    [{notificationId:1,status:"submitted"},{notificationId:2,status:"pending"}],
  ].map(rows => ({rows})))("rejects incomplete or inconsistent dispatch results %#", ({rows}) => {
    expect(() => requireCompleteDispatchBatch([1,2],rows)).toThrow();
  });
});

describe("prepared campaign response", () => {
  const row = { campaign_id: "12", requested: 3, queued: 2, replayed: false };
  it("binds one exact RPC row to a usable campaign identity and counts", () => {
    expect(parsePreparedCampaign([row])).toEqual({campaignId:12,requested:3,queued:2,replayed:false});
    expect(parsePreparedCampaign([{...row,queued:0,replayed:true}]).replayed).toBe(true);
  });
  it("does not classify missing or ambiguous preparation responses as new sends", () => {
    for (const data of [null, row, [], [row,row], [{...row,campaign_id:0}], [{...row,campaign_id:"01"}],
      [{...row,replayed:"false"}], [{...row,replayed:null}], [{...row,queued:4}], [{...row,queued:-1}],
      [{...row,requested:0,queued:0}], [{...row,requested:null}]]) {
      expect(() => parsePreparedCampaign(data)).toThrow();
    }
  });
});

describe("whole dispatch plan preflight", () => {
  it("keeps all identities in order and splits a large page into bounded batches", () => {
    const ids=Array.from({length:501},(_,i)=>i+1);
    const batches=planNotificationDispatchBatches(ids);
    expect(batches.map(b=>b.length)).toEqual([50,50,50,50,50,50,50,50,50,50,1]);
    expect(batches.flat()).toEqual(ids);
    expect(planNotificationDispatchBatches([])).toEqual([]);
  });
  it("rejects cross-batch duplicates or late invalid identities before returning any batch", () => {
    const first=Array.from({length:100},(_,i)=>i+1);
    for(const last of [1,50,100,0,-1,1.5,Number.MAX_SAFE_INTEGER+1,NaN]){
      expect(()=>planNotificationDispatchBatches([...first,last])).toThrow("Invalid notification dispatch identities");
    }
  });
});
