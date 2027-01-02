import { getValidOfflineAuthLease, readOfflineAuthRevocationFence } from "./offline-auth";

// Final native IndexedDB admission guard. This is an ordered revocation check,
// not a transaction spanning browser storage and authorization on the server.
export function createOfflineCaptureLeaseAdmission(userId: string, stillCurrent: () => boolean) {
  let verifiedFence: string | null | undefined;
  return {
    stillCurrent: () => stillCurrent() &&
      (verifiedFence === undefined || readOfflineAuthRevocationFence() === verifiedFence),
    async leaseExpiresAt(): Promise<number | undefined> {
      verifiedFence = undefined;
      const fence = readOfflineAuthRevocationFence();
      if (fence === undefined || !stillCurrent()) return undefined;
      const lease = await getValidOfflineAuthLease(userId);
      if (!lease || !stillCurrent() || readOfflineAuthRevocationFence() !== fence) return undefined;
      verifiedFence = fence;
      return lease.expiresAt;
    },
  };
}
