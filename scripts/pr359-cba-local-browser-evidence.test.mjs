import assert from "node:assert/strict";
import test from "node:test";
import {verifyLocalBrowserEvidence} from "./pr359-cba-local-browser-evidence.mjs";

const revision = "a".repeat(40);
const evidence = {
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
};

test("accepts the exact disposable browser evidence at its own revision", () => {
  assert.deepEqual(verifyLocalBrowserEvidence(evidence, revision), evidence);
});

test("rejects stale, incomplete or broader claims rather than finalizing them", () => {
  for (const value of [
    null, {...evidence, revision: "b".repeat(40)}, {...evidence, offlineLeaseHours: undefined},
    {...evidence, offlineLeaseHours: 49}, {...evidence, originLossLeaseUnchanged: false},
    {...evidence, androidHttpReadingRowsAfterReconnect: 2},
    {...evidence, androidHttpReadingStatus: "approved"}, {...evidence, paymentListRequested: true},
    {...evidence, offlineLogoutRemovedToken: undefined}, {...evidence, offlineLogoutRevokedLease: false},
    {...evidence, offlineLogoutSurvivedReconnect: false},
    {...evidence, offlineLogoutClearedMountedPeerTab: false},
    {...evidence, hostedAcceptance: true}, {...evidence, scope: "production"},
  ]) assert.throws(() => verifyLocalBrowserEvidence(value, revision), /independent browser evidence/);
});
