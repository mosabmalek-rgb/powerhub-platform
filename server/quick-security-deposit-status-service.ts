type ReceiptStatus = { state: "confirmed" | "unresolved" };
type StatusAccess = (actorId: number, siteId: number) => Promise<{ tenantId: number }>;
type StatusRpc = (
  name: "powerhub_cba_quick_deposit_receipt_confirmed",
  args: { p_tenant_id: number; p_site_id: number; p_actor_id: number; p_operation_id: string },
) => PromiseLike<{ data: unknown; error: unknown }>;

const validId = (value: number) => Number.isSafeInteger(value) && value > 0;
const canonicalUuid = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/;

// Candidate only. The actor must come from the authenticated context and the
// tenant from the existing site-scoped collectPayments guard, never from input.
// A missing or uncertain result is not proof the original receipt failed.
export async function readQuickDepositReceiptStatus(
  actorId: number, siteId: number, operationId: string, accessFor: StatusAccess, rpc: StatusRpc,
): Promise<ReceiptStatus> {
  const unresolved = { state: "unresolved" } as const;
  if (!validId(actorId) || !validId(siteId) || typeof operationId !== "string"
    || operationId.length !== 36 || !canonicalUuid.test(operationId)) return unresolved;

  const { tenantId } = await accessFor(actorId, siteId);
  if (!validId(tenantId)) return unresolved;
  try {
    const { data, error } = await rpc("powerhub_cba_quick_deposit_receipt_confirmed", {
      p_tenant_id: tenantId, p_site_id: siteId, p_actor_id: actorId, p_operation_id: operationId,
    });
    return error === null && data === true ? { state: "confirmed" } : unresolved;
  } catch {
    return unresolved;
  }
}
