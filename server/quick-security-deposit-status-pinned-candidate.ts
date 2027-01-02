import type { authenticateSupabaseRequestForCandidate } from "./_core/supabase-auth";
import { requireSupabaseSiteRole } from "./powerhub-supabase";
import { readBoundQuickDepositReceiptStatus } from "./quick-security-deposit-status-bound-candidate";
type Context = Awaited<ReturnType<typeof authenticateSupabaseRequestForCandidate>>;
type Binding = Parameters<typeof readBoundQuickDepositReceiptStatus>[0];

// Internal only: context includes a credentialed SDK client and must never be
// serialized. Both permission and receipt reads use the exact pinned instance.
export function createPinnedReceiptStatusTransport(ctx: Context) {
  return {
    access: (actorId:number, siteId:number) => {
      if (!ctx.isCurrent() || actorId !== ctx.user.id) throw new Error("Receipt recovery context changed");
      return requireSupabaseSiteRole(actorId,siteId,["owner","manager","accountant"],"collectPayments",ctx.admin);
    },
    rpc: (name:"powerhub_cba_quick_deposit_receipt_confirmed",args:{p_tenant_id:number;p_site_id:number;p_actor_id:number;p_operation_id:string}) => {
      if (name !== "powerhub_cba_quick_deposit_receipt_confirmed" || !ctx.isCurrent() || args.p_actor_id !== ctx.user.id) throw new Error("Receipt recovery context changed");
      return ctx.admin.rpc("powerhub_cba_quick_deposit_receipt_confirmed",args);
    },
  };
}

export async function readCandidatePinnedReceiptStatus(ctx: Context, binding: Binding, operationId:string) {
  const transport = createPinnedReceiptStatusTransport(ctx);
  return readBoundQuickDepositReceiptStatus(binding,operationId,ctx,
    () => ctx.isCurrent() ? ctx.authProjectUrl : "",transport.access,transport.rpc);
}
