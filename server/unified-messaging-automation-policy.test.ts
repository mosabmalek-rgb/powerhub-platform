import { describe, expect, it } from "vitest";
import { readAutomationLookupBatches, loadExactAutomationIdentityMap, validateAutomationIdPage, exactAutomationIdentityMap, isMatchingPaymentIdentity, hasV2ProducerAttempt, buildAutomaticOccurrenceKey, buildInvoiceOverdueOperationKey, isIncrementalAutomaticEvent, isInvoiceOverdueEligible, isLaterOverdueInvoiceCandidate, subscriberCreatedScanFloor } from "./unified-messaging-automation-policy";

describe("automatic messaging occurrence policy", () => {
  it("creates separate scan occurrences each minute for subscriber and payment events", () => {
    const beforeBoundary = new Date("2026-10-09T12:00:59.000Z");
    const sameMinute = new Date("2026-10-09T12:00:01.000Z");
    const afterBoundary = new Date("2026-10-09T12:01:00.000Z");
    const bucket = String(Math.floor(beforeBoundary.getTime() / 60_000));

    expect(buildAutomaticOccurrenceKey("subscriber_created", beforeBoundary))
      .toBe("event:subscriber_created:" + bucket);
    expect(buildAutomaticOccurrenceKey("subscriber_created", beforeBoundary))
      .toBe(buildAutomaticOccurrenceKey("subscriber_created", sameMinute));
    expect(buildAutomaticOccurrenceKey("subscriber_created", afterBoundary))
      .not.toBe(buildAutomaticOccurrenceKey("subscriber_created", beforeBoundary));
    expect(buildAutomaticOccurrenceKey("payment_received", beforeBoundary))
      .toBe("event:payment_received:" + bucket);
  });

  it("keeps service alerts unique by day", () => {
    expect(buildAutomaticOccurrenceKey("service_alert", new Date("2026-10-09T02:00:00.000Z")))
      .toBe(buildAutomaticOccurrenceKey("service_alert", new Date("2026-10-09T23:00:00.000Z")));
  });

  it("scans overdue invoices each minute so an elapsed-hour threshold is not delayed to tomorrow", () => {
    const beforeBoundary = new Date("2026-10-09T12:00:59.000Z");
    const afterBoundary = new Date("2026-10-09T12:01:00.000Z");
    expect(buildAutomaticOccurrenceKey("invoice_overdue", beforeBoundary))
      .toBe("event:invoice_overdue:" + String(Math.floor(beforeBoundary.getTime() / 60_000)));
    expect(buildAutomaticOccurrenceKey("invoice_overdue", afterBoundary))
      .not.toBe(buildAutomaticOccurrenceKey("invoice_overdue", beforeBoundary));
  });

  it("only classifies event scans that must discover records throughout the day as incremental", () => {
    expect(isIncrementalAutomaticEvent("subscriber_created")).toBe(true);
    expect(isIncrementalAutomaticEvent("payment_received")).toBe(true);
    expect(isIncrementalAutomaticEvent("invoice_overdue")).toBe(true);
    expect(isIncrementalAutomaticEvent("service_alert")).toBe(false);
  });
});


describe("overdue invoice reminder idempotency", () => {
  it("keeps unscheduled automatic reminders once per invoice across minute scans", () => {
    expect(buildInvoiceOverdueOperationKey(8, 123, "event:invoice_overdue:100", true))
      .toBe("automation:8:invoice:123:eligible");
    expect(buildInvoiceOverdueOperationKey(8, 123, "event:invoice_overdue:101", true))
      .toBe("automation:8:invoice:123:eligible");
  });

  it("keeps deliberately scheduled reminders distinct by occurrence", () => {
    expect(buildInvoiceOverdueOperationKey(8, 123, "monthly:2026-10", false))
      .toBe("automation:8:invoice:123:monthly:2026-10");
    expect(buildInvoiceOverdueOperationKey(8, 123, "monthly:2026-11", false))
      .not.toBe(buildInvoiceOverdueOperationKey(8, 123, "monthly:2026-10", false));
  });
});

