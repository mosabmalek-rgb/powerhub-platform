import { describe, expect, it, vi } from "vitest";
import { completeVerifiedCandidateReadContext as complete } from "./candidate-auth-project-binding";

const captured = Object.freeze({ url: "https://abcdefghijklmnopqrst.supabase.co", publishableKey: "synthetic-public", adminKey: "synthetic-admin" });
const subject = "abcdef12-3456-7890-abcd-ef1234567890";

describe("unmounted verified-project profile context", () => {
  it("reuses the same pinned client and returns no config or keys", async () => {
    const admin = {};
    const user = { openId: subject };
    const loadProfile = vi.fn(async (_admin: object) => user);
    const context = await complete(captured, () => captured, admin, subject, loadProfile);
    expect(loadProfile).toHaveBeenCalledExactlyOnceWith(admin);
    expect(context.admin).toBe(admin);
    expect(context).toEqual({ user, authProjectUrl: captured.url, admin, isCurrent: expect.any(Function) });
    expect(context.isCurrent()).toBe(true);
  });
  it("rejects all config drift before beginning the profile read", async () => {
    const loadProfile = vi.fn(async () => ({ openId: subject }));
    for (const patch of [{ url: "https://zyxwvutsrqponmlkjihg.supabase.co" }, { publishableKey: "other-public" }, { adminKey: "other-admin" }]) {
      await expect(complete(captured, () => ({ ...captured, ...patch }), {}, subject, loadProfile)).rejects.toThrow("configuration changed");
    }
    expect(loadProfile).not.toHaveBeenCalled();
  });
  it("rejects config drift across asynchronous profile work", async () => {
    for (const patch of [{ url: "https://zyxwvutsrqponmlkjihg.supabase.co" }, { publishableKey: "other-public" }, { adminKey: "other-admin" }]) {
      let current = { ...captured };
      await expect(complete(captured, () => current, {}, subject, async () => {
        current = { ...current, ...patch };
        return { openId: subject };
      })).rejects.toThrow("profile binding changed");
    }
  });
  it("holds after context issuance if config changes or resolution errors", async () => {
    let current = { ...captured }; let fail = false;
    const ctx = await complete(captured, () => { if (fail) throw Error("missing config"); return current; }, {}, subject,
      async () => ({ openId: subject }));
    expect(ctx.isCurrent()).toBe(true);
    current = { ...captured, adminKey: "changed" }; expect(ctx.isCurrent()).toBe(false);
    fail = true; expect(ctx.isCurrent()).toBe(false);
  });
  it("rejects an incorrect Auth subject and profile lookup errors", async () => {
    await expect(complete(captured, () => captured, {}, subject, async () => ({ openId: "other" }))).rejects.toThrow("profile binding changed");
    await expect(complete(captured, () => captured, {}, subject, async () => { throw Error("profile read denied"); })).rejects.toThrow("profile read denied");
  });
});
