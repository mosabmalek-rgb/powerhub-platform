// Bundled exclusively by the disposable browser harness, never by the app.
// The runner pins the public key and the authenticated fixture scope independently
// of the grant. No application routes, access tokens or sync workers are loaded.
import { verifyOfflineReadingGrant, type OfflineReadingBinding } from "../../shared/offline-reading-grant";
import { enqueueReading, listQueuedReadings } from "../../client/src/lib/offline-reading-queue";
import { getSyncMetadata } from "../../client/src/lib/offline-sync-metadata";

export async function proveOfflineOutbox(fixture: {
  token: string; publicKey: JsonWebKey; binding: OfflineReadingBinding;
  userPk: number; subscriberId: number; expiresAt: number;
}) {
  const { token, publicKey, binding, userPk, subscriberId, expiresAt } = fixture;
  const pin = await crypto.subtle.importKey("jwk", publicKey, { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
  const operation = crypto.randomUUID();
  const at = Math.floor(Date.now() / 1000);
  const scope = { userId: userPk, siteId: binding.siteId };
  const save = async (candidate: OfflineReadingBinding, clock: number) => {
    // The proof never treats the grant as an access token or network permission.
    const allowed = await verifyOfflineReadingGrant(token, pin, candidate, clock);
    if (!allowed || allowed.expiresAt !== expiresAt || navigator.onLine) return false;
    const saved = await enqueueReading({ ...scope, tenantId: binding.tenantId, subscriberId,
      clientOperationId: operation, readingValue: "123.45", readingAt: new Date(clock * 1000).toISOString(),
      captureMethod: "manual" });
    return saved.status === "pending";
  };
  const emptyInitial = (await listQueuedReadings(scope)).length === 0;
  const wrongDeviceDenied = !await save({ ...binding, deviceId: crypto.randomUUID() }, at);
  const wrongIdentityDenied = !await save({ ...binding, userId: crypto.randomUUID() }, at);
  const wrongSiteDenied = !await save({ ...binding, siteId: binding.siteId + 1 }, at);
  const expiryDenied = !await save(binding, expiresAt);
  const deniedBeforeWrite = (await listQueuedReadings(scope)).length === 0;
  const saved = await save(binding, at);
  const replay = await save(binding, at);
  const rows = await listQueuedReadings(scope);
  const metadata = await getSyncMetadata(operation, scope);
  return {
    disconnected: !navigator.onLine, emptyInitial, wrongDeviceDenied, wrongIdentityDenied, wrongSiteDenied,
    expiryDenied, deniedBeforeWrite, saved, replay,
    oneExactReading: rows.length === 1 && rows[0].clientOperationId === operation &&
      rows[0].readingValue === "123.45" && rows[0].subscriberId === subscriberId &&
      rows[0].tenantId === binding.tenantId && rows[0].status === "pending",
    neverAttempted: metadata?.outcome === "pending" && metadata.attempts === 0,
  };
}

// Test-only contract for ordinary clock rollback. A trusted browser storage
// context is assumed; this does not claim resistance to storage tampering.
async function observeColdGrantClock(token: string, now: number) {
  if (!Number.isSafeInteger(now) || now <= 0) throw new Error("Invalid disposable clock");
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(token));
  const key = Array.from(new Uint8Array(digest), b => b.toString(16).padStart(2, "0")).join("");
  return new Promise<number>((resolve, reject) => {
    const opening = indexedDB.open("cba-cold-fixture-clock", 1);
    opening.onupgradeneeded = () => opening.result.createObjectStore("observed");
    opening.onerror = () => reject(new Error("Disposable clock storage unavailable"));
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
      tx.onabort = () => { db.close(); reject(new Error("Disposable clock transaction aborted")); };
    };
  });
}

export async function inspectColdClock({
  publicKey, binding, expiresAt,
}: Omit<Parameters<typeof proveOfflineOutbox>[0], "token">, now: number) {
  if (navigator.onLine) throw new Error("Clock proof requires an offline document");
  const cache = await caches.open("cba-cold-fixture-grant");
  const token = await (await cache.match("./local-grant"))?.text();
  if (!token) throw new Error("Missing disposable grant");
  const pin = await crypto.subtle.importKey("jwk", publicKey,
    { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
  const floor = await observeColdGrantClock(token, now);
  const valid = await verifyOfflineReadingGrant(token, pin, binding, floor);
  return { allowed: valid?.expiresAt === expiresAt, floorReachedExpiry: floor >= expiresAt };
}

// This disposable cold-shell evidence never reads an app auth session, and
// restores only the prior pending reading, not general app access.
export async function inspectColdOutbox({
  publicKey, binding, userPk, subscriberId, expiresAt,
}: Omit<Parameters<typeof proveOfflineOutbox>[0], "token">) {
  const cache = await caches.open("cba-cold-fixture-grant");
  const token = await (await cache.match("./local-grant"))?.text();
  if (!token) throw new Error("Missing disposable grant");
  const pin = await crypto.subtle.importKey("jwk", publicKey,
    { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
  const now = Math.floor(Date.now() / 1000);
  const valid = await verifyOfflineReadingGrant(token, pin, binding, now);
  const expired = await verifyOfflineReadingGrant(token, pin, binding, expiresAt);
  const scope = { userId: userPk, siteId: binding.siteId };
  const rows = valid ? await listQueuedReadings(scope) : [];
  const [row] = rows;
  const metadata = row && await getSyncMetadata(row.clientOperationId, scope);
  return {
    disconnected: !navigator.onLine,
    controlled: navigator.serviceWorker.controller?.scriptURL.endsWith("/__cba-offline-cold/worker.js") === true,
    valid: valid?.expiresAt === expiresAt,
    expiryDenied: !expired,
    pendingSurvives: rows.length === 1 && row.status === "pending" &&
      row.subscriberId === subscriberId && row.readingValue === "123.45" &&
      row.tenantId === binding.tenantId,
    neverAttempted: metadata?.outcome === "pending" && metadata.attempts === 0,
  };
}
