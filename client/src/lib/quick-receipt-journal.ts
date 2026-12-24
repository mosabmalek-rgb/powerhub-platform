type Slot = { state: "empty" | "unavailable" } | { state: "pending"; operationId: string };
type StoragePort = Pick<Storage, "getItem" | "setItem" | "removeItem">;
const validId = (value: number) => Number.isSafeInteger(value) && value > 0;
const validUuid = (value: unknown): value is string => typeof value === "string" && value.length === 36
  && /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/.test(value);

function confirmsReceipt(value: unknown): boolean {
  if (!value || typeof value !== "object" || Object.getPrototypeOf(value) !== Object.prototype) return false;
  const state = Object.getOwnPropertyDescriptor(value, "state");
  return Reflect.ownKeys(value).length === 1 && state?.value === "confirmed";
}

// Candidate only: same-tab storage, authenticated actor/site, and UUID only.
// Do not mount before server status and unresolved-attempt reconciliation exist.
export function createQuickReceiptJournal(storage: StoragePort, actorId: number, siteId: number) {
  if (!validId(actorId) || !validId(siteId)) throw new TypeError("Invalid receipt scope");
  const key = `powerhub.quick-receipt.v1:${actorId}:${siteId}`;

  function read(): Slot {
    try {
      const value = storage.getItem(key);
      if (value === null) return { state: "empty" };
      return validUuid(value) ? { state: "pending", operationId: value } : { state: "unavailable" };
    } catch {
      return { state: "unavailable" };
    }
  }

  return {
    read,
    stage(operationId: string): boolean {
      if (!validUuid(operationId) || read().state !== "empty") return false;
      try {
        storage.setItem(key, operationId);
        const staged = read();
        return staged.state === "pending" && staged.operationId === operationId;
      } catch {
        return false;
      }
    },
    // isCurrent must track the live captured scope generation, not simply IDs
    // that could match again after navigation or logout.
    async resolve(
      probe: (siteId: number, operationId: string) => PromiseLike<unknown>, isCurrent: () => boolean,
    ): Promise<"cleared" | "unresolved"> {
      try {
        if (isCurrent() !== true) return "unresolved";
        const pending = read();
        if (pending.state !== "pending") return "unresolved";
        if (!confirmsReceipt(await probe(siteId, pending.operationId)) || isCurrent() !== true) return "unresolved";
        const current = read();
        if (current.state !== "pending" || current.operationId !== pending.operationId
          || isCurrent() !== true) return "unresolved";
        storage.removeItem(key);
        return read().state === "empty" ? "cleared" : "unresolved";
      } catch {
        return "unresolved";
      }
    },
  };
}
