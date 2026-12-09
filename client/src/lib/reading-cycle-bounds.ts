import { parseReadingCycleInstant } from "../../../shared/reading-cycle-instant";
export { parseReadingCycleInstant } from "../../../shared/reading-cycle-instant";

export type ReadingCycleBoundsLike = {
  startAt?: unknown;
  endAt?: unknown;
};


export function isUsableReadingCycleBounds(
  bounds: ReadingCycleBoundsLike | null | undefined,
  authorizationDenied = false,
): boolean {
  if (authorizationDenied || !bounds) return false;
  const start = parseReadingCycleInstant(bounds.startAt);
  const end = parseReadingCycleInstant(bounds.endAt);
  if (!start || !end) return false;
  const lower = start.millis + (start.subMillisNanos > 0 ? 1 : 0);
  return lower >= 0 && lower < end.millis;
}
