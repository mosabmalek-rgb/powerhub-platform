type Field = string | number | boolean | undefined;
type Draft = Record<string, Field>;

const operationFields = new Set(["clientOperationId", "securityDepositOperationId", "securityDepositPaymentNo"]);
const sameIntent = (a: Draft, b: Draft) => [...new Set([...Object.keys(a), ...Object.keys(b)])]
  .every(key => operationFields.has(key) || a[key] === b[key]);

function isDefinitiveRejection(error: unknown) {
  if (!error || typeof error !== "object" || !("data" in error)) return false;
  const data = error.data;
  if (!data || typeof data !== "object" || !("code" in data)) return false;
  return data.code === "BAD_REQUEST" || data.code === "UNAUTHORIZED" || data.code === "FORBIDDEN";
}

/** One mounted workspace only: no disk storage, no claim about prior browser sessions. */
export function createSubscriberDepositSubmitGuard() {
  const attempts = new Map<string, { draft: Draft; sending: boolean }>();

  function pending(scope: string) {
    return attempts.has(scope);
  }

  function begin<T extends Draft>(scope: string, draft: T):
    | { blocked: true }
    | { blocked: false; draft: T; settle(error?: unknown): void } {
    const prior = attempts.get(scope);
    if (prior && (prior.sending || !sameIntent(prior.draft, draft))) return { blocked: true };
    const attempt = prior ?? { draft: { ...draft }, sending: false };
    attempt.sending = true;
    attempts.set(scope, attempt);
    let settled = false;
    return {
      blocked: false,
      // The writer receives a copy, never the preserved retry snapshot.
      draft: { ...attempt.draft } as T,
      settle(error?: unknown) {
        if (settled || attempts.get(scope) !== attempt) return;
        settled = true;
        if (arguments.length === 0 || (!prior && isDefinitiveRejection(error))) {
          attempts.delete(scope);
        } else {
          attempt.sending = false;
        }
      },
    };
  }

  return { pending, begin };
}
