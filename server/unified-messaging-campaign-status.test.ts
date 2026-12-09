import { describe, expect, it, vi } from "vitest";
import { loadCompleteCampaignStatuses } from "./unified-messaging-campaign-status";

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
