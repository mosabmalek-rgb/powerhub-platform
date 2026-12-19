const incrementalAutomaticEvents = new Set(["subscriber_created", "payment_received", "invoice_overdue"]);

export function isIncrementalAutomaticEvent(eventType: string): boolean {
  return incrementalAutomaticEvents.has(eventType);
}

/**
 * Automatic event scans run in minute buckets for events that must be
 * processed promptly, including due-hour invoice reminder thresholds.
 * Scheduled broadcasts and recurring reminders retain their daily uniqueness window.
 */
export function buildAutomaticOccurrenceKey(eventType: string, now: Date): string {
  const bucket = isIncrementalAutomaticEvent(eventType)
    ? String(Math.floor(now.getTime() / 60_000))
    : now.toISOString().slice(0, 10);
  return "event:" + eventType + ":" + bucket;
}

/**
 * Returns true only after an invoice's due timestamp plus the configured
 * delay has passed and its current outstanding balance meets the optional
 * minimum. Timestamps are compared as absolute instants, independent of host TZ.
 */
export function isInvoiceOverdueEligible(input: {
  dueDate: string | Date | null | undefined;
  balanceDue: number | string | null | undefined;
  now: Date;
  afterDueHours: number;
  minBalance?: number | null;
}): boolean {
  if (input.dueDate == null) return false;
  const dueTimestamp = input.dueDate instanceof Date
    ? input.dueDate.getTime()
    : Date.parse(input.dueDate);
  const balance = Number(input.balanceDue);
  if (!Number.isFinite(dueTimestamp) || !Number.isFinite(balance) || balance <= 0) return false;
  if (!Number.isFinite(input.afterDueHours) || input.afterDueHours < 0) return false;
  const nowTimestamp = input.now.getTime();
  const eligibleTimestamp = dueTimestamp + input.afterDueHours * 60 * 60 * 1000;
  if (!Number.isFinite(nowTimestamp) || !Number.isFinite(eligibleTimestamp) || nowTimestamp < eligibleTimestamp) return false;
  if (input.minBalance != null && (!Number.isFinite(input.minBalance) || input.minBalance < 0 || balance < input.minBalance)) return false;
  return true;
}


/**
 * Compares eligible overdue invoices for a single subscriber.
 * Prefer the most recent due date; if timestamps tie, prefer the greater invoice id
 * as a deterministic proxy for the invoice created later.
 */
export function isLaterOverdueInvoiceCandidate(
  candidate: { dueDate: string | Date | null | undefined; invoiceId?: number | string | null },
  previous: { dueDate: string | Date | null | undefined; invoiceId?: number | string | null },
): boolean {
  if (candidate.dueDate == null) return false;
  const candidateDue = candidate.dueDate instanceof Date
    ? candidate.dueDate.getTime()
    : Date.parse(candidate.dueDate);
  if (!Number.isFinite(candidateDue)) return false;
  if (previous.dueDate == null) return true;
  const previousDue = previous.dueDate instanceof Date
    ? previous.dueDate.getTime()
    : Date.parse(previous.dueDate);
  if (!Number.isFinite(previousDue)) return true;
  if (candidateDue !== previousDue) return candidateDue > previousDue;

  const candidateId = Number(candidate.invoiceId ?? 0);
  const previousId = Number(previous.invoiceId ?? 0);
  return Number.isFinite(candidateId) && Number.isFinite(previousId) && candidateId > previousId;
}


/** Stable once-per-invoice key for unscheduled overdue reminders; scheduled runs
 * retain the occurrence suffix so intentionally recurring reminders remain distinct. */
export function buildInvoiceOverdueOperationKey(
  automationId: number | string,
  invoiceId: number | string,
  occurrenceKey: string,
  automaticUnscheduled: boolean,
): string {
  return `automation:${automationId}:invoice:${invoiceId}:${automaticUnscheduled ? "eligible" : occurrenceKey}`;
}

/** Validate a complete ID-keyset page before accounting, rendering or queue writes.
 * Never advance a cursor through a duplicate, regressed or unrepresentable ID.
 */
export function validateAutomationIdPage(rows: readonly { id: unknown }[], previousId: number): number {
  if (!Number.isSafeInteger(previousId) || previousId < 0 || rows.length > 500) {
    throw new Error("تعذر تأكيد ترتيب صفحة أتمتة المراسلة.");
  }
  let cursor = previousId;
  for (const row of rows) {
    const raw = row.id;
    const id = typeof raw === "number" || (typeof raw === "string" && /^[1-9][0-9]*$/.test(raw)) ? Number(raw) : NaN;
    if (!Number.isSafeInteger(id) || id <= cursor) {
      throw new Error("تعذر تأكيد ترتيب صفحة أتمتة المراسلة.");
    }
    cursor = id;
  }
  return cursor;
}