describe("overdue invoice reminder hour eligibility", () => {
  const dueDate = "2026-10-10T12:00:00.000Z";

  it("does not qualify before the exact due-plus-hours boundary", () => {
    expect(isInvoiceOverdueEligible({
      dueDate, balanceDue: "50.00", now: new Date("2026-10-11T11:59:59.999Z"), afterDueHours: 24,
    })).toBe(false);
    expect(isInvoiceOverdueEligible({
      dueDate, balanceDue: "50.00", now: new Date("2026-10-11T12:00:00.000Z"), afterDueHours: 24,
    })).toBe(true);
  });

  it("uses elapsed time from the invoice due timestamp regardless of UTC offset notation", () => {
    expect(isInvoiceOverdueEligible({
      dueDate: "2026-10-10T15:00:00+03:00",
      balanceDue: 50,
      now: new Date("2026-10-11T12:00:00.000Z"),
      afterDueHours: 24,
    })).toBe(true);
  });

  it("applies the minimum to the current invoice balance and skips settled or below-threshold invoices", () => {
    const args = { dueDate, now: new Date("2026-10-12T12:00:00.000Z"), afterDueHours: 24, minBalance: 25 };
    expect(isInvoiceOverdueEligible({ ...args, balanceDue: 24.99 })).toBe(false);
    expect(isInvoiceOverdueEligible({ ...args, balanceDue: 25 })).toBe(true);
    expect(isInvoiceOverdueEligible({ ...args, balanceDue: 0 })).toBe(false);
    expect(isInvoiceOverdueEligible({ ...args, balanceDue: null })).toBe(false);
  });

  it.each([-1, NaN, Infinity])("rejects invalid minimum balance configuration %s", (minBalance) => {
    expect(isInvoiceOverdueEligible({ dueDate, balanceDue: 50, now: new Date("2026-10-12T12:00:00Z"), afterDueHours: 0, minBalance })).toBe(false);
  });

  it("rejects invalid dates and invalid delay configuration", () => {
    expect(isInvoiceOverdueEligible({
      dueDate: "not-a-date", balanceDue: 50, now: new Date("2026-10-12T12:00:00.000Z"), afterDueHours: 24,
    })).toBe(false);
    expect(isInvoiceOverdueEligible({
      dueDate, balanceDue: 50, now: new Date("2026-10-12T12:00:00.000Z"), afterDueHours: -1,
    })).toBe(false);
  });
});


describe("overdue evaluation instant integrity", () => {
  const dueDate = "2026-10-10T12:00:00.000Z";
  it.each([NaN, Infinity, -Infinity])("does not qualify an invoice with invalid evaluation instant %s", (instant) => {
    expect(isInvoiceOverdueEligible({ dueDate, balanceDue: 50, now: new Date(instant), afterDueHours: 0 })).toBe(false);
  });
  it("does not qualify a delay whose deadline overflows", () => {
    expect(isInvoiceOverdueEligible({ dueDate, balanceDue: 50, now: new Date("2026-10-11T12:00:00Z"), afterDueHours: Number.MAX_VALUE })).toBe(false);
  });
  it("qualifies exactly at the zero-delay boundary, not one millisecond earlier", () => {
    const input = { dueDate, balanceDue: 50, afterDueHours: 0 };
    expect(isInvoiceOverdueEligible({ ...input, now: new Date("2026-10-10T11:59:59.999Z") })).toBe(false);
    expect(isInvoiceOverdueEligible({ ...input, now: new Date(dueDate) })).toBe(true);
  });
});

