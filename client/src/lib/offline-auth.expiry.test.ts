// @vitest-environment node
import { webcrypto } from "node:crypto";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { getValidOfflineAuthLease, OFFLINE_AUTH_LEASE_MS, renewOfflineAuthLease, revokeOfflineAuthLease } from "./offline-auth";

// Limited IndexedDB adapter for the real lease module. Crypto and production
// lease decisions remain real; this does not simulate browser startup or RLS.
function leaseStorage() {
  const stores = new Map<string, Map<string, unknown>>([
    ["keys", new Map()], ["lease", new Map()],
  ]);
  const keyInstalls: string[] = [];
  return {
    keyInstalls,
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
                    const read = { onsuccess: () => {}, result: undefined as unknown };
                    queueMicrotask(() => { read.result = store.get(key); read.onsuccess(); tx.oncomplete(); });
                    return read;
                  },
                  add(row: { id: string }) {
                    if (store.has(row.id)) throw new Error("duplicate key");
                    keyInstalls.push(row.id);
                    store.set(row.id, structuredClone(row));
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
  beforeEach(() => {
    vi.stubEnv("VITE_SUPABASE_URL", "https://trial-auth.invalid");
    const values = new Map<string, string>();
    vi.stubGlobal("window", { localStorage: {
      getItem: (key: string) => values.get(key) ?? null,
      setItem: (key: string, value: string) => { values.set(key, value); },
    } });
  });
  afterEach(() => {
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
    vi.unstubAllEnvs();
  });

  it("keeps one authoritative signing key when two first renewals overlap", async () => {
    const storage = leaseStorage();
    vi.stubGlobal("indexedDB", storage.indexedDB);
    vi.stubGlobal("crypto", webcrypto);
    vi.stubGlobal("navigator", { onLine: true });
    const generate = webcrypto.subtle.generateKey.bind(webcrypto.subtle);
    let pending = 0;
    let unblock!: () => void;
    const bothGenerating = new Promise<void>((resolve) => { unblock = resolve; });
    const generateSpy = vi.spyOn(webcrypto.subtle, "generateKey").mockImplementation(async () => {
      if (++pending === 2) unblock();
      await bothGenerating;
      return generate({ name: "HMAC", hash: "SHA-256" }, false, ["sign", "verify"]);
    });
    const leases = await Promise.all([
      renewOfflineAuthLease("disposable-user"),
      renewOfflineAuthLease("disposable-user"),
    ]);
    expect(generateSpy).toHaveBeenCalledTimes(2);
    expect(storage.keyInstalls).toEqual(["device-hmac"]);
    expect(leases.every(Boolean)).toBe(true);
    expect(leases).toContainEqual(await getValidOfflineAuthLease("disposable-user"));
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

  it("requires a fresh online lease when the same web origin switches projects", async () => {
    const storage = leaseStorage();
    vi.stubGlobal("indexedDB", storage.indexedDB);
    vi.stubGlobal("crypto", webcrypto);
    const connectivity = { onLine: true };
    vi.stubGlobal("navigator", connectivity);
    const prior = await renewOfflineAuthLease("same-user");
    expect(prior).not.toBeNull();
    const row = storage.lease.get("active") as Record<string, unknown>;
    expect(row.projectOrigin).toBe("https://trial-auth.invalid");
    connectivity.onLine = false;
    vi.stubEnv("VITE_SUPABASE_URL", "https://clean-auth.invalid/");
    expect(await getValidOfflineAuthLease("same-user")).toBeNull();
    expect(storage.lease.get("active")).toEqual(row);
    expect(await renewOfflineAuthLease("same-user")).toBeNull();
    storage.lease.set("active", { ...row, projectOrigin: "https://clean-auth.invalid" });
    expect(await getValidOfflineAuthLease("same-user")).toBeNull();
    delete row.projectOrigin;
    storage.lease.set("active", row);
    expect(await getValidOfflineAuthLease("same-user")).toBeNull();
    connectivity.onLine = true;
    const renewed = await renewOfflineAuthLease("same-user");
    expect(renewed).not.toBeNull();
    connectivity.onLine = false;
    expect(await getValidOfflineAuthLease("same-user")).toEqual(renewed);
  });

  it("rejects an old signed row after logout and accepts a freshly issued lease", async () => {
    const storage = leaseStorage();
    vi.stubGlobal("indexedDB", storage.indexedDB);
    vi.stubGlobal("crypto", webcrypto);
    vi.stubGlobal("navigator", { onLine: true });
    expect(await renewOfflineAuthLease("disposable-user")).not.toBeNull();
    const oldRow = storage.lease.get("active");
    await revokeOfflineAuthLease();
    storage.lease.set("active", oldRow); // A late write of the original row.
    expect(await getValidOfflineAuthLease("disposable-user")).toBeNull();
    const renewed = await renewOfflineAuthLease("disposable-user");
    expect(renewed).not.toBeNull();
    expect(await getValidOfflineAuthLease("disposable-user")).toEqual(renewed);
  });
});

it("denies a signed lease if the clock goes before its issuance", async () => {
  const storage = leaseStorage();
  vi.stubGlobal("indexedDB", storage.indexedDB);
  vi.stubGlobal("crypto", webcrypto);
  vi.stubGlobal("navigator", { onLine: true });
  const values = new Map<string,string>();
  vi.stubGlobal("window", { localStorage: { getItem: (key: string) => values.get(key) ?? null } });
  vi.stubEnv("VITE_SUPABASE_URL", "http://127.0.0.1:54321");
  const issued = 1_820_000_000_000;
  const clock = vi.spyOn(Date,"now").mockReturnValue(issued);
  try {
    const lease = await renewOfflineAuthLease("disposable-user");
    expect(lease?.issuedAt).toBe(issued);
    expect(await getValidOfflineAuthLease("disposable-user")).toEqual(lease);
    clock.mockReturnValue(issued-1);
    expect(await getValidOfflineAuthLease("disposable-user")).toBeNull();
    clock.mockReturnValue(issued);
    expect(await getValidOfflineAuthLease("disposable-user")).toEqual(lease);
  } finally {
    clock.mockRestore();
    vi.unstubAllGlobals();
    vi.unstubAllEnvs();
  }
});
