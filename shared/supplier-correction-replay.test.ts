import { describe, expect, it } from "vitest";
import { isSupplierCorrectionReplayBusy } from "./supplier-correction-replay";

describe("supplier correction replay contention", () => {
  it("requires the exact retryable SQL failure", () => {
    const busy = { code: "40001", message: "B416_POSTED_REPLAY_SOURCE_BUSY" };
    expect(isSupplierCorrectionReplayBusy(busy)).toBe(true);
    expect(isSupplierCorrectionReplayBusy({ ...busy, code: "23505" })).toBe(false);
    expect(isSupplierCorrectionReplayBusy({ ...busy, message: "B416_CORRECTION_POST_REPLAY_CONFLICT" })).toBe(false);
    expect(isSupplierCorrectionReplayBusy({ ...busy, message: busy.message + "_OTHER" })).toBe(false);
    expect(isSupplierCorrectionReplayBusy(null)).toBe(false);
  });
});
