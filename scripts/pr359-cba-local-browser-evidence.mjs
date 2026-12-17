import assert from "node:assert/strict";

export function verifyLocalBrowserEvidence(evidence, revision) {
  assert.match(revision, /^[0-9a-f]{40}$/);
  assert.deepEqual(evidence, {
    format: "powerhub-cba-local-browser-evidence-v1",
    revision,
    scope: "independent disposable restore only",
    realPasswordExchanges: 1,
    authenticatedReload: true,
    offlineLeaseHours: 48,
    originLossLeaseUnchanged: true,
    permissionsFailClosed: true,
    androidHttpReadingRowsAfterReconnect: 1,
    androidHttpReadingStatus: "pending_review",
    collectionsRouteDenied: true,
    paymentListRequested: false,
    offlineLogoutRemovedToken: true,
    offlineLogoutRevokedLease: true,
    offlineLogoutSurvivedReconnect: true,
    offlineLogoutClearedMountedPeerTab: true,
  }, "missing, stale, or nonconforming independent browser evidence");
  return evidence;
}
