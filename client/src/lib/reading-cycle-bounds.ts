export type ReadingCycleBoundsLike = {
  startAt?: unknown;
  endAt?: unknown;
};

// PostgreSQL returns inclusive bounds with up to microsecond precision.
// Android also accepts up to nine fractional digits and rounds inward
// to the stored millisecond precision. Never infer an offset from a device.
export function parseReadingCycleInstant(value: unknown): { millis: number; subMillisNanos: number } | null {
  if (typeof value !== "string") return null;
  const match = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d{1,9}))?(Z|[+-]\d{2}:\d{2})$/.exec(value);
  if (!match) return null;
  const [, y, mo, d, h, mi, s, fraction = "", zone] = match;
  const [year, month, day, hour, minute, second] = [y, mo, d, h, mi, s].map(Number);
  if (year === 0 || month < 1 || month > 12 || day < 1 || day > 31 || hour > 23 || minute > 59 || second > 59) return null;
  const local = new Date(0);
  local.setUTCFullYear(year, month - 1, day);
  local.setUTCHours(hour, minute, second, 0);
  if (local.getUTCFullYear() !== year || local.getUTCMonth() !== month - 1 || local.getUTCDate() !== day) return null;
  let offsetMinutes = 0;
  if (zone !== "Z") {
    const hours = Number(zone.slice(1, 3)), minutes = Number(zone.slice(4, 6));
    if (hours > 23 || minutes > 59) return null;
    offsetMinutes = (zone[0] === "-" ? -1 : 1) * (hours * 60 + minutes);
  }
  const nanos = Number(fraction.padEnd(9, "0"));
  const millis = local.getTime() - offsetMinutes * 60_000 + Math.floor(nanos / 1_000_000);
  return { millis, subMillisNanos: nanos % 1_000_000 };
}

export function isUsableReadingCycleBounds(
  bounds: ReadingCycleBoundsLike | null | undefined,
  authorizationDenied = false,
): boolean {
  if (authorizationDenied || !bounds) return false;
  const start = parseReadingCycleInstant(bounds.startAt);
  const end = parseReadingCycleInstant(bounds.endAt);
  if (!start || !end) return false;
  const lower = start.millis + (start.subMillisNanos > 0 ? 1 : 0);
  return lower < end.millis;
}
