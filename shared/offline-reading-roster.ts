// Candidate wire format: only IDs, bound to one exact signed queue grant.
// No mutable workspace rows, subscriber details, or application permissions.
export const OFFLINE_READING_ROSTER_LIMIT = 500;

export type OfflineReadingRoster = Readonly<{
  ids: readonly number[];
  signature: string;
}>;

const algorithm = { name: "ECDSA", hash: "SHA-256" } as const;

function canonicalRoster(ids: readonly number[]) {
  if (!Array.isArray(ids) || ids.length > OFFLINE_READING_ROSTER_LIMIT) return null;
  const copy = Array.from(ids);
  let prior = 0;
  for (const id of copy) {
    if (!Number.isSafeInteger(id) || id <= prior) return null;
    prior = id;
  }
  return copy;
}

function payload(token: string, ids: readonly number[]) {
  return new TextEncoder().encode(JSON.stringify(["powerhub:offline-reading-roster:v1", token, ids]));
}

export async function signOfflineReadingRoster(
  key: CryptoKey, token: string, ids: readonly number[],
): Promise<OfflineReadingRoster> {
  const copy = canonicalRoster(ids);
  if (!copy || key.type !== "private" || !token || token.length > 2048) {
    throw new Error("Invalid offline reading roster");
  }
  const bytes = await crypto.subtle.sign(algorithm, key, payload(token, copy));
  const signature = Array.from(new Uint8Array(bytes), b => b.toString(16).padStart(2, "0")).join("");
  if (signature.length !== 128) throw new Error("Unexpected offline reading signature size");
  return { ids: Object.freeze(copy), signature };
}

export async function verifyOfflineReadingRoster(
  key: CryptoKey, token: string, roster: OfflineReadingRoster,
): Promise<readonly number[] | null> {
  if (key.type !== "public" || typeof token !== "string" || !token || token.length > 2048 ||
      !roster || typeof roster.signature !== "string" || roster.signature.length !== 128 ||
      !/^[0-9a-f]+$/.test(roster.signature)) return null;
  const copy = canonicalRoster(roster.ids);
  if (!copy) return null;
  const bytes = Uint8Array.from({ length: 64 }, (_, i) => parseInt(roster.signature.slice(i * 2, i * 2 + 2), 16));
  try {
    return await crypto.subtle.verify(algorithm, key, bytes, payload(token, copy)) ? Object.freeze(copy) : null;
  } catch {
    return null;
  }
}
