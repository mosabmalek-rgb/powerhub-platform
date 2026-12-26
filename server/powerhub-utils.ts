import crypto from "node:crypto";
import { decimalAmountToMinorUnits } from "./decimal-money";

export function calculateInvoiceAmounts(input: {
  consumptionKwh: number;
  pricePerKwh: number;
  fixedFee: number;
  taxRate: number;
  discountAmount: number;
}) {
  const energyAmount = input.consumptionKwh * input.pricePerKwh;
  const subtotal = energyAmount + input.fixedFee;
  const taxAmount = subtotal * (input.taxRate / 100);
  const totalAmount = Math.max(0, subtotal + taxAmount - input.discountAmount);

  return { energyAmount, subtotal, taxAmount, totalAmount };
}

export function generateInvoiceShareToken() {
  return crypto.randomBytes(24).toString("base64url");
}

export function hashInvoiceShareToken(token: string) {
  return crypto.createHash("sha256").update(token).digest("hex");
}

/**
 * Generates the human-readable PowerHub invoice number.
 * The invoice number is global at the business level; siteCode is retained
 * only for backward-compatible callers and is intentionally not encoded.
 * Example: INV-2026-0001
 */
export function nextInvoiceNo(_siteCode: string, period: string, sequence: number) {
  const year = period.slice(0, 4);
  return `INV-${year}-${String(sequence).padStart(4, "0")}`;
}

function singletonRpcRow(data: unknown): Record<string, unknown> | null {
  if (!Array.isArray(data) || data.length !== 1) return null;
  const row = data[0];
  return row && typeof row === "object" && !Array.isArray(row) ? row : null;
}

function confirmedPaymentId(value: unknown): number | null {
  if (typeof value !== "number" && !(typeof value === "string" && /^[1-9][0-9]*$/.test(value))) return null;
  const id = Number(value);
  return Number.isSafeInteger(id) && id > 0 ? id : null;
}

export function confirmedPaymentResult(data: unknown) {
  const row = singletonRpcRow(data);
  if (!row || typeof row.replayed !== "boolean") return null;
  const id = confirmedPaymentId(row.payment_id);
  return id === null ? null : { id, replayed: row.replayed };
}

/** Confirm the full settlement response; a null payment ID is valid only for noncash application. */
export function confirmedDepositRefundResult(data: unknown, requestedAmount: number, terminateRequested?: boolean) {
  const row = singletonRpcRow(data);
  if (!row || typeof row.replayed !== "boolean" || typeof row.terminated !== "boolean" ||
      typeof row.termination_blocked !== "boolean" || (row.terminated && row.termination_blocked)) return null;
  // A refund must not acknowledge a subscription termination that the caller
  // did not request. Preserve the original result for explicit reconciliation.
  if (terminateRequested === false && (row.terminated || row.termination_blocked)) return null;
  const keys = ["security_deposit_balance", "applied_to_invoices", "refunded_amount", "remaining_outstanding"] as const;
  const amounts = keys.map(key => row[key]);
  if (amounts.some(v => (typeof v !== "string" && typeof v !== "number") || !/^\d+(?:\.\d{1,2})?$/.test(String(v)))) return null;
  try {
    const [balance, applied, refunded, outstanding] = amounts.map(v => decimalAmountToMinorUnits(v as string | number));
    const requested = decimalAmountToMinorUnits(requestedAmount);
    if (requested <= 0n || applied + refunded !== requested || balance !== 0n) return null;
    const id = row.payment_id === null ? null : confirmedPaymentId(row.payment_id);
    if ((refunded > 0n && id === null) || (refunded === 0n && row.payment_id !== null) ||
        (row.terminated && outstanding > 0n)) return null;
    return { id, replayed: row.replayed, securityDepositBalance: String(amounts[0]),
      appliedToInvoices: String(amounts[1]), refundedAmount: String(amounts[2]),
      remainingOutstanding: String(amounts[3]), terminated: row.terminated,
      terminationBlocked: row.termination_blocked };
  } catch { return null; }
}

// A malformed transport acknowledgement is not proof of rollback.
export function confirmedSubscriberResult(data: unknown, options: {deposit: boolean; expectedNumber?: string; opening?: boolean}) {
  const row = singletonRpcRow(data);
  if (!row || typeof row.replayed !== "boolean" || typeof row.subscriber_no !== "string" ||
      !row.subscriber_no.trim() || (options.expectedNumber !== undefined && row.subscriber_no !== options.expectedNumber)) return null;
  const id = confirmedPaymentId(row.subscriber_id);
  const depositId = row.security_deposit_payment_id == null ? null : confirmedPaymentId(row.security_deposit_payment_id);
  const openingId = row.opening_reading_id == null ? null : confirmedPaymentId(row.opening_reading_id);
  if (id === null || (row.security_deposit_payment_id != null && depositId === null) ||
      options.deposit !== (depositId !== null) || (row.opening_reading_id != null && openingId === null)) return null;
  if (openingId !== null && (typeof row.opening_reading_status !== "string" || !["draft","pending_review","approved","rejected"].includes(row.opening_reading_status))) return null;
  if (options.opening && !row.replayed && openingId === null) return null;
  return {subscriber_id:id, subscriber_no:row.subscriber_no, replayed:row.replayed,
    security_deposit_payment_id:depositId, opening_reading_id:openingId,
    opening_reading_status:typeof row.opening_reading_status === "string" ? row.opening_reading_status : null};
}
