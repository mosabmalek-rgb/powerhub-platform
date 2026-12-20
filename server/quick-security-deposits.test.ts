import { afterEach, describe, expect, it, vi } from "vitest";
import { quickSecurityDepositsRouter } from "./quick-security-deposits";

const state = vi.hoisted(() => ({ access: vi.fn(), rpc: vi.fn(), accountsResult: vi.fn(), linksResult: vi.fn(), accountScope: vi.fn(), linkScope: vi.fn() }));
vi.mock("./powerhub-supabase", () => ({ requireSupabaseSiteRole: state.access }));
vi.mock("./supabase-admin", () => ({
  supabaseAdmin: () => ({
    rpc: state.rpc,
    from: (table: string) => ({
      select: () => ({
        eq: (column: string, value: number) => {
          if (table === "company_accounts") {
            state.accountScope(column, value);
            return { eq: (key: string, active: boolean) => {
              state.accountScope(key, active);
              return { order: state.accountsResult };
            } };
          }
          if (table === "company_account_sites") {
            state.linkScope(column, value);
            return { in: state.linksResult };
          }
          return { maybeSingle: async () => ({ data: null, error: null }) };
        },
      }),
    }),
  }),
}));

const operation = "11111111-1111-4111-8111-111111111111";
const input = { siteId:7, subscriberId:11, companyAccountId:10, amount:70.5, paymentMethod:"bank_transfer" as const, clientOperationId:operation };
const caller = () => quickSecurityDepositsRouter.createCaller({ user:{id:3,role:"admin",platform_role:"platform_admin",account_status:"active",platformRole:"platform_admin",accountStatus:"active"} as never, req:{} as never, res:{} as never });
afterEach(() => { for (const mock of Object.values(state)) mock.mockReset(); });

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
  it.each([0.01, 1.13, 85_000_000.01, 100_000_000])("passes exact cent amount %s unchanged", async (amount) => {
    state.access.mockResolvedValue({tenantId:2});
    state.rpc.mockResolvedValue({data:[{payment_id:91,replayed:false}],error:null});
    await expect(caller().receive({ ...input, amount })).resolves.toMatchObject({paymentId:91});
    expect(state.rpc).toHaveBeenCalledWith("powerhub_record_security_deposit_receipt", expect.objectContaining({p_amount:amount}));
  });
  it.each([1e-10, 37.251, 100_000_000.01])("rejects invalid amount %s before calling the RPC", async (amount) => {
    await expect(caller().receive({ ...input, amount })).rejects.toMatchObject({code:"BAD_REQUEST"});
    expect(state.rpc).not.toHaveBeenCalled();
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


describe("quick deposit account choices", () => {
  it("only lists active scoped accounts, excluding accounts linked exclusively to another branch", async () => {
    state.access.mockResolvedValue({tenantId:2});
    state.accountsResult.mockResolvedValue({data:[
      {id:10,name:"Branch cash",account_type:"cash"},
      {id:11,name:"Other branch",account_type:"palpay"},
      {id:12,name:"Unrestricted bank",account_type:"bank"},
    ],error:null});
    state.linksResult.mockResolvedValue({data:[{account_id:10,site_id:7},{account_id:11,site_id:8}],error:null});
    await expect(caller().accounts({siteId:7})).resolves.toEqual([
      {id:10,name:"Branch cash",cash:true},{id:12,name:"Unrestricted bank",cash:false},
    ]);
    expect(state.accountScope.mock.calls).toEqual([["tenant_id",2],["is_active",true]]);
    expect(state.linkScope).toHaveBeenCalledWith("tenant_id",2);
    expect(state.linksResult).toHaveBeenCalledWith("account_id",[10,11,12]);
    expect(state.rpc).not.toHaveBeenCalled();
  });
  it("does not return account choices when their branch scope could not be read", async () => {
    state.access.mockResolvedValue({tenantId:2});
    state.accountsResult.mockResolvedValue({data:[{id:10,name:"Cash",account_type:"cash"}],error:null});
    state.linksResult.mockResolvedValue({data:null,error:{message:"query failed"}});
    await expect(caller().accounts({siteId:7})).rejects.toMatchObject({code:"INTERNAL_SERVER_ERROR"});
  });
});
