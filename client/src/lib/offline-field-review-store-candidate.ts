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

function useStore<T>(
  mode: IDBTransactionMode,
  run: (store: IDBObjectStore, result: (value: T) => void) => void,
) {
  return new Promise<T>((resolve, reject) => {
    const opening = indexedDB.open(DATABASE, 1);
    opening.onupgradeneeded = () => {
      const store = opening.result.createObjectStore(STORE, { keyPath: "clientOperationId" });
      store.createIndex("scope", "scope");
    };
    opening.onerror = () => reject(new Error("Field review storage unavailable"));
    opening.onsuccess = () => {
      const db = opening.result;
      const tx = db.transaction(STORE, mode);
      let value: T;
      tx.oncomplete = () => { db.close(); resolve(value); };
      tx.onabort = () => { db.close(); reject(new Error("Field review transaction aborted")); };
      run(tx.objectStore(STORE), result => { value = result; });
    };
  });
}

export function retainPendingFieldReading(binding: OfflineReadingBinding, draft: ManualReadingDraft) {
  const row: PendingFieldReading = { scope: fieldScope(binding), ...draft, status: "pending", attempts: 0 };
  return useStore<boolean>("readwrite", (store, result) => {
    const request = store.get(row.clientOperationId);
    request.onsuccess = () => {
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
