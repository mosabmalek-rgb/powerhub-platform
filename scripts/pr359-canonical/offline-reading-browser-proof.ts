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
