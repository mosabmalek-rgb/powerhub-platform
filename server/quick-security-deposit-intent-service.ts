import { hasExactCentPrecision } from "./decimal-money.ts";
import {
  decodeQuickDepositIntent,
  type QuickDepositIntentExpectation,
  type QuickDepositIntentResult,
} from "./quick-security-deposit-intent-result.ts";

type ReceiptInput = {
  subscriberId: number;
  accountId: number;
  amount: number;
  method: "cash" | "jawwal_pay" | "palpay" | "bank_of_palestine" | "wallet" | "bank_transfer" | "card";
  reference?: string;
};
type Command = { action: "pending" } |
  { action: "enroll"; operationId: string; input: ReceiptInput } |
  { action: "status" | "submit" | "cancel" | "ack"; operationId: string };
type RpcArgs = {
  p_tenant_id: number;
  p_site_id: number;
  p_user_id: number;
  p_operation_id: string | null;
  p_action: Command["action"];
  p_receipt_input: ReceiptInput | null;
};
type AccessFor = (userId: number, siteId: number) => Promise<{ tenantId: number }>;
type Rpc = (args: RpcArgs) => PromiseLike<{ data: unknown; error: unknown }>;

const validId = (value: number) => Number.isSafeInteger(value) && value > 0;
const uuid = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i;
const actions = new Set(["pending", "enroll", "status", "submit", "cancel", "ack"]);
const paymentMethods = new Set(["cash", "jawwal_pay", "palpay", "bank_of_palestine", "wallet", "bank_transfer", "card"]);

export class QuickDepositIntentUnconfirmed extends Error {
  constructor() {
    super("تعذر تأكيد حالة قبض التأمين. تحقق من العملية نفسها قبل تسجيل قبض جديد.");
    this.name = "QuickDepositIntentUnconfirmed";
  }
}

// Not mounted by the existing quick-receipt router. A future caller must use the
// live collectPayments site policy and pass authenticatedActorId from ctx.user.
export async function runQuickDepositIntent(
  authenticatedActorId: number,
  siteId: number,
  command: Command,
  accessFor: AccessFor,
  rpc: Rpc,
): Promise<QuickDepositIntentResult> {
  if (!validId(authenticatedActorId) || !validId(siteId) || !command ||
      !actions.has(command.action) || (command.action !== "pending" &&
        (typeof command.operationId !== "string" || command.operationId.length !== 36 || !uuid.test(command.operationId)))) {
    throw new QuickDepositIntentUnconfirmed();
  }
  // Match live receipt input validation before a future caller reserves the actor's slot.
  if (command.action === "enroll") {
    const input = command.input;
    if (!input || !validId(input.subscriberId) || !validId(input.accountId) ||
        typeof input.amount !== "number" || input.amount <= 0 || input.amount > 100000000 ||
        !hasExactCentPrecision(input.amount) || !paymentMethods.has(input.method) ||
        (input.reference !== undefined && (typeof input.reference !== "string" || input.reference.trim().length > 120))) {
      throw new QuickDepositIntentUnconfirmed();
    }
  }
  // Bind the validated command before the async scope check. The caller may
  // still hold its original object; only an immutable snapshot may reach RPC.
  const expectation: QuickDepositIntentExpectation = command.action === "pending" ?
    { action: "pending" } : { action: command.action, operationId: command.operationId };
  const p_receipt_input = command.action === "enroll" ? {
    subscriberId: command.input.subscriberId,
    accountId: command.input.accountId,
    amount: command.input.amount,
    method: command.input.method,
    reference: command.input.reference?.trim(),
  } : null;
  const { tenantId } = await accessFor(authenticatedActorId, siteId);
  if (!validId(tenantId)) throw new QuickDepositIntentUnconfirmed();

  try {
    const { data, error } = await rpc({
      p_tenant_id: tenantId,
      p_site_id: siteId,
      p_user_id: authenticatedActorId,
      p_operation_id: expectation.action === "pending" ? null : expectation.operationId.toLowerCase(),
      p_action: expectation.action,
      p_receipt_input,
    });
    if (error === null) {
      const outcome = decodeQuickDepositIntent(data, expectation);
      if (outcome) return outcome;
    }
  } catch {
    // Transport ambiguity is never a proof of rejection or an empty slot.
  }
  throw new QuickDepositIntentUnconfirmed();
}
