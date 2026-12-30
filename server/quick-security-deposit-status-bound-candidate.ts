import { readQuickDepositReceiptStatus } from "./quick-security-deposit-status-service.ts";

type Binding = Readonly<{ projectRef: string; tenantId: number; actorId: number; siteId: number; expectedAuthUserId: string }>;
type AuthContext = Readonly<{ authProjectUrl?: string; user: { id: number; openId: string } | null }>;
type Access = Parameters<typeof readQuickDepositReceiptStatus>[3];
type Rpc = Parameters<typeof readQuickDepositReceiptStatus>[4];
const validId = (value: unknown) => typeof value === "number" && Number.isSafeInteger(value) && value > 0;
const uuid = (value: unknown) => typeof value === "string" && value.length === 36 && /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/.test(value);

// Unmounted candidate. authProjectUrl must be captured by verified server Auth;
// currentProject and pinnedRpc must refer to that same trusted deployment.
export async function readBoundQuickDepositReceiptStatus(
  binding: Binding, operationId: string, ctx: AuthContext,
  currentProject: () => string, access: Access, pinnedRpc: Rpc,
) {
  const unresolved = { state: "unresolved" } as const;
  try {
    if (!binding || typeof binding.projectRef !== "string" || binding.projectRef.length !== 20
      || !/^[a-z0-9]{20}$/.test(binding.projectRef) || !validId(binding.siteId)
      || !validId(binding.tenantId) || !validId(binding.actorId)
      || !uuid(binding.expectedAuthUserId) || !uuid(operationId)) return unresolved;
    const expected = `https://${binding.projectRef}.supabase.co`;
    const { actorId, siteId, tenantId, expectedAuthUserId } = binding;
    const active = () => ctx.authProjectUrl === expected && currentProject() === expected
      && ctx.user?.id === actorId && ctx.user?.openId === expectedAuthUserId;
    if (!active()) return unresolved;
    const outcome = await readQuickDepositReceiptStatus(actorId, siteId, operationId,
      async (actor, site) => {
        const result = await access(actor, site);
        if (!active() || result.tenantId !== tenantId) throw new Error("Receipt recovery scope changed");
        return result;
      },
      (name, args) => {
        if (!active()) throw new Error("Receipt recovery scope changed");
        return pinnedRpc(name, args);
      },
    );
    return active() ? outcome : unresolved;
  } catch {
    // Denial and ambiguity both leave the original operation unresolved.
    return unresolved;
  }
}
