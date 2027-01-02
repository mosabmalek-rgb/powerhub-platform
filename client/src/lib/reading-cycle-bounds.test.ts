import { describe, expect, it } from "vitest";
import { isUsableReadingCycleBounds, parseReadingCycleInstant } from "./reading-cycle-bounds";

describe("offline reading-cycle bounds", () => {
  const valid = { startAt: "2026-10-01T00:00:00.000Z", endAt: "2026-11-01T00:00:00.000Z" };

  it("accepts a valid saved period even when the last network refresh failed", () => {
    expect(isUsableReadingCycleBounds(valid, false)).toBe(true);
  });

  it("rejects missing, malformed, and reversed bounds", () => {
    expect(isUsableReadingCycleBounds(undefined)).toBe(false);
    expect(isUsableReadingCycleBounds({ startAt: "invalid", endAt: valid.endAt })).toBe(false);
    expect(isUsableReadingCycleBounds({ startAt: valid.endAt, endAt: valid.startAt })).toBe(false);
  });

  it("never uses a cached period after an explicit authorization denial", () => {
    expect(isUsableReadingCycleBounds(valid, true)).toBe(false);
  });
  it("rejects implicit local time, impossible dates and unsupported precision", () => {
    for (const startAt of ["2026-10-01T00:00:00", "2026-09-31T00:00:00Z", "2026-10-01T24:00:00Z", "2026-10-01T00:00:00.0000000001Z", "2026-10-01T00:00:00+24:00"]) {
      expect(isUsableReadingCycleBounds({ ...valid, startAt })).toBe(false);
    }
  });
  it("compares explicit offsets as UTC instants", () => {
    expect(parseReadingCycleInstant("2026-10-01T02:00:00.123456+02:00")).toEqual(parseReadingCycleInstant("2026-10-01T00:00:00.123456Z"));
    expect(isUsableReadingCycleBounds({ startAt: "2026-10-01T02:00:00+02:00", endAt: "2026-10-01T00:00:00Z" })).toBe(false);
  });
  it("rejects pre-epoch saved bounds consistently with Android", () => {
    expect(isUsableReadingCycleBounds({ startAt: "1969-12-31T23:59:59Z", endAt: "1970-01-01T00:01:00Z" })).toBe(false);
    expect(isUsableReadingCycleBounds({ startAt: "1969-12-31T23:59:59.999999Z", endAt: "1970-01-01T00:01:00Z" })).toBe(true);
    expect(isUsableReadingCycleBounds({ startAt: "1970-01-01T00:00:00Z", endAt: "1970-01-01T00:01:00Z" })).toBe(true);
  });
  it("matches the Android inward millisecond boundary rule", () => {
    expect(isUsableReadingCycleBounds({ startAt: "2026-10-01T00:00:00.000001Z", endAt: "2026-10-01T00:00:00.001999Z" })).toBe(false);
    expect(isUsableReadingCycleBounds({ startAt: "2026-10-01T00:00:00.000001Z", endAt: "2026-10-01T00:00:00.002000Z" })).toBe(true);
    expect(isUsableReadingCycleBounds({ startAt: "2026-10-01T00:00:00Z", endAt: "2026-10-31T23:59:59.999999Z" })).toBe(true);
  });
});
