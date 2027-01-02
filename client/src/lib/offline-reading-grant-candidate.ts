import { verifyOfflineReadingGrant, type OfflineReadingBinding } from "@shared/offline-reading-grant";
import { verifyOfflineReadingRoster, type OfflineReadingRoster } from "@shared/offline-reading-roster";
import { readPendingFieldReadings, retainPendingFieldReading, runFieldReadingStore, type ManualReadingDraft } from "./offline-field-review-store-candidate";

/** Local candidate route and isolated queue only. Pins must be derived
 * independently from trusted application configuration. */
export type OfflineReadingPins = Readonly<{
  publicKey: CryptoKey;
  binding: OfflineReadingBinding;
  expiresAt: number;
  roster: OfflineReadingRoster;
}>;

// Ordinary rollback protection; browser storage integrity is assumed.
async function observeGrantClock(pins: OfflineReadingPins, now: number) {
  if (!Number.isSafeInteger(now) || now <= 0) throw new Error("Invalid offline reading clock");
  const { userId, userPk, deviceId, tenantId, siteId, cycleKey, cycleStartAt, cycleEndAt } = pins.binding;
  const scope = JSON.stringify([userId, userPk, deviceId, tenantId, siteId, cycleKey, cycleStartAt, cycleEndAt, pins.expiresAt]);
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(scope));
  const key = Array.from(new Uint8Array(digest), b => b.toString(16).padStart(2, "0")).join("");
  return runFieldReadingStore<number>("powerhub-candidate-reading-grant-clock", "observed", "readwrite",
    db => { db.createObjectStore("observed"); }, (store, result) => {
      const read = store.get(key);
      read.onsuccess = () => {
        const prior = read.result;
        if (prior !== undefined && (!Number.isSafeInteger(prior) || prior <= 0)) {
          store.transaction.abort();
          return;
        }
        const floor = Math.max(prior ?? now, now);
        store.put(floor, key);
        result(floor);
      };
    });
}

/** The pinned expiry authenticates the metadata before recording observations,
 * even when an otherwise genuine grant is already expired at the current time. */
export async function inspectCandidateReadingGrant(
  token: string, pins: OfflineReadingPins, now: number,
) {
  if (!Number.isSafeInteger(pins.expiresAt) || pins.expiresAt <= 1) return null;
  const roster = await verifyOfflineReadingRoster(pins.publicKey, token, pins.roster);
  if (!roster) return null;
  const matchesPin = await verifyOfflineReadingGrant(token, pins.publicKey, pins.binding, pins.expiresAt - 1);
  if (matchesPin?.expiresAt !== pins.expiresAt) return null;
  try {
    const floor = await observeGrantClock(pins, now);
    // Expiry is distinct from invalid data. Expose no roster for an expired
    // grant, but allow UI to offer authenticated same-cycle review recovery.
    if (floor >= pins.expiresAt) return { state: "expired", observedAt: floor } as const;
    const grant = await verifyOfflineReadingGrant(token, pins.publicKey, pins.binding, floor);
    return grant ? { state: "valid", observedAt: floor, grant: { ...grant, roster } } as const : null;
  } catch {
    return null;
  }
}

export async function authorizeCandidateReadingGrant(token: string, pins: OfflineReadingPins, now: number) {
  const inspected = await inspectCandidateReadingGrant(token, pins, now);
  return inspected?.state === "valid" ? inspected.grant : null;
}

/** Read only drafts for the verified actor/device/cycle, never the financial Outbox. */
export async function readCandidateGrantReadings(token: string, pins: OfflineReadingPins) {
  const grant = await authorizeCandidateReadingGrant(token, pins, Math.floor(Date.now() / 1000));
  if (!grant) return [];
  return (await readPendingFieldReadings(pins.binding)).filter(row =>
    row.status === "pending" && row.attempts === 0 && grant.roster.includes(row.subscriberId));
}

/** Save a manual reading only. Existing sync workers cannot see this queue
 * and there is no grant-based route entry, invoice creation or upload. */
export async function enqueueCandidateGrantReading(
  token: string, pins: OfflineReadingPins, draft: ManualReadingDraft,
  admission?: Readonly<{ stillCurrent: () => boolean; leaseExpiresAt: () => Promise<number | undefined> }>,
) {
  if (typeof navigator === "undefined" || navigator.onLine !== false) return false;
  const { subscriberId, clientOperationId, readingValue, readingAt } = draft;
  if (!Number.isSafeInteger(subscriberId) || subscriberId <= 0 ||
      !/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/.test(clientOperationId) || clientOperationId.length !== 36 ||
      typeof readingValue !== "string" || !/^\d{1,16}(?:\.\d{1,2})?(?![\s\S])/.test(readingValue) ||
      typeof readingAt !== "string") return false;
  const captureMs = Date.parse(readingAt);
  const capture = Math.floor(captureMs / 1000);
  const nowMs = Date.now();
  const captureMonotonicMs = performance.now();
  const now = Math.floor(nowMs / 1000);
  if (!Number.isFinite(captureMs) || new Date(captureMs).toISOString() !== readingAt || captureMs > nowMs) return false;
  const inspection = await inspectCandidateReadingGrant(token, pins, now);
  if (inspection?.state !== "valid" || !inspection.grant.roster.includes(subscriberId) ||
      !await verifyOfflineReadingGrant(token, pins.publicKey, pins.binding, capture)) return false;
  if (admission && !admission.stillCurrent()) return false;
  const leaseExpiresAt = admission ? await admission.leaseExpiresAt() : undefined;
  const mayWrite = () => {
    // The device wall clock can move backward while the signed grant,
    // local session or IndexedDB write is being checked. Never extend
    // this capture beyond either originally observed deadline.
    const elapsed = Math.max(0, performance.now() - captureMonotonicMs);
    const observed = Math.max(Date.now(), Math.max(nowMs, inspection.observedAt * 1000) + elapsed);
    return navigator.onLine === false && observed < pins.expiresAt * 1000 &&
      (!admission || (typeof leaseExpiresAt === "number" && Number.isSafeInteger(leaseExpiresAt) &&
        observed < leaseExpiresAt && admission.stillCurrent()));
  };
  if (!mayWrite()) return false;
  const { userId, userPk, tenantId, siteId, deviceId, cycleKey, cycleStartAt, cycleEndAt } = pins.binding;
  return retainPendingFieldReading(
    { userId, userPk, tenantId, siteId, deviceId, cycleKey, cycleStartAt, cycleEndAt },
    { subscriberId, clientOperationId, readingValue, readingAt },
    mayWrite,
  );
}
