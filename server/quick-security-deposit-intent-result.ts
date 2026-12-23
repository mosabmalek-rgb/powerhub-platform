const operationUuid = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/i;

export type QuickDepositIntentExpectation =
  | { action: "pending" }
  | { action: "enroll" | "status" | "submit" | "cancel" | "ack"; operationId: string };

export type QuickDepositIntentResult =
  | { outcome: "none" }
  | { outcome: "enrolled" | "cancelled"; operationId: string }
  | { outcome: "posted"; operationId: string; paymentId: number; paymentNo: string };

const outcomes = {
  pending: ["none", "enrolled", "posted"],
  enroll: ["enrolled"],
  status: ["enrolled", "posted", "cancelled"],
  submit: ["posted", "cancelled"],
  cancel: ["posted", "cancelled"],
  ack: ["posted"],
} as const;

// A malformed or unexpected result is indeterminate, never "no pending
// receipt". Only the exact server response may advance the browser state.
export function decodeQuickDepositIntent(
  data: unknown,
  expectation: QuickDepositIntentExpectation,
): QuickDepositIntentResult | null {
  if (!Array.isArray(data) || data.length !== 1) return null;
  const row: unknown = data[0];
  if (typeof row !== "object" || row === null || Array.isArray(row)) return null;
  const { outcome, operation_id: id, payment_id: payment } = row as Record<string, unknown>;
  if (typeof outcome !== "string" ||
      !(outcomes[expectation.action] as readonly string[]).includes(outcome)) return null;
  if (outcome === "none") return id === null && payment === null ? { outcome } : null;
  if (typeof id !== "string" || !operationUuid.test(id) ||
      (expectation.action !== "pending" && expectation.operationId.toLowerCase() !== id.toLowerCase())) return null;
  const operationId = id.toLowerCase();
  if (outcome === "enrolled" || outcome === "cancelled") {
    return payment === null ? { outcome, operationId } : null;
  }
  if (outcome !== "posted" || (typeof payment !== "number" &&
      (typeof payment !== "string" || !/^[1-9][0-9]*$/.test(payment)))) return null;
  const paymentId = Number(payment);
  if (!Number.isSafeInteger(paymentId) || paymentId < 1) return null;
  return { outcome, operationId, paymentId, paymentNo: "DEP-" + operationId };
}
