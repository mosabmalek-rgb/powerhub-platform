import { verifyOfflineReadingGrant, type OfflineReadingBinding } from "@shared/offline-reading-grant";
import { verifyOfflineReadingRoster, type OfflineReadingRoster } from "@shared/offline-reading-roster";
import { readPendingFieldReadings, retainPendingFieldReading, type ManualReadingDraft } from "./offline-field-review-store-candidate";

/** Candidate only: no app route, session, or sync worker uses this helper.
 * Pins must be derived independently from trusted authenticated bootstrap. */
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
  return new Promise<number>((resolve, reject) => {
    const opening = indexedDB.open("powerhub-candidate-reading-grant-clock", 1);
    opening.onupgradeneeded = () => opening.result.createObjectStore("observed");
    opening.onerror = () => reject(new Error("Offline reading clock storage unavailable"));
    opening.onsuccess = () => {
      const db = opening.result;
      const tx = db.transaction("observed", "readwrite");
      const store = tx.objectStore("observed");
      const read = store.get(key);
      let floor: number;
      read.onsuccess = () => {
        const prior = read.result;
        if (prior !== undefined && (!Number.isSafeInteger(prior) || prior <= 0)) {
          tx.abort();
          return;
        }
        floor = Math.max(prior ?? now, now);
        store.put(floor, key);
      };
      tx.oncomplete = () => { db.close(); resolve(floor); };
      tx.onabort = () => { db.close(); reject(new Error("Offline reading clock transaction aborted")); };
    };
  });
}

/** The pinned expiry authenticates the metadata before recording observations,
 * even when an otherwise genuine grant is already expired at the current time. */
export async function authorizeCandidateReadingGrant(
  token: string, pins: OfflineReadingPins, now: number,
) {
  if (!Number.isSafeInteger(pins.expiresAt) || pins.expiresAt <= 1) return null;
  const roster = await verifyOfflineReadingRoster(pins.publicKey, token, pins.roster);
  if (!roster) return null;
  const matchesPin = await verifyOfflineReadingGrant(token, pins.publicKey, pins.binding, pins.expiresAt - 1);
  if (matchesPin?.expiresAt !== pins.expiresAt) return null;
  try {
    const floor = await observeGrantClock(pins, now);
    const grant = await verifyOfflineReadingGrant(token, pins.publicKey, pins.binding, floor);
    return grant ? { ...grant, roster } : null;
  } catch {
    return null;
  }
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
  const now = Math.floor(nowMs / 1000);
  if (!Number.isFinite(captureMs) || new Date(captureMs).toISOString() !== readingAt || captureMs > nowMs) return false;
  const grant = await authorizeCandidateReadingGrant(token, pins, now);
  if (!grant?.roster.includes(subscriberId) ||
      !await verifyOfflineReadingGrant(token, pins.publicKey, pins.binding, capture) ||
      navigator.onLine !== false || Math.floor(Date.now() / 1000) >= pins.expiresAt) return false;
  const { userId, userPk, tenantId, siteId, deviceId, cycleKey, cycleStartAt, cycleEndAt } = pins.binding;
  return retainPendingFieldReading(
    { userId, userPk, tenantId, siteId, deviceId, cycleKey, cycleStartAt, cycleEndAt },
    { subscriberId, clientOperationId, readingValue, readingAt },
  );
}
