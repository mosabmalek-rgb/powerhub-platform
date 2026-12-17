// @vitest-environment node
import { webcrypto } from "node:crypto";
import { afterEach, describe, expect, it, vi } from "vitest";
import { getValidOfflineAuthLease, OFFLINE_AUTH_LEASE_MS, renewOfflineAuthLease } from "./offline-auth";

// Limited IndexedDB adapter for the real lease module. Crypto and production
// lease decisions remain real; this does not simulate browser startup or RLS.
function leaseStorage() {
  const stores = new Map<string, Map<string, unknown>>([
    ["keys", new Map()], ["lease", new Map()],
  ]);
  return {
    lease: stores.get("lease")!,
    indexedDB: {
      open() {
        const request = {
          onsuccess: () => {},
          result: {
            close() {},
            transaction(name: string) {
              const store = stores.get(name)!;
              const tx = {
                oncomplete: () => {},
                objectStore: () => ({
                  get(key: string) {
                    const read = { onsuccess: () => {}, result: store.get(key) };
                    queueMicrotask(() => { read.onsuccess(); tx.oncomplete(); });
                    return read;
                  },
                  put(row: { id: string }) {
                    store.set(row.id, structuredClone(row));
                    queueMicrotask(() => tx.oncomplete());
                  },
                  delete(key: string) {
                    store.delete(key);
                    queueMicrotask(() => tx.oncomplete());
                  },
                }),
              };
              return tx;
            },
          },
        };
        queueMicrotask(() => request.onsuccess());
        return request;
      },
    },
  };
}

describe("signed offline lease boundary", () => {
  afterEach(() => {
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
  });

  it("accepts the signed lease one millisecond before expiry and removes it at the exact boundary", async () => {
    const storage = leaseStorage();
    vi.stubGlobal("indexedDB", storage.indexedDB);
    vi.stubGlobal("crypto", webcrypto);
    const connectivity = { onLine: true };
    vi.stubGlobal("navigator", connectivity);
    const issuedAt = 1_800_000_000_000;
    const now = vi.spyOn(Date, "now").mockReturnValue(issuedAt);
    const lease = await renewOfflineAuthLease("disposable-user");
    const expiresAt = issuedAt + 48 * 60 * 60 * 1_000;
    expect(OFFLINE_AUTH_LEASE_MS).toBe(expiresAt - issuedAt);
    expect(lease).toEqual({ userId: "disposable-user", issuedAt, expiresAt });
    expect(storage.lease.get("active")).toMatchObject({ signature: expect.any(String) });
    connectivity.onLine = false;
    now.mockReturnValue(expiresAt - 1);
    expect(await renewOfflineAuthLease("disposable-user")).toBeNull();
    expect(await getValidOfflineAuthLease("another-user")).toBeNull();
    expect(await getValidOfflineAuthLease("disposable-user")).toEqual(lease);
    now.mockReturnValue(expiresAt);
    expect(await getValidOfflineAuthLease("disposable-user")).toBeNull();
    expect(storage.lease.has("active")).toBe(false);
    now.mockReturnValue(expiresAt - 1);
    expect(await getValidOfflineAuthLease("disposable-user")).toBeNull();
  });
});
