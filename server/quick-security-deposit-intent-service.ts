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
  if (!validId(authenticatedActorId) || !validId(siteId) ||
      (command.action !== "pending" && !uuid.test(command.operationId))) {
    throw new QuickDepositIntentUnconfirmed();
  }
  const { tenantId } = await accessFor(authenticatedActorId, siteId);
  if (!validId(tenantId)) throw new QuickDepositIntentUnconfirmed();

  const expectation: QuickDepositIntentExpectation = command.action === "pending" ?
    { action: "pending" } : { action: command.action, operationId: command.operationId };
  const p_receipt_input = command.action === "enroll" ? {
    subscriberId: command.input.subscriberId,
    accountId: command.input.accountId,
    amount: command.input.amount,
    method: command.input.method,
    reference: command.input.reference,
  } : null;
  try {
    const { data, error } = await rpc({
      p_tenant_id: tenantId,
      p_site_id: siteId,
      p_user_id: authenticatedActorId,
      p_operation_id: expectation.action === "pending" ? null : expectation.operationId.toLowerCase(),
      p_action: expectation.action,
      p_receipt_input,
    });
    if (!error) {
      const outcome = decodeQuickDepositIntent(data, expectation);
      if (outcome) return outcome;
    }
  } catch {
    // Transport ambiguity is never a proof of rejection or an empty slot.
  }
  throw new QuickDepositIntentUnconfirmed();
}
