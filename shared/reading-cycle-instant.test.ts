import { describe, expect, it } from "vitest";
import { parseCanonicalReadingCycle, parseReadingCycleInstant } from "./reading-cycle-instant";
describe("canonical reading-cycle wire contract", () => {
  const row={cycle_key:"weekly:2026-11-01",cycle_start_at:"2026-11-01T02:00:00.000001+02:00",cycle_end_at:"2026-11-08T00:00:00.000002Z",cycle_label:"week"};
  it("preserves inclusive UTC instants and original wire precision",()=>{
    expect(parseCanonicalReadingCycle([row],"2026-11-01T00:00:00.000001Z")).toMatchObject({startAt:row.cycle_start_at,endAt:row.cycle_end_at});
    expect(parseCanonicalReadingCycle(row,row.cycle_end_at)).not.toBeNull();
    expect(parseCanonicalReadingCycle(row,"2026-11-01T00:00:00.000000Z")).toBeNull();
    expect(parseCanonicalReadingCycle(row,"2026-11-08T00:00:00.000003Z")).toBeNull();
  });
  it("compares submillisecond order exactly rather than truncating both ends",()=>{
    const short={...row,cycle_end_at:"2026-11-01T00:00:00.000003Z"};
    expect(parseCanonicalReadingCycle(short,"2026-11-01T00:00:00.000002Z")).not.toBeNull();
    expect(parseCanonicalReadingCycle({...short,cycle_end_at:"2026-11-01T00:00:00.000000Z"},"2026-11-01T00:00:00.000002Z")).toBeNull();
  });
  it("rejects missing, multiple, malformed and impossible results",()=>{
    for(const value of [null,[],[row,row],{...row,cycle_key:" "},{...row,cycle_key:" "+row.cycle_key},{...row,cycle_key:row.cycle_key+" "},{...row,cycle_label:42},{...row,cycle_start_at:"2026-11-31T00:00:00Z"},{...row,cycle_end_at:"2026-11-08T00:00:00Z\n"}]) expect(parseCanonicalReadingCycle(value,"2026-11-03T00:00:00Z")).toBeNull();
    expect(parseReadingCycleInstant("2026-11-03T00:00:00")).toBeNull();
  });
});
