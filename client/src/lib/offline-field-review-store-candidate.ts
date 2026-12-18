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
type PendingFieldReading = ManualReadingDraft & { scope: FieldScope; status: "pending"; attempts: 0 };
const fieldScope = (binding: OfflineReadingBinding): FieldScope => [
  binding.userId, binding.userPk, binding.tenantId, binding.siteId, binding.deviceId,
  binding.cycleKey, binding.cycleStartAt, binding.cycleEndAt,
];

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
      const prior: PendingFieldReading | undefined = request.result;
      if (prior) {
        result(Array.isArray(prior.scope) && JSON.stringify(prior.scope) === JSON.stringify(row.scope) &&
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
    request.onsuccess = () => result(request.result);
  });
}