describe("latest eligible overdue invoice selection", () => {
  it("prefers the newest due invoice over unpaid invoices from previous cycles", () => {
    expect(isLaterOverdueInvoiceCandidate(
      { dueDate: "2026-10-10T12:00:00.000Z", invoiceId: 102 },
      { dueDate: "2026-09-10T12:00:00.000Z", invoiceId: 91 },
    )).toBe(true);
    expect(isLaterOverdueInvoiceCandidate(
      { dueDate: "2026-09-10T12:00:00.000Z", invoiceId: 91 },
      { dueDate: "2026-10-10T12:00:00.000Z", invoiceId: 102 },
    )).toBe(false);
  });

  it("uses the greater invoice id when eligible invoices have the same due timestamp", () => {
    expect(isLaterOverdueInvoiceCandidate(
      { dueDate: "2026-10-10T12:00:00.000Z", invoiceId: 102 },
      { dueDate: "2026-10-10T12:00:00.000Z", invoiceId: 101 },
    )).toBe(true);
    expect(isLaterOverdueInvoiceCandidate(
      { dueDate: "2026-10-10T12:00:00.000Z", invoiceId: 100 },
      { dueDate: "2026-10-10T12:00:00.000Z", invoiceId: 101 },
    )).toBe(false);
  });

  it("fails closed for an invalid candidate timestamp and accepts one over an invalid existing timestamp", () => {
    expect(isLaterOverdueInvoiceCandidate(
      { dueDate: "invalid-date", invoiceId: 102 },
      { dueDate: "2026-09-10T12:00:00.000Z", invoiceId: 91 },
    )).toBe(false);
    expect(isLaterOverdueInvoiceCandidate(
      { dueDate: "2026-10-10T12:00:00.000Z", invoiceId: 102 },
      { dueDate: "invalid-date", invoiceId: 91 },
    )).toBe(true);
  });
});

describe("payment message replay identity", () => {
  it("matches the exact positive committed payment id in numeric or canonical string form", () => {
    expect(isMatchingPaymentIdentity(42, 42)).toBe(true);
    expect(isMatchingPaymentIdentity("42", 42)).toBe(true);
  });
  it.each([null, undefined, 41, "41", "042", " 42", true, {}, 42.5])("rejects missing or mismatched payment identity %s", (value) => {
    expect(isMatchingPaymentIdentity(value, 42)).toBe(false);
  });
  it("rejects unsafe expected identifiers", () => {
    expect(isMatchingPaymentIdentity(0, 0)).toBe(false);
    expect(isMatchingPaymentIdentity(Number.MAX_SAFE_INTEGER + 1, Number.MAX_SAFE_INTEGER + 1)).toBe(false);
  });
});

describe("exact automation lookup identity", () => {
  it("accepts canonical IDs in arbitrary query order", () => {
    expect([...exactAutomationIdentityMap([{id: "2"}, {id: 1}], [1, 2]).keys()]).toEqual([2, 1]);
    expect(exactAutomationIdentityMap([], []).size).toBe(0);
  });
  it.each([{rows:[{id: 1}]}, {rows:[{id: 1}, {id: 1}]}, {rows:[{id: 1}, {id: 3}]}, {rows:[{id: 1}, {id: "02"}]}, {rows:[{id: true}, {id: 2}]}, {rows:[{id: 1}, {id: 2}, {id: 3}]}])("rejects an incomplete or mismatched lookup", ({rows}) => {
    expect(() => exactAutomationIdentityMap<{id: unknown}>(rows, [1, 2])).toThrow();
  });
  it("rejects duplicate requested IDs", () => {
    expect(() => exactAutomationIdentityMap([{id: 1}], [1, 1])).toThrow();
  });
});


describe("subscriber creation activation floor", () => {
  it("retains the activation floor and does not skip a late-visible subscriber", () => {
    const activation = "2026-12-13T10:00:00.123456+00:00";
    const lateSubscriber = "2026-12-13T10:01:00.000Z";
    const previousRunStarted = "2026-12-13T10:02:00.000Z";
    expect(Date.parse(lateSubscriber)).toBeLessThan(Date.parse(previousRunStarted));
    expect(Date.parse(lateSubscriber)).toBeGreaterThan(Date.parse(subscriberCreatedScanFloor(activation)));
    expect(subscriberCreatedScanFloor(activation)).toBe(activation);
  });
  it("preserves inclusive sub-millisecond activation precision and timezone", () => {
    const activation = "2026-12-13T12:00:00.123456+02:00";
    expect(subscriberCreatedScanFloor(activation)).toBe(activation);
  });
  it.each(["2024-02-29T23:59:59.999999Z", "2000-02-29T00:00:00+02:00", "2026-12-31T23:59:59-05:30"])("preserves valid calendar boundaries %s", (value) => {
    expect(subscriberCreatedScanFloor(value)).toBe(value);
  });
  it.each([null, undefined, 0, "", "invalid", "2026-12-13", "2026-12-13T12:00:00", "2026-12-13T99:00:00Z",
    "2026-02-29T12:00:00Z", "1900-02-29T12:00:00Z", "2026-04-31T00:00:00Z",
    "2026-12-13T24:00:00Z", "2026-12-13T00:00:60Z", "2026-12-13T00:00:00+16:00",
    "2026-12-13T00:00:00+02:60", "0000-01-01T00:00:00Z"])("rejects malformed activation %s", (value) => {
    expect(() => subscriberCreatedScanFloor(value)).toThrow();
  });
});


