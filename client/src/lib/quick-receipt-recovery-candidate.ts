import { createQuickReceiptJournal } from "./quick-receipt-journal";

type Scope = Readonly<{
  projectRef: string; tenantId: number; actorId: number; siteId: number;
  expectedAuthUserId: string;
}>;
type Store = Pick<Storage, "getItem" | "setItem" | "removeItem">;
type Locks = { request<T>(name: string, fn: () => Promise<T> | T): Promise<T> };
const uuid = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/;

// Unmounted candidate. The caller must capture a fresh immutable scope object
// on every auth/project/tenant/site generation, even when IDs later match.
// The read transport must bind the exact trusted project + authenticated actor
// and site permission, compare expectedAuthUserId against the server context,
// and derive tenant from the current site guard. No writer or resend API.
// Only this adapter may mutate its namespace, under the same Web Lock.
// Without locks or a positive committed receipt, retain the UUID for review.
export function createCandidateQuickReceiptRecovery(
  storage: Store, locks: Locks | null, captured: Scope, current: () => Scope | null,
  readReceipt: (binding: Scope, operationId: string) => PromiseLike<unknown>,
) {
  const { projectRef, tenantId, actorId, siteId, expectedAuthUserId } = captured;
  if (typeof projectRef !== "string" || projectRef.length !== 20 || !/^[a-z0-9]{20}$/.test(projectRef)
    || !Number.isSafeInteger(tenantId) || tenantId <= 0
    || typeof expectedAuthUserId !== "string" || expectedAuthUserId.length !== 36 || !uuid.test(expectedAuthUserId)) {
    throw new TypeError("Invalid receipt recovery scope");
  }
  const binding = Object.freeze({ projectRef, tenantId, actorId, siteId, expectedAuthUserId });
  const stem = `powerhub.quick-receipt.scope.v1:${projectRef}:${tenantId}:${expectedAuthUserId}:`;
  const lockName = `${stem}${actorId}:${siteId}`;
  const journal = createQuickReceiptJournal({
    getItem: key => storage.getItem(stem + key),
    setItem: (key, value) => storage.setItem(stem + key, value),
    removeItem: key => storage.removeItem(stem + key),
  }, actorId, siteId);

  function active() {
    try {
      const scope = current();
      return scope === captured && scope.projectRef === projectRef && scope.tenantId === tenantId
        && scope.actorId === actorId && scope.siteId === siteId && scope.expectedAuthUserId === expectedAuthUserId;
    } catch {
      return false;
    }
  }

  return {
    read: () => active() ? journal.read() : { state: "unavailable" } as const,
    async remember(operationId: string) {
      try {
        return !!locks && active() && await locks.request(lockName, () => active() && journal.stage(operationId));
      } catch {
        return false;
      }
    },
    async resolve(): Promise<"cleared" | "unresolved"> {
      if (!locks || !active()) return "unresolved";
      try {
        const pending = journal.read();
        if (pending.state !== "pending") return "unresolved";
        const reply = await readReceipt(binding, pending.operationId);
        if (!active()) return "unresolved";
        // Do not hold the lock across the network. The final proof is usable
        // only for the very same UUID under the original live generation.
        return await locks.request(lockName, () => journal.resolve(
          (site, operationId) => Promise.resolve(site === siteId && operationId === pending.operationId ? reply : null),
          active,
        ));
      } catch {
        return "unresolved";
      }
    },
  };
}
