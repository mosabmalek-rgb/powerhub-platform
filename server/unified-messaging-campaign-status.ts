// Read-only status aggregation for manual campaigns.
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
      const id = Number(row?.id);
      if (!Number.isSafeInteger(id) || !remaining.delete(id) ||
          typeof row?.status !== "string" || !row.status.trim()) {
        throw new Error("Invalid campaign notification response");
      }
      result.push({ id, status: row.status });
    }
    if (remaining.size) throw new Error("Incomplete campaign notification response");
  }
  return result;
}
