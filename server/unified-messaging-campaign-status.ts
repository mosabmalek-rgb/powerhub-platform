// Read-only status aggregation for manual campaigns.
// Keep legacy queued rows visible in statistics; reject unknown states instead
// of silently dropping them from the campaign's accounting buckets.
const campaignNotificationStatuses = new Set(["pending", "queued", "processing", "submitted", "delivered", "read", "failed", "needs_review"]);
function parsePositiveId(value: unknown): number {
  const id = typeof value === "number" || (typeof value === "string" && /^[1-9][0-9]*$/.test(value))
    ? Number(value) : NaN;
  if (!Number.isSafeInteger(id) || id < 1) throw new Error("Invalid campaign notification identity");
  return id;
}

export function parseCompleteCampaignRecipientIds(rows: unknown, queued: unknown): number[] {
  if (!Array.isArray(rows) || typeof queued !== "number" || !Number.isSafeInteger(queued) ||
      queued < 0 || queued > 500 || rows.length !== queued) {
    throw new Error("Incomplete campaign recipients");
  }
  const ids = rows.map(row => parsePositiveId(row?.notification_id));
  if (new Set(ids).size !== ids.length) throw new Error("Duplicate campaign recipients");
  return ids;
}

// Validate the entire dispatch plan before its first side effect. Duplicates
// across separate worker batches must not be discovered after an earlier send.
export function planNotificationDispatchBatches(ids: readonly number[]): number[][] {
  if (!Array.isArray(ids) || ids.some(id => !Number.isSafeInteger(id) || id < 1) ||
      new Set(ids).size !== ids.length) {
    throw new Error("Invalid notification dispatch identities");
  }
  const batches: number[][] = [];
  for (let offset = 0; offset < ids.length; offset += 50) {
    batches.push(ids.slice(offset, offset + 50));
  }
  return batches;
}

export function selectCampaignStatusIds(rows: readonly { id: number; status: string }[], status: "pending" | "failed"): number[] {
  return rows.filter(row => row.status === status).map(row => row.id);
}
export async function loadCompleteCampaignStatuses(
  notificationIds: readonly number[],
  read: (ids: number[]) => Promise<unknown>,
): Promise<Array<{ id: number; status: string }>> {
  if (new Set(notificationIds).size !== notificationIds.length ||
      notificationIds.some(id => !Number.isSafeInteger(id) || id < 1)) {
    throw new Error("Invalid campaign notification identities");
  }
  const result: Array<{ id: number; status: string }> = [];
  for (let offset = 0; offset < notificationIds.length; offset += 100) {
    const ids = notificationIds.slice(offset, offset + 100);
    const remaining = new Set(ids);
    const rows = await read(ids);
    if (!Array.isArray(rows)) throw new Error("Invalid campaign notification response");
    for (const row of rows) {
      const id = parsePositiveId(row?.id);
      if (!Number.isSafeInteger(id) || !remaining.delete(id) ||
          typeof row?.status !== "string" || !campaignNotificationStatuses.has(row.status)) {
        throw new Error("Invalid campaign notification response");
      }
      result.push({ id, status: row.status });
    }
    if (remaining.size) throw new Error("Incomplete campaign notification response");
  }
  return result;
}

export function parseCampaignRequestedCount(requested: unknown, queued: number): number {
  if (typeof requested !== "number" || !Number.isSafeInteger(requested) ||
      requested < queued || requested > 500) {
    throw new Error("Invalid campaign requested count");
  }
  return requested;
}

const dispatchResultStatuses = new Set(["submitted", "failed", "skipped", "needs_review"]);

// An incomplete dispatch response is uncertain, not a successful or failed send.
// Never retry here: the worker may have committed or submitted to the provider.
export function requireCompleteDispatchBatch<T extends { notificationId: number; status: string }>(
  ids: readonly number[], results: readonly T[],
): readonly T[] {
  const remaining = new Set(ids);
  if (remaining.size !== ids.length || ids.some(id => !Number.isSafeInteger(id) || id < 1) ||
      !Array.isArray(results) || results.length !== ids.length) {
    throw new Error("Incomplete notification dispatch result");
  }
  for (const row of results) {
    if (!row || !remaining.delete(row.notificationId) || !dispatchResultStatuses.has(row.status)) {
      throw new Error("Invalid notification dispatch result");
    }
  }
  if (remaining.size) throw new Error("Incomplete notification dispatch result");
  return results;
}

export function parsePreparedCampaign(data: unknown) {
  const row = Array.isArray(data) && data.length === 1 ? data[0] : null;
  if (!row || typeof row !== "object" || typeof row.replayed !== "boolean" ||
      typeof row.queued !== "number" || !Number.isSafeInteger(row.queued) ||
      row.queued < 0 || row.queued > 500) {
    throw new Error("Invalid prepared campaign response");
  }
  const campaignId = parsePositiveId(row.campaign_id);
  const requested = parseCampaignRequestedCount(row.requested, row.queued);
  if (requested === 0) throw new Error("Empty prepared campaign");
  return { campaignId, requested, queued: row.queued as number, replayed: row.replayed as boolean };
}
