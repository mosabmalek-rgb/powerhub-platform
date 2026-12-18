import { afterEach, describe, expect, it, vi } from "vitest";
import { quickSecurityDepositsRouter } from "./quick-security-deposits";

const state = vi.hoisted(() => ({ access: vi.fn(), rpc: vi.fn() }));
vi.mock("./powerhub-supabase", () => ({ requireSupabaseSiteRole: state.access }));
vi.mock("./supabase-admin", () => ({ supabaseAdmin: () => ({ rpc: state.rpc, from: () => ({ select: () => ({ eq: () => ({ maybeSingle: async () => ({data:null,error:null}) }) }) }) }) }));

const operation = "11111111-1111-4111-8111-111111111111";
const input = { siteId:7, subscriberId:11, companyAccountId:10, amount:70.5, paymentMethod:"bank_transfer" as const, clientOperationId:operation };
const caller = () => quickSecurityDepositsRouter.createCaller({ user:{id:3,role:"admin",platform_role:"platform_admin",account_status:"active",platformRole:"platform_admin",accountStatus:"active"} as never, req:{} as never, res:{} as never });
afterEach(() => { state.access.mockReset(); state.rpc.mockReset(); });

describe("quick deposit receipt", () => {
  it("requires financial permission and passes the scoped idempotent operation to the atomic receipt RPC", async () => {
    state.access.mockResolvedValue({tenantId:2});
    state.rpc.mockResolvedValue({data:[{payment_id:"91",replayed:true}],error:null});
    await expect(caller().receive(input)).resolves.toEqual({paymentId:91,paymentNo:"DEP-"+operation,replayed:true});
    expect(state.access).toHaveBeenCalledWith(3,7,["owner","manager","accountant"],"collectPayments");
    expect(state.rpc).toHaveBeenCalledWith("powerhub_record_security_deposit_receipt", {
      p_tenant_id:2,p_site_id:7,p_user_id:3,p_subscriber_id:11,p_company_account_id:10,p_amount:70.5,
      p_payment_method:"bank_transfer",p_payment_no:"DEP-"+operation,p_reference_no:null,p_client_operation_id:operation,
    });
  });
  it("does not write without authorization", async () => {
    state.access.mockRejectedValue(new Error("not authorised"));
    await expect(caller().receive(input)).rejects.toThrow("not authorised");
    expect(state.rpc).not.toHaveBeenCalled();
  });
  it.each([[], [{payment_id:1}], [{payment_id:true,replayed:false}], [{payment_id:"0001",replayed:false}]].map(data => ({data})))("rejects unconfirmed outcomes %j", async ({data}) => {
    state.access.mockResolvedValue({tenantId:2});
    state.rpc.mockResolvedValue({data,error:null});
    await expect(caller().receive(input)).rejects.toMatchObject({code:"INTERNAL_SERVER_ERROR"});
  });
});
