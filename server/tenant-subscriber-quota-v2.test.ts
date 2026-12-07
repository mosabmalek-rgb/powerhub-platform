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
});
