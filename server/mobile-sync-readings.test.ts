import { describe, expect, it } from "vitest";
import { readFileSync } from "node:fs";
import { mobileSyncPageIds, mobileSyncApproveInput, mobileSyncBulkApprovalInput, mobileSyncReadingDetailInput, mobileSyncReadingsInput, mobileSyncSummaryInput } from "./powerhub";

describe("mobile sync reading details input", () => {
  it("accepts a scoped reading-details request and supplies safe pagination defaults", () => {
    expect(mobileSyncReadingsInput.parse({ siteId: 12, userId: 8, from: "2026-08-23T00:00:00.000Z", to: "2026-08-23T23:59:59.999Z" }))
      .toMatchObject({ siteId: 12, userId: 8, page: 1, pageSize: 25 });
  });

  it("rejects unscoped, invalid, or oversized detail requests", () => {
    expect(mobileSyncReadingsInput.safeParse({ siteId: 0 }).success).toBe(false);
    expect(mobileSyncReadingsInput.safeParse({ siteId: 12, userId: 0 }).success).toBe(false);
    expect(mobileSyncReadingsInput.safeParse({ siteId: 12, page: 0 }).success).toBe(false);
    expect(mobileSyncReadingsInput.safeParse({ siteId: 12, pageSize: 101 }).success).toBe(false);
  });

  it("requires both the selected branch and reading identity for a detail page", () => {
    expect(mobileSyncReadingDetailInput.safeParse({ siteId: 12, readingId: 4 }).success).toBe(true);
    expect(mobileSyncReadingDetailInput.safeParse({ siteId: 0, readingId: 4 }).success).toBe(false);
    expect(mobileSyncReadingDetailInput.safeParse({ siteId: 12, readingId: 0 }).success).toBe(false);
  });

  it("limits individual and bulk approvals to a scoped, bounded request", () => {
    expect(mobileSyncApproveInput.parse({ siteId: 12, readingId: 4, baseVersion: 2 })).toMatchObject({ sendNow: true });
    expect(mobileSyncApproveInput.parse({ siteId: 12, readingId: 4, baseVersion: 2, sendNow: false })).toMatchObject({ sendNow: false });
    expect(mobileSyncApproveInput.safeParse({ siteId: 12, readingId: 4, baseVersion: 0 }).success).toBe(false);
    expect(mobileSyncBulkApprovalInput.parse({ siteId: 12 })).toMatchObject({ siteId: 12, limit: 100, sendNow: true });
    expect(mobileSyncBulkApprovalInput.safeParse({ siteId: 12, limit: 101 }).success).toBe(false);
    expect(mobileSyncBulkApprovalInput.parse({ siteId: 12, limit: 100, excludeReadingIds: [3, 4] })).toMatchObject({ limit: 100, excludeReadingIds: [3, 4] });
    expect(mobileSyncBulkApprovalInput.safeParse({ siteId: 12, excludeReadingIds: Array.from({ length: 501 }, (_, i) => i + 1) }).success).toBe(false);
  });
});


describe("mobile sync summary filter contract", () => {
  it("accepts the same optional technician and date filters as the detail list", () => {
    expect(mobileSyncSummaryInput.parse({
      siteId: 16,
      userId: 8896,
      from: "2026-10-15T21:00:00.000Z",
      to: "2026-10-16T20:59:59.999Z",
    })).toMatchObject({
      siteId: 16,
      userId: 8896,
      from: "2026-10-15T21:00:00.000Z",
      to: "2026-10-16T20:59:59.999Z",
    });
  });

  it("rejects invalid technician filters", () => {
    expect(mobileSyncSummaryInput.safeParse({ siteId: 16, userId: 0 }).success).toBe(false);
  });
});


describe("mobile sync page subscriber lookup IDs", () => {
  it("deduplicates numeric and canonical string IDs without limiting them to the first thousand subscribers", () => {
    expect(mobileSyncPageIds([10001, "10002", 10001, "10001", 10003])).toEqual([10001, 10002, 10003]);
  });
  it("preserves the first occurrence order for a full bounded page", () => {
    const ids = Array.from({ length: 100 }, (_, i) => 12000 - i);
    expect(mobileSyncPageIds(ids.flatMap(id => [String(id), id]))).toEqual(ids);
  });
  it("returns no lookup IDs for an empty page", () => {
    expect(mobileSyncPageIds([])).toEqual([]);
  });
  it("ignores invalid or imprecise identifiers", () => {
    expect(mobileSyncPageIds([null, undefined, true, false, "", "001", "1e3", "1.2", -1, 0, 1.2, Number.MAX_SAFE_INTEGER + 1, "9007199254740992", 4])).toEqual([4]);
  });
});


describe("mobile sync bulk approval paging contract", () => {
  it("uses deterministic audit ordering and canonical reading IDs", () => {
    const source = readFileSync("server/powerhub.ts", "utf8");
    const bulk = source.split("approveAllAndIssue: protectedProcedure.input(mobileSyncBulkApprovalInput)")[1];
    expect(bulk).toBeDefined();
    expect(bulk).toContain('.order("created_at", { ascending: false })\n          .order("id", { ascending: false })');
    expect(bulk).toContain("mobileSyncPageIds([audit.entity_id])");
  });
  it("distinguishes unavailable audit and reading results from genuinely empty pages", () => {
    const bulk = readFileSync("server/powerhub.ts", "utf8").split("approveAllAndIssue: protectedProcedure.input(mobileSyncBulkApprovalInput)")[1];
    expect(bulk).toContain("auditError || !Array.isArray(pageRows)");
    expect(bulk).toContain("candidateError || !Array.isArray(candidateReadings)");
    expect(bulk).toContain("readingsError || !Array.isArray(readingRows)");
  });
});