/** A matching legacy operation key is not evidence of a V2 producer.
 * A committed prior attempt may be reused after a lease replacement; never
 * require it to equal the current attempt or infer it from the payload. */
export function hasV2ProducerAttempt(value: unknown): value is string {
  return typeof value === "string" && value.length === 36 &&
    /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(value);
}

/** A replay must refer to the exact committed payment, not just its operation key. */
export function isMatchingPaymentIdentity(raw: unknown, expected: number): boolean {
  if (!Number.isSafeInteger(expected) || expected < 1) return false;
  if (typeof raw === "number") return Number.isSafeInteger(raw) && raw === expected;
  return typeof raw === "string" && raw === String(expected);
}

/** Accept exactly the requested canonical IDs before any message-side writes. */
export function exactAutomationIdentityMap<T extends { id: unknown }>(rows: readonly T[], expectedIds: readonly number[]): Map<number, T> {
  const expected = new Set(expectedIds);
  if (expected.size !== expectedIds.length || rows.length !== expected.size ||
      expectedIds.some(id => !Number.isSafeInteger(id) || id < 1)) {
    throw new Error("تعذر تأكيد هويات سجلات الأتمتة.");
  }
  const result = new Map<number, T>();
  for (const row of rows) {
    const id = Number(row.id);
    if (!isMatchingPaymentIdentity(row.id, id) || !expected.has(id) || result.has(id)) {
      throw new Error("تعذر تأكيد هويات سجلات الأتمتة.");
    }
    result.set(id, row);
  }
  return result;
}

/** Inclusive activation floor, not a completed-run timestamp. Keep the exact
 * PostgreSQL timestamp (including fractional precision and UTC offset).
 * Malformed activation data must fail closed instead of silently skipping rows.
 */
export function subscriberCreatedScanFloor(createdAt: unknown): string {
  const match = typeof createdAt === "string"
    ? /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.\d{1,6})?(Z|[+-]\d{2}:\d{2})$/.exec(createdAt)
    : null;
  if (!match || typeof createdAt !== "string") {
    throw new Error("تعذر تأكيد تاريخ تفعيل أتمتة إنشاء المشترك.");
  }
  const [year, month, day, hour, minute, second] = match.slice(1, 7).map(Number);
  const leap = year % 4 === 0 && (year % 100 !== 0 || year % 400 === 0);
  const days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
  // Date.parse may normalize impossible calendar dates or 24:00 to the next
  // day. Reject such floors before a run can omit an eligible subscriber.
  const zone = match[7];
  const zoneValid = zone === "Z" ||
    (Number(zone.slice(1, 3)) <= 15 && Number(zone.slice(4, 6)) <= 59);
  if (year < 1 || month < 1 || month > 12 || day < 1 || day > days[month - 1] ||
      hour > 23 || minute > 59 || second > 59 || !zoneValid ||
      !Number.isFinite(Date.parse(createdAt))) {
    throw new Error("تعذر تأكيد تاريخ تفعيل أتمتة إنشاء المشترك.");
  }
  return createdAt;
}

/** Bound read-only lookup requests without splitting the atomic queue write.
 * A failed batch rejects the entire lookup rather than returning partial data. */
export async function readAutomationLookupBatches<K,T>(
  keys: readonly K[], load: (batch: K[]) => Promise<readonly T[]>,
): Promise<T[]> {
  const rows: T[] = [];
  for (let offset = 0; offset < keys.length; offset += 50) {
    const batch = keys.slice(offset, offset + 50);
    const page = await load(batch);
    if (!Array.isArray(page) || page.length > batch.length) {
      throw new Error("تعذر تأكيد صفحة استعلام الأتمتة.");
    }
    rows.push(...page);
  }
  return rows;
}
export async function loadExactAutomationIdentityMap<T extends {id: unknown}>(
  ids: readonly number[], load: (batch: number[]) => Promise<readonly T[]>,
): Promise<Map<number,T>> {
  if (new Set(ids).size !== ids.length || ids.some(id => !Number.isSafeInteger(id) || id < 1)) {
    throw new Error("تعذر تأكيد هويات سجلات الأتمتة.");
  }
  const rows = await readAutomationLookupBatches(ids, async batch => {
    const loaded = await load(batch);
    exactAutomationIdentityMap(loaded,batch);
    return loaded;
  });
  return exactAutomationIdentityMap(rows,ids);
}