describe("automation scan page boundaries", () => {
  it("advances across 500 + 500 + 1 rows without losing an ID", () => {
    const rows = Array.from({ length: 1001 }, (_, i) => ({ id: i + 1 }));
    let cursor = 0;
    for (let offset = 0; offset < rows.length; offset += 500) {
      cursor = validateAutomationIdPage(rows.slice(offset, offset + 500), cursor);
    }
    expect(cursor).toBe(1001);
  });
  it("keeps the cursor on an empty page", () => {
    expect(validateAutomationIdPage([], 1001)).toBe(1001);
  });
  it.each([{rows:[{ id: 3 }, { id: 3 }]}, {rows:[{ id: 2 }]}, {rows:[{ id: "03" }]}, {rows:[{ id: Number.MAX_SAFE_INTEGER + 1 }]}])(
    "rejects non-advancing or ambiguous pages", ({rows}) => {
      expect(() => validateAutomationIdPage(rows, 2)).toThrow();
    },
  );
  it("rejects an oversized page", () => {
    expect(() => validateAutomationIdPage(Array.from({length: 501}, (_, i) => ({id: i + 1})), 0)).toThrow();
  });
});


describe("bounded automation lookups", () => {
  const ids = Array.from({length:500},(_,i)=>i+1);
  it("loads a complete 500-identity page using ten bounded read requests", async () => {
    const sizes:number[]=[];
    const result=await loadExactAutomationIdentityMap(ids, async batch=>{
      sizes.push(batch.length);
      return batch.map(id=>({id})).reverse();
    });
    expect(sizes).toEqual(Array(10).fill(50));
    expect([...result.keys()].sort((a,b)=>a-b)).toEqual(ids);
  });
  it("rejects a missing or out-of-batch identity even on the final request", async () => {
    await expect(loadExactAutomationIdentityMap(ids,async batch=>batch.map(id=>({id:id===500?1:id})))).rejects.toThrow();
    await expect(loadExactAutomationIdentityMap(ids,async batch=>batch.filter(id=>id!==500).map(id=>({id})))).rejects.toThrow();
  });
  it("rejects a late transport error rather than returning a partial page", async () => {
    await expect(readAutomationLookupBatches(ids,async batch=>{
      if(batch.includes(500)) throw new Error("synthetic read failure");
      return batch;
    })).rejects.toThrow("synthetic read failure");
  });
  it("does not query for empty identity lists and allows sparse persisted lookup", async () => {
    expect((await loadExactAutomationIdentityMap([],async ()=>{throw new Error("unexpected lookup");})).size).toBe(0);
    expect(await readAutomationLookupBatches(ids,async batch=>batch.filter(id=>id%100===0))).toEqual([100,200,300,400,500]);
  });
});

describe("V2 persisted producer provenance", () => {
  it("accepts canonical committed attempts across replacement leases", () => {
    expect(hasV2ProducerAttempt("16135613-d524-4dd0-a5b3-b88dea8739c0")).toBe(true);
    expect(hasV2ProducerAttempt("ff38dc28-6714-4cde-b305-599048d68603")).toBe(true);
  });
  it.each([null, undefined, "", 1, {}, "legacy", "16135613-D524-4DD0-A5B3-B88DEA8739C0",
    "16135613-d524-4dd0-a5b3-b88dea8739c0\n", " 16135613-d524-4dd0-a5b3-b88dea8739c0"])(
    "rejects missing or noncanonical V2 provenance", value => {
      expect(hasV2ProducerAttempt(value)).toBe(false);
    }
  );
});
