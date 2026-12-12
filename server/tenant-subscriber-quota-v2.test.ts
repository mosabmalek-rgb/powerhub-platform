import { describe, expect, it } from "vitest";
import { parseSubscriberQuotaSummary } from "./tenant-subscriber-usage";
describe("authoritative subscriber quota v2", () => {
 const row = { eligible: true, enabled: true, current_count: "5", quota_limit: 5, remaining: 0, limit_source: "manual", can_create: false };
 it("keeps zero capacity distinct from unlimited and disabled admission", () => {
  expect(parseSubscriberQuotaSummary([{ ...row, current_count: 0, quota_limit: 0 }]).limit).toBe(0);
  expect(parseSubscriberQuotaSummary([{ ...row, quota_limit: null, remaining: null, limit_source: "unlimited", can_create: true }]).limit).toBeNull();
  expect(parseSubscriberQuotaSummary([{ ...row, eligible: false, quota_limit: null, remaining: null, limit_source: "unlimited" }]).canCreate).toBe(false);
 });
 it("rejects missing, inconsistent and malformed summaries", () => {
  for (const data of [[], [row,row], [{...row, quota_limit:null}], [{...row, remaining:1}], [{...row, can_create:true}], [{...row, current_count:"9007199254740992"}], [{...row, enabled:"true"}]]) expect(() => parseSubscriberQuotaSummary(data)).toThrow();
 });
 it("preserves authoritative policy, finite capacity and exact decimal-string counts", () => {
  expect(parseSubscriberQuotaSummary([{ ...row, current_count: "4", quota_limit: "5", remaining: "1", limit_source: "catalog_and_approved_addons", can_create: true }])).toEqual({
   currentCount: 4, limit: 5, remaining: 1, eligible: true, enabled: true, canCreate: true, limitSource: "catalog_and_approved_addons"
  });
  expect(parseSubscriberQuotaSummary([{ ...row, current_count: "6" }]).remaining).toBe(0);
  expect(parseSubscriberQuotaSummary([{ ...row, enabled: false, current_count: 4, remaining: 1 }]).canCreate).toBe(false);
  expect(parseSubscriberQuotaSummary([{ ...row, eligible: false, current_count: 4, remaining: 1 }]).canCreate).toBe(false);
 });
 it("rejects contradictory finite and unlimited policy values", () => {
  for (const data of [
   [{ ...row, limit_source: "unlimited", quota_limit: 5, remaining: 0 }],
   [{ ...row, quota_limit: null, limit_source: "unlimited", remaining: 0, can_create: true }],
   [{ ...row, enabled: false, current_count: 4, remaining: 1, can_create: true }],
   [{ ...row, current_count: -1 }],
   [{ ...row, current_count: "1.5" }],
  ]) expect(() => parseSubscriberQuotaSummary(data)).toThrow();
 });

});
