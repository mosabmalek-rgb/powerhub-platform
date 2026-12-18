// Bundled exclusively by the disposable browser harness, never by the app.
// The runner pins the public key and the authenticated fixture scope independently
// of the grant. No application routes, access tokens or sync workers are loaded.
import { verifyOfflineReadingGrant, type OfflineReadingBinding } from "../../shared/offline-reading-grant";
import { listQueuedReadings } from "../../client/src/lib/offline-reading-queue";
import { authorizeCandidateReadingGrant, enqueueCandidateGrantReading } from "../../client/src/lib/offline-reading-grant-candidate";
import { getSyncMetadata } from "../../client/src/lib/offline-sync-metadata";

export async function proveOfflineOutbox(fixture: {
  token: string; publicKey: JsonWebKey; binding: OfflineReadingBinding;
  subscriberId: number; expiresAt: number;
}) {
  const { token, publicKey, binding, subscriberId, expiresAt } = fixture;
  const pin = await crypto.subtle.importKey("jwk", publicKey, { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
  const operation = crypto.randomUUID();
  const at = Math.floor(Date.now() / 1000);
  const scope = { userId: binding.userPk, siteId: binding.siteId };
  const save = (candidate: OfflineReadingBinding, subscriber = subscriberId, value = "123.45") =>
    enqueueCandidateGrantReading(token, {
      publicKey: pin, binding: candidate, expiresAt,
      isSubscriberInScope: id => id === subscriberId,
    }, {
      subscriberId: subscriber, clientOperationId: operation, readingValue: value,
      readingAt: new Date(at * 1000).toISOString(),
    });
  const emptyInitial = (await listQueuedReadings(scope)).length === 0;
  const wrongDeviceDenied = !await save({ ...binding, deviceId: crypto.randomUUID() });
  const wrongIdentityDenied = !await save({ ...binding, userId: crypto.randomUUID() });
  const wrongNumericIdentityDenied = !await save({ ...binding, userPk: binding.userPk + 1 });
  const wrongSiteDenied = !await save({ ...binding, siteId: binding.siteId + 1 });
  const expiryDenied = !await verifyOfflineReadingGrant(token, pin, binding, expiresAt);
  const wrongSubscriberDenied = !await save(binding, subscriberId+1);
  const deniedBeforeWrite = (await listQueuedReadings(scope)).length === 0;
  const saved = await save(binding);
  const replay = await save(binding);
  const rows = await listQueuedReadings(scope);
  const metadata = await getSyncMetadata(operation, scope);
  return {
    disconnected: !navigator.onLine, emptyInitial, wrongDeviceDenied, wrongIdentityDenied, wrongNumericIdentityDenied, wrongSiteDenied,
    expiryDenied, wrongSubscriberDenied, deniedBeforeWrite, saved, replay,
    changedReplayDenied: !await save(binding, subscriberId, "124.45"),
    oneExactReading: rows.length === 1 && rows[0].clientOperationId === operation &&
      rows[0].readingValue === "123.45" && rows[0].subscriberId === subscriberId &&
      rows[0].tenantId === binding.tenantId && rows[0].status === "pending",
    neverAttempted: metadata?.outcome === "pending" && metadata.attempts === 0,
  };
}

export async function inspectColdClock({
  publicKey, binding, expiresAt, subscriberId,
}: Omit<Parameters<typeof proveOfflineOutbox>[0], "token">, now: number) {
  if (navigator.onLine) throw new Error("Clock proof requires an offline document");
  const cache = await caches.open("cba-cold-fixture-grant");
  const token = await (await cache.match("./local-grant"))?.text();
  if (!token) throw new Error("Missing disposable grant");
  const pin = await crypto.subtle.importKey("jwk", publicKey,
    { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
  const valid = await authorizeCandidateReadingGrant(token, {
    publicKey: pin, binding, expiresAt, isSubscriberInScope: id => id === subscriberId,
  }, now);
  return { allowed: valid?.expiresAt === expiresAt };
}

// This disposable cold-shell evidence never reads an app auth session, and
// restores only the prior pending reading, not general app access.
export async function inspectColdOutbox({
  publicKey, binding, subscriberId, expiresAt,
}: Omit<Parameters<typeof proveOfflineOutbox>[0], "token">) {
  const cache = await caches.open("cba-cold-fixture-grant");
  const token = await (await cache.match("./local-grant"))?.text();
  if (!token) throw new Error("Missing disposable grant");
  const pin = await crypto.subtle.importKey("jwk", publicKey,
    { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
  const now = Math.floor(Date.now() / 1000);
  const valid = await authorizeCandidateReadingGrant(token, {
    publicKey: pin, binding, expiresAt, isSubscriberInScope: id => id === subscriberId,
  }, now);
  const expired = await verifyOfflineReadingGrant(token, pin, binding, expiresAt);
  const scope = { userId: binding.userPk, siteId: binding.siteId };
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
