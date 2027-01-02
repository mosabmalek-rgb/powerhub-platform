const DATABASE_NAME = "powerhub-offline-auth";
const DATABASE_VERSION = 1;
const LEASE_STORE = "lease";
const KEY_STORE = "keys";
const LEASE_KEY = "active";
const DEVICE_KEY = "device-hmac";
const DEVICE_ID_KEY = "device-id";
const DEVICE_ID_FALLBACK_KEY = "powerhub:device-id";
const LEASE_REVOCATION_FENCE_KEY = "powerhub:offline-auth:revocation-fence";

// null is the legacy never-revoked origin; undefined is unavailable/invalid.
export function readOfflineAuthRevocationFence(): string | null | undefined {
  try {
    const fence = window.localStorage.getItem(LEASE_REVOCATION_FENCE_KEY);
    return fence === null || (fence.length === 36 && /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/.test(fence)) ? fence : undefined;
  } catch { return undefined; }
}

let memoryDeviceId: string | null = null;
let deviceIdPromise: Promise<string> | null = null;

export const OFFLINE_AUTH_LEASE_MS = 48 * 60 * 60 * 1000;

export type OfflineAuthLease = {
  userId: string;
  issuedAt: number;
  expiresAt: number;
};

type ProjectLease = OfflineAuthLease & { projectOrigin: string; revocationFence?: string };

