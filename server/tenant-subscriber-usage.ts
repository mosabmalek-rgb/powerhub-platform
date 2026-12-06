type CountResult = { count: number | null; error: unknown };

// SQL bigint counts can arrive as decimal strings; missing or malformed values
// are not evidence of zero usage. Never round an unsafe integer.
export function parseSubscriberUsageCount(value: unknown): number {
  const count = typeof value === "string" && /^\d+$/.test(value) ? Number(value) : value;
  if (typeof count !== "number" || !Number.isSafeInteger(count) || count < 0) {
    throw new Error("Unable to obtain exact subscriber usage");
  }
  return count;
}

// Limit concurrent count requests and refuse partial or invalid usage reports.
export async function countTenantSubscriberUsage(
  tenantIds: readonly number[],
  readCount: (tenantId: number) => PromiseLike<CountResult>,
): Promise<Map<number, number>> {
  const uniqueIds = [...new Set(tenantIds)];
  if (uniqueIds.some(id => !Number.isSafeInteger(id) || id <= 0)) {
    throw new Error("Invalid tenant identity for subscriber usage");
  }
  const counts = new Map<number, number>();
  const batchSize = 8;
  for (let offset = 0; offset < uniqueIds.length; offset += batchSize) {
    const batch = uniqueIds.slice(offset, offset + batchSize);
    const results = await Promise.all(batch.map(async tenantId => {
      const { count, error } = await readCount(tenantId);
      if (error) throw new Error("Unable to obtain exact subscriber usage");
      return [tenantId, parseSubscriberUsageCount(count)] as const;
    }));
    for (const [tenantId, count] of results) counts.set(tenantId, count);
  }
  return counts;
}
