import { describe, expect, it, vi } from "vitest";
import { readFile } from "node:fs/promises";
import { countTenantSubscriberUsage } from "./tenant-subscriber-usage";

describe("exact tenant subscriber report usage", () => {
  it("preserves large counts and zero counts with deduplication and bounded concurrency", async () => {
    let active = 0;
    let peak = 0;
    const read = vi.fn(async (tenantId: number) => {
      active++;
      peak = Math.max(peak, active);
      await Promise.resolve();
      active--;
      return { count: tenantId === 1 ? 25_001 : tenantId === 2 ? 0 : tenantId, error: null };
    });
    const ids = Array.from({ length: 19 }, (_, i) => i + 1);
    const counts = await countTenantSubscriberUsage([...ids, 1, 2], read);
    expect(counts.size).toBe(19);
    expect(counts.get(1)).toBe(25_001);
    expect(counts.get(2)).toBe(0);
    expect(counts.get(19)).toBe(19);
    expect(read).toHaveBeenCalledTimes(19);
    expect(peak).toBe(8);
    expect(active).toBe(0);
  });

  it("rejects failed or missing counts instead of returning a partial report", async () => {
    await expect(countTenantSubscriberUsage([1], async () => ({ count: null, error: null }))).rejects.toThrow();
    await expect(countTenantSubscriberUsage([1], async () => ({ count: 0, error: new Error("offline") }))).rejects.toThrow();
    await expect(countTenantSubscriberUsage([1], async () => ({ count: -1, error: null }))).rejects.toThrow();
    const read = vi.fn(async () => ({ count: 1, error: null }));
    await expect(countTenantSubscriberUsage([0], read)).rejects.toThrow();
    expect(read).not.toHaveBeenCalled();
    expect(await countTenantSubscriberUsage([], read)).toEqual(new Map());
  });

  it("wires exact scoped counts into both admin reports instead of capped scans", async () => {
    const source = await readFile(new URL("./admin-feature-controls-router.ts", import.meta.url), "utf8");
    expect(source).not.toContain('from("subscribers").select("tenant_id").limit(');
    expect(source).toContain('select("id", { count: "exact", head: true }).eq("tenant_id", tenantId)');
    expect(source).toContain("exactSubscriberUsage(admin, (tenantsResult.data ?? []).map");
    expect(source).toContain("exactSubscriberUsage(admin, tenants.map");
  });
});