function currentOfflineAuthProjectOrigin(value: unknown = import.meta.env?.VITE_SUPABASE_URL): string | null {
  if (typeof value !== "string" || !value ||
      !/^https?:\/\/[^/?#@\\\s]+\/?$/i.test(value)) return null;
  try {
    const url = new URL(value);
    if (!url.hostname || url.username || url.password || url.pathname !== "/" ||
        url.search || url.hash) return null;
    return url.origin;
  } catch { return null; }
}

export function projectScopedOfflineDatabase(baseName: string, configuredUrl?: string): string {
  const origin = currentOfflineAuthProjectOrigin(configuredUrl);
  if (!origin) throw new Error("Offline storage requires a valid Supabase project origin.");
  return baseName + ":project:" + encodeURIComponent(origin);
}

// The clean Pages build enables a separate outbox and operation-ID database.
// Legacy deployments retain their stores so a normal update never strands drafts.
export function isCleanOfflineWorkspace(): boolean {
  return import.meta.env?.VITE_POWERHUB_CLEAN_OFFLINE_WORKSPACE === "1";
}

export function offlineWorkspaceDatabaseName(
  baseName: string,
  clean = isCleanOfflineWorkspace(),
  configuredUrl?: string,
): string {
  return clean ? projectScopedOfflineDatabase(baseName, configuredUrl) : baseName;
}

type StoredLease = ProjectLease & {
  id: typeof LEASE_KEY;
  signature: string;
};

type StoredKey = {
  id: typeof DEVICE_KEY;
  key: CryptoKey;
};

type StoredDeviceId = {
  id: typeof DEVICE_ID_KEY;
  value: string;
};

function assertBrowserCrypto() {
  if (typeof crypto === "undefined" || !crypto.subtle) {
    throw new Error("هذا المتصفح لا يدعم المصادقة المحلية الآمنة.");
  }
}

function assertIndexedDb() {
  if (typeof indexedDB === "undefined") {
    throw new Error("لا يدعم هذا المتصفح التخزين المحلي للمصادقة دون اتصال.");
  }
}

function openDatabase() {
  assertIndexedDb();
  return new Promise<IDBDatabase>((resolve, reject) => {
    const request = indexedDB.open(DATABASE_NAME, DATABASE_VERSION);
    request.onupgradeneeded = () => {
      const database = request.result;
      if (!database.objectStoreNames.contains(LEASE_STORE)) {
        database.createObjectStore(LEASE_STORE, { keyPath: "id" });
      }
      if (!database.objectStoreNames.contains(KEY_STORE)) {
        database.createObjectStore(KEY_STORE, { keyPath: "id" });
      }
    };
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(request.error ?? new Error("تعذر فتح مخزن المصادقة المحلية."));
  });
}

async function readRecord<T>(storeName: string, key: IDBValidKey): Promise<T | undefined> {
  const database = await openDatabase();
  return new Promise<T | undefined>((resolve, reject) => {
    const transaction = database.transaction(storeName, "readonly");
    const request = transaction.objectStore(storeName).get(key);
    request.onsuccess = () => resolve(request.result as T | undefined);
    request.onerror = () => reject(request.error ?? new Error("تعذر قراءة بيانات المصادقة المحلية."));
    transaction.oncomplete = () => database.close();
    transaction.onerror = () => {
      database.close();
      reject(transaction.error ?? new Error("تعذر إكمال قراءة المصادقة المحلية."));
    };
  });
}

async function writeRecord(storeName: string, value: unknown) {
  const database = await openDatabase();
  return new Promise<void>((resolve, reject) => {
    const transaction = database.transaction(storeName, "readwrite");
    transaction.objectStore(storeName).put(value);
    transaction.oncomplete = () => {
      database.close();
      resolve();
    };
    transaction.onerror = () => {
      database.close();
      reject(transaction.error ?? new Error("تعذر حفظ المصادقة المحلية."));
    };
  });
}

// Two tabs can bootstrap together. Never overwrite the device identity or
// the non-extractable key that another tab already started using.
async function installDeviceRecord<T extends { id: string }>(record: T): Promise<T> {
  const database = await openDatabase();
  try {
    const installed = await new Promise<T>((resolve, reject) => {
      const transaction = database.transaction(KEY_STORE, "readwrite");
      const store = transaction.objectStore(KEY_STORE);
      let winner: T;
      const request = store.get(record.id);
      request.onsuccess = () => {
        const existing = request.result as T | undefined;
        winner = existing ?? record;
        if (existing === undefined) store.add(record);
      };
      transaction.oncomplete = () => resolve(winner);
      transaction.onabort = () => reject(transaction.error ?? new Error("تعذر حفظ هوية الجهاز."));
    });
    return installed;
  } finally {
    database.close();
  }
}

async function deleteRecord(storeName: string, key: IDBValidKey) {
  const database = await openDatabase();
  return new Promise<void>((resolve, reject) => {
    const transaction = database.transaction(storeName, "readwrite");
    transaction.objectStore(storeName).delete(key);
    transaction.oncomplete = () => {
      database.close();
      resolve();
    };
    transaction.onerror = () => {
      database.close();
      reject(transaction.error ?? new Error("تعذر إلغاء المصادقة المحلية."));
    };
  });
}

async function deleteObservedExpiredLease(observed: StoredLease) {
  const database = await openDatabase();
  try {
    await new Promise<void>((resolve, reject) => {
      const transaction = database.transaction(LEASE_STORE, "readwrite");
      const store = transaction.objectStore(LEASE_STORE);
      const request = store.get(LEASE_KEY);
      request.onsuccess = () => {
        const current = request.result as StoredLease | undefined;
        if (current && current.userId === observed.userId &&
          current.issuedAt === observed.issuedAt && current.expiresAt === observed.expiresAt &&
          current.signature === observed.signature && current.revocationFence === observed.revocationFence &&
          current.projectOrigin === observed.projectOrigin) {
          store.delete(LEASE_KEY);
        }
      };
      transaction.oncomplete = () => resolve();
      transaction.onabort = () => reject(transaction.error ?? new Error("تعذر إلغاء صلاحية الدخول المحلية."));
    });
  } finally {
    database.close();
  }
}

async function getDeviceId() {
  const stored = await readRecord<StoredDeviceId>(KEY_STORE, DEVICE_ID_KEY);
  if (stored?.value && /^[0-9a-f-]{36}$/i.test(stored.value)) return stored.value;
  const value = crypto.randomUUID();
  return (await installDeviceRecord({ id: DEVICE_ID_KEY, value } satisfies StoredDeviceId)).value;
}

function readLocalStorageDeviceId() {
  try {
    const stored = window.localStorage.getItem(DEVICE_ID_FALLBACK_KEY);
    return stored && /^[0-9a-f-]{36}$/i.test(stored) ? stored : null;
  } catch {
    return null;
  }
}

function persistLocalStorageDeviceId(value: string) {
  try {
    window.localStorage.setItem(DEVICE_ID_FALLBACK_KEY, value);
  } catch {
    // Private browsing or disabled storage is handled by the memory fallback.
  }
  memoryDeviceId = value;
}

function getFallbackDeviceId() {
  if (memoryDeviceId) return memoryDeviceId;
  const stored = readLocalStorageDeviceId();
  if (stored) {
    memoryDeviceId = stored;
    return stored;
  }
  const value = crypto.randomUUID();
  persistLocalStorageDeviceId(value);
  return value;
}

async function resolvePowerHubDeviceId() {
  assertBrowserCrypto();

  // Keep one browser identity even if IndexedDB is temporarily unavailable.
  // Generating a different fallback ID makes the server treat this browser as
  // a second device and can create a login -> workspace -> login loop.
  if (memoryDeviceId) return memoryDeviceId;
  const localStorageId = readLocalStorageDeviceId();
  if (localStorageId) {
    memoryDeviceId = localStorageId;
    return localStorageId;
  }

  try {
    assertIndexedDb();
    const indexedDbId = await getDeviceId();
    persistLocalStorageDeviceId(indexedDbId);
    return indexedDbId;
  } catch {
    return getFallbackDeviceId();
  }
}

export function getPowerHubDeviceId() {
  if (deviceIdPromise) return deviceIdPromise;
  deviceIdPromise = resolvePowerHubDeviceId().finally(() => {
    deviceIdPromise = null;
  });
  return deviceIdPromise;
}

async function getDeviceKey() {
  assertBrowserCrypto();
  const stored = await readRecord<StoredKey>(KEY_STORE, DEVICE_KEY);
  if (stored?.key) return stored.key;

  const key = await crypto.subtle.generateKey(
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign", "verify"],
  ) as CryptoKey;

  return (await installDeviceRecord({ id: DEVICE_KEY, key } satisfies StoredKey)).key;
}

function leasePayload(lease: ProjectLease) {
  return JSON.stringify([
    "powerhub-offline-auth-v3", lease.projectOrigin, lease.userId,
    lease.issuedAt, lease.expiresAt, lease.revocationFence ?? null,
  ]);
}

function bytesToBase64Url(bytes: Uint8Array) {
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
}

function base64UrlToBytes(value: string) {
  const normalized = value.replace(/-/g, "+").replace(/_/g, "/");
  const padded = normalized + "=".repeat((4 - (normalized.length % 4)) % 4);
  const binary = atob(padded);
  return Uint8Array.from(binary, (character) => character.charCodeAt(0));
}

async function signLease(lease: ProjectLease) {
  const key = await getDeviceKey();
  const data = new TextEncoder().encode(leasePayload(lease));
  const signature = await crypto.subtle.sign("HMAC", key, data);
  return bytesToBase64Url(new Uint8Array(signature));
}

async function verifyLease(lease: StoredLease) {
  try {
    const key = await getDeviceKey();
    const data = new TextEncoder().encode(leasePayload(lease));
    return await crypto.subtle.verify("HMAC", key, base64UrlToBytes(lease.signature), data);
  } catch {
    return false;
  }
}

/**
 * Creates or renews the local 48-hour offline access lease.
 * This function must only be called after a successful online Supabase
 * authentication/validation. It refuses to renew while the browser reports
 * itself offline.
 */
export async function renewOfflineAuthLease(userId: string): Promise<OfflineAuthLease | null> {
  if (!userId || (typeof navigator !== "undefined" && navigator.onLine === false)) {
    return null;
  }

  try {
    const fence = readOfflineAuthRevocationFence();
    if (fence === undefined) return null;
    const projectOrigin = currentOfflineAuthProjectOrigin();
    if (!projectOrigin) return null;
    const issuedAt = Date.now();
    const lease: OfflineAuthLease = {
      userId,
      issuedAt,
      expiresAt: issuedAt + OFFLINE_AUTH_LEASE_MS,
    };
    const bound: ProjectLease = { ...lease, projectOrigin, ...(fence === null ? {} : { revocationFence: fence }) };
    const signature = await signLease(bound);
    if (readOfflineAuthRevocationFence() !== fence) return null;
    await writeRecord(LEASE_STORE, { id: LEASE_KEY, ...bound, signature } satisfies StoredLease);
    return readOfflineAuthRevocationFence() === fence ? lease : null;
  } catch {
    return null;
  }
}

export async function getValidOfflineAuthLease(expectedUserId?: string): Promise<OfflineAuthLease | null> {
  try {
    const fence = readOfflineAuthRevocationFence();
    if (fence === undefined) return null;
    const projectOrigin = currentOfflineAuthProjectOrigin();
    if (!projectOrigin) return null;
    const stored = await readRecord<StoredLease>(LEASE_STORE, LEASE_KEY);
    // Legacy leases cannot prove which project authenticated them. Do not
    // hydrate them on a clean launch; leave storage and pending drafts intact.
    if (!stored || stored.projectOrigin !== projectOrigin) return null;
    const observedAt = Date.now();
    if (observedAt < stored.issuedAt) return null;
    if (stored.expiresAt <= observedAt) {
      // An observed expired lease must not revive if the clock goes back,
      // but its cleanup may not delete a newer row written by another tab.
      await deleteObservedExpiredLease(stored);
      return null;
    }

    if (expectedUserId && stored.userId !== expectedUserId) {
      return null;
    }

    if ((stored.revocationFence ?? null) !== fence || !(await verifyLease(stored)) ||
        readOfflineAuthRevocationFence() !== fence) return null;
    const verifiedAt = Date.now();
    if (verifiedAt < stored.issuedAt) return null;
    if (stored.expiresAt <= verifiedAt) {
      await deleteObservedExpiredLease(stored);
      return null;
    }

    return {
      userId: stored.userId,
      issuedAt: stored.issuedAt,
      expiresAt: stored.expiresAt,
    };
  } catch {
    return null;
  }
}

export async function revokeOfflineAuthLease() {
  // Publish the new fence before awaiting the separate IndexedDB deletion.
  try { window.localStorage.setItem(LEASE_REVOCATION_FENCE_KEY, crypto.randomUUID()); } catch { /* still delete lease */ }
  try {
    await deleteRecord(LEASE_STORE, LEASE_KEY);
  } catch {
    // Best effort only. The lease has no server-side authority.
  }
}
