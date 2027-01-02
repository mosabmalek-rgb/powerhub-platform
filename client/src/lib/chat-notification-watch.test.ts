import { describe, expect, it, vi } from "vitest";
import { startChatInboxWatch } from "./chat-notification-watch";
import type { ChatInboxNotification } from "./chatReceipts";

const row = (id: number, at = id, read = false): ChatInboxNotification => ({
  id, user_id: 7, tenant_id: 2, conversation_id: 9, message_id: id + 100,
  notification_type: "chat_message", title: "synthetic", body: null,
  created_at: new Date(at * 1000).toISOString(), read_at: read ? new Date().toISOString() : null,
});
const settle = async () => { for (let i = 0; i < 6; i++) await Promise.resolve(); };
function setup(initial: ChatInboxNotification[]) {
  let rows = initial, visible = true, event = () => {}, tick = () => {}, visibility = () => {};
  const load = vi.fn(async () => rows);
  const snapshots = vi.fn(), fresh = vi.fn(), unsub = vi.fn(), cancel = vi.fn(), remove = vi.fn();
  const stop = startChatInboxWatch({
    userId: 7, load, onSnapshot: snapshots, onNew: fresh,
    visible: () => visible,
    subscribe: cb => { event = cb; return unsub; },
    schedule: cb => { tick = cb; return cancel; },
    watchVisibility: cb => { visibility = cb; return remove; },
  });
  return { stop, load, snapshots, fresh, unsub, cancel, remove,
    tick: () => tick(), event: () => event(), show: (value: boolean) => { visible = value; visibility(); },
    setRows: (value: ChatInboxNotification[]) => { rows = value; } };
}
describe("authorized foreground chat inbox updates", () => {
  it("uses polling without a realtime event and deduplicates later broadcast/refresh", async () => {
    const w = setup([row(1)]);
    await settle();
    expect(w.snapshots).toHaveBeenLastCalledWith([row(1)], true);
    expect(w.fresh).not.toHaveBeenCalled();
    w.setRows([row(2),row(1)]); w.tick(); await settle();
    expect(w.fresh).toHaveBeenCalledTimes(1); expect(w.fresh).toHaveBeenCalledWith([row(2)]);
    w.event(); w.tick(); await settle();
    expect(w.fresh).toHaveBeenCalledTimes(1);
    expect(w.snapshots).toHaveBeenLastCalledWith([row(2),row(1)], false);
    w.stop();
  });
  it("skips hidden polling and refreshes on visible", async () => {
    const w = setup([]);
    await settle();
    w.show(false); w.setRows([row(3)]); w.tick(); w.event(); await settle();
    expect(w.load).toHaveBeenCalledTimes(1);
    w.show(true); await settle();
    expect(w.fresh).toHaveBeenCalledTimes(1); expect(w.fresh).toHaveBeenCalledWith([row(3)]);
    w.stop();
  });
  it("does not turn a failed read into zero or replay the baseline", async () => {
    const w = setup([row(1)]);
    await settle();
    w.load.mockRejectedValueOnce(new Error("synthetic failure"));
    w.tick(); await settle(); expect(w.snapshots).toHaveBeenCalledTimes(1);
    w.setRows([row(2), row(1)]); w.tick(); await settle();
    expect(w.fresh).toHaveBeenCalledTimes(1); expect(w.fresh).toHaveBeenCalledWith([row(2)]);
    w.stop();
  });
  it("does not alert on older rows reappearing or already-read rows", async () => {
    const w = setup([row(9)]);
    await settle();
    const newerRead = row(10,10,true), older = row(1);
    w.setRows([newerRead, row(9), older]); w.event(); await settle();
    expect(w.fresh).not.toHaveBeenCalled();
    w.setRows([row(11),newerRead,older]); w.tick(); await settle();
    expect(w.fresh).toHaveBeenCalledTimes(1); expect(w.fresh).toHaveBeenCalledWith([row(11)]);
    w.stop();
  });
  it("does not publish rows outside the exact requested user scope", async () => {
    const w = setup([{...row(1),user_id: 8}]);
    await settle();
    expect(w.snapshots).not.toHaveBeenCalled(); expect(w.fresh).not.toHaveBeenCalled();
    w.setRows([row(2)]); w.tick(); await settle();
    expect(w.snapshots).toHaveBeenCalledTimes(1); expect(w.snapshots).toHaveBeenCalledWith([row(2)], true);
    w.stop();
  });
  it("bounds overlap and discards an in-flight reply after cleanup", async () => {
    const w = setup([row(1)]);
    await settle();
    let resolve: (rows: ChatInboxNotification[]) => void = () => {};
    w.load.mockImplementationOnce(() => new Promise<ChatInboxNotification[]>(done => { resolve = done; }));
    w.event(); w.tick(); w.event(); await settle();
    expect(w.load).toHaveBeenCalledTimes(2);
    w.stop(); resolve([row(2)]); await settle();
    w.tick(); w.event(); await settle();
    expect(w.snapshots).toHaveBeenCalledTimes(1); expect(w.fresh).not.toHaveBeenCalled();
    expect(w.unsub).toHaveBeenCalledTimes(1); expect(w.cancel).toHaveBeenCalledTimes(1); expect(w.remove).toHaveBeenCalledTimes(1);
  });
  it("coalesces a burst to one trailing read and reports only later new rows", async () => {
    const w = setup([row(1)]); await settle();
    let resolve: (rows: ChatInboxNotification[]) => void = () => {};
    w.load.mockImplementationOnce(() => new Promise<ChatInboxNotification[]>(done => { resolve = done; }));
    w.event(); w.tick(); w.event(); await settle();
    w.setRows([row(3), row(2),row(1)]); resolve([row(2), row(1)]); await settle();
    expect(w.load).toHaveBeenCalledTimes(3);
    expect(w.fresh.mock.calls).toEqual([[[row(2)]], [[row(3)]]]);
    w.stop();
  });
});
