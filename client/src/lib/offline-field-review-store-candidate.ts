// Candidate store deliberately unreachable by the generic workspace sync
// adapters: their reading_create path can issue an invoice. This DB contains
// only readings pending review, and has no automatic sender.
import type { OfflineReadingBinding } from "@shared/offline-reading-grant";

const DATABASE = "powerhub-candidate-field-review-readings-v1";
const STORE = "pending-review-drafts";

export type ManualReadingDraft = Readonly<{
  subscriberId: number;
  clientOperationId: string;
  readingValue: string;
  readingAt: string;
}>;
type FieldScope = [string, number, number, number, string, string, string, string];
type ConfirmedFieldReading = {
  scope: FieldScope; clientOperationId: string; readingId: number; status: "received";
};
type PendingFieldReading = ManualReadingDraft & { scope: FieldScope; status: "pending"; attempts: 0 };
const fieldScope = (binding: OfflineReadingBinding): FieldScope => [
  binding.userId, binding.userPk, binding.tenantId, binding.siteId, binding.deviceId,
  binding.cycleKey, binding.cycleStartAt, binding.cycleEndAt,
];

const sameScope = (a: FieldScope, b: FieldScope) => Array.isArray(a) && JSON.stringify(a) === JSON.stringify(b);

// All isolated reading stores must settle once. A blocked open may later
// succeed when a peer tab closes: never run a transaction after reporting
// failure, and abort a delayed upgrade before it can change the database.
export function runFieldReadingStore<T>(
  database: string, storeName: string, mode: IDBTransactionMode,
  upgrade: (db: IDBDatabase) => void,
  run: (store: IDBObjectStore, result: (value: T) => void) => void,
  version = 1,
): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    let settled = false;
    const fail = (message: string) => {
      if (settled) return;
      settled = true;
      reject(new Error(message));
    };
    const opening = indexedDB.open(database, version);
    opening.onblocked = () => fail("Field reading storage blocked");
    opening.onerror = () => fail("Field reading storage unavailable");
    opening.onupgradeneeded = () => {
      if (settled) { opening.transaction?.abort(); return; }
      try { upgrade(opening.result); }
      catch { opening.transaction?.abort(); fail("Field reading storage upgrade failed"); }
    };
    opening.onsuccess = () => {
      const db = opening.result;
      if (settled) { db.close(); return; }
      db.onversionchange = () => db.close();
      let tx: IDBTransaction;
      try { tx = db.transaction(storeName, mode); }
      catch { db.close(); fail("Field reading storage transaction unavailable"); return; }
      let value: T;
      let assigned = false;
      tx.oncomplete = () => {
        db.close();
        if (!assigned) { fail("Field reading storage outcome unconfirmed"); return; }
        if (!settled) { settled = true; resolve(value); }
      };
      tx.onabort = () => { db.close(); fail("Field reading storage transaction aborted"); };
      try { run(tx.objectStore(storeName), result => { value = result; assigned = true; }); }
      catch { tx.abort(); }
    };
  });
}
function useStore<T>(
  mode: IDBTransactionMode,
  run: (store: IDBObjectStore, result: (value: T) => void) => void,
) {
  return runFieldReadingStore<T>(DATABASE, STORE, mode, db => {
    const store = db.createObjectStore(STORE, { keyPath: "clientOperationId" });
    store.createIndex("scope", "scope");
  }, run);
}

export function retainPendingFieldReading(
  binding: OfflineReadingBinding, draft: ManualReadingDraft, mayWrite: () => boolean = () => true,
) {
  const row: PendingFieldReading = { scope: fieldScope(binding), ...draft, status: "pending", attempts: 0 };
  return useStore<boolean>("readwrite", (store, result) => {
    const request = store.get(row.clientOperationId);
    request.onsuccess = () => {
      // Recheck at the actual IndexedDB decision, after any queued transaction.
      if (!mayWrite()) return result(false);
      const prior: PendingFieldReading | ConfirmedFieldReading | undefined = request.result;
      if (prior) {
        result(prior.status === "pending" && sameScope(prior.scope, row.scope) &&
          prior.clientOperationId === row.clientOperationId && prior.subscriberId === row.subscriberId &&
          prior.readingValue === row.readingValue && prior.readingAt === row.readingAt &&
          prior.status === "pending" && prior.attempts === 0);
      } else {
        store.add(row);
        result(true);
      }
    };
  });
}

export function readPendingFieldReadings(binding: OfflineReadingBinding) {
  return useStore<PendingFieldReading[]>("readonly", (store, result) => {
    const request = store.index("scope").getAll(IDBKeyRange.only(fieldScope(binding)));
    request.onsuccess = () => result(request.result.filter((row: PendingFieldReading | ConfirmedFieldReading) => row.status === "pending"));
  });
}

/** Caller supplies only a receipt from its authenticated online review response.
 * A transport failure or malformed/mismatched response leaves the draft intact.
 * Replacing the row atomically keeps only a minimal receipt and prevents reuse. */
export async function acknowledgePendingFieldReading(
  binding: OfflineReadingBinding, draft: ManualReadingDraft, response: unknown,
) {
  if (typeof navigator === "undefined" || navigator.onLine !== true ||
      typeof response !== "object" || response === null) return false;
  const receipt = response as Record<string, unknown>;
  const readingId = receipt.readingId;
  if (typeof readingId !== "number" || !Number.isSafeInteger(readingId) || readingId <= 0 ||
      typeof receipt.replayed !== "boolean" ||
      !(receipt.status === "pending_review" || (receipt.replayed &&
        (receipt.status === "approved" || receipt.status === "rejected"))) ||
      receipt.siteId !== binding.siteId || receipt.subscriberId !== draft.subscriberId ||
      receipt.clientOperationId !== draft.clientOperationId ||
      receipt.readingValue !== draft.readingValue || receipt.readingAt !== draft.readingAt) return false;
  const scope = fieldScope(binding);
  const saved: ConfirmedFieldReading = { scope, clientOperationId: draft.clientOperationId, readingId, status: "received" };
  return useStore<boolean>("readwrite", (store, result) => {
    const read = store.get(saved.clientOperationId);
    read.onsuccess = () => {
      const prior: PendingFieldReading | ConfirmedFieldReading | undefined = read.result;
      if (!prior || !sameScope(prior.scope, scope)) return result(false);
      if (prior.status === "received") return result(prior.readingId === readingId);
      if (prior.clientOperationId !== draft.clientOperationId || prior.subscriberId !== draft.subscriberId ||
          prior.readingValue !== draft.readingValue || prior.readingAt !== draft.readingAt) return result(false);
      store.put(saved);
      result(true);
    };
  });
}
