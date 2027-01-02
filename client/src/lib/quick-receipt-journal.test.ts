import { describe, expect, it, vi } from "vitest";
import { createQuickReceiptJournal } from "./quick-receipt-journal";

const A = "abcdef12-3456-7890-abcd-ef1234567890";
const B = "abcdef12-3456-7890-abcd-ef1234567891";
const alive = () => true;
const confirmed = async () => ({ state: "confirmed" });
function fixture() {
  const rows = new Map<string, string>();
  const storage = {
    getItem: (key: string) => rows.get(key) ?? null,
    setItem: (key: string, value: string) => { rows.set(key, value); },
    removeItem: (key: string) => { rows.delete(key); },
  };
  return { storage, rows, open: (actor = 1, site = 2) => createQuickReceiptJournal(storage, actor, site) };
}

describe("candidate same-tab receipt journal", () => {
  it("keeps only the original UUID after reload and isolates actor and branch", () => {
    const { rows, open } = fixture();
    expect(open().stage(A)).toBe(true);
    expect([...rows.values()]).toEqual([A]);
    expect(open().read()).toEqual({ state: "pending", operationId: A });
    expect(open().stage(B)).toBe(false);
    expect(open(7).read()).toEqual({ state: "empty" });
    expect(open(1, 7).read()).toEqual({ state: "empty" });
  });

  it("blocks malformed input and writes it cannot verify", () => {
    const { storage, open } = fixture();
    expect(() => open(0)).toThrow();
    expect(open().stage(A.toUpperCase())).toBe(false);
    const unavailable = createQuickReceiptJournal({ ...storage, getItem: () => { throw Error("denied"); } }, 1, 2);
    expect(unavailable.read()).toEqual({ state: "unavailable" });
    expect(unavailable.stage(A)).toBe(false);
    expect(createQuickReceiptJournal({ ...storage, setItem: () => {} }, 1, 2).stage(A)).toBe(false);
  });

  it("retains ambiguity and accepts only an exact confirmed response", async () => {
    const journal = fixture().open();
    expect(journal.stage(A)).toBe(true);
    for (const result of [true, null, { state: "unresolved" }, { state: "confirmed", extra: true }]) {
      expect(await journal.resolve(async () => result, alive)).toBe("unresolved");
    }
    expect(await journal.resolve(async () => { throw Error("403"); }, alive)).toBe("unresolved");
    const probe = vi.fn(confirmed);
    expect(await journal.resolve(probe, alive)).toBe("cleared");
    expect(probe).toHaveBeenCalledWith(2, A);
    expect(journal.read()).toEqual({ state: "empty" });
  });

  it("preserves an attempt whose original context became inactive", async () => {
    const journal = fixture().open();
    expect(journal.stage(A)).toBe(true);
    let active = true;
    const probe = vi.fn(async () => { active = false; return { state: "confirmed" }; });
    expect(await journal.resolve(probe, () => active)).toBe("unresolved");
    expect(journal.read()).toEqual({ state: "pending", operationId: A });
    probe.mockClear();
    expect(await journal.resolve(probe, () => active)).toBe("unresolved");
    expect(probe).not.toHaveBeenCalled();
  });

  it("does not remove a replacement or claim a no-op removal succeeded", async () => {
    const { rows, storage, open } = fixture();
    const journal = open();
    expect(journal.stage(A)).toBe(true);
    expect(await journal.resolve(async () => {
      for (const key of rows.keys()) rows.set(key, B);
      return { state: "confirmed" };
    }, alive)).toBe("unresolved");
    expect(journal.read()).toEqual({ state: "pending", operationId: B });
    const noRemoval = createQuickReceiptJournal({ ...storage, removeItem: () => {} }, 1, 2);
    expect(await noRemoval.resolve(confirmed, alive)).toBe("unresolved");
    expect(journal.read()).toEqual({ state: "pending", operationId: B });
  });
});
