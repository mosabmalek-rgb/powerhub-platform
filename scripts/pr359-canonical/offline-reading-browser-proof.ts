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
