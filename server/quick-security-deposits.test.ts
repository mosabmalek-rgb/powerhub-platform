import { afterEach, describe, expect, it, vi } from "vitest";
import { quickSecurityDepositsRouter } from "./quick-security-deposits";

const state = vi.hoisted(() => ({ access: vi.fn(), rpc: vi.fn(), target: vi.fn(), accountsResult: vi.fn(), linksResult: vi.fn(), accountScope: vi.fn(), linkScope: vi.fn(), linkFilter: vi.fn() }));
vi.mock("./powerhub-supabase", () => ({ requireSupabaseSiteRole: state.access }));
vi.mock("./supabase-admin", () => ({
  supabaseAdmin: () => ({
    rpc: state.target() ?? state.rpc,
    from: (table: string) => ({
      select: () => ({
        eq: (column: string, value: number) => {
          if (table === "company_accounts") {
            state.accountScope(column, value);
            return { eq: (key: string, active: boolean) => {
              state.accountScope(key, active);
              return { order: () => ({ range: state.accountsResult }) };
            } };
          }
          if (table === "company_account_sites") {
            state.linkScope(column, value);
            return { in: (column: string, ids: number[]) => {
              state.linkFilter(column, ids);
              return { order: () => ({ order: () => ({ range: state.linksResult }) }) };
            } };
          }
          return { maybeSingle: async () => ({ data: null, error: null }) };
        },
      }),
    }),
  }),
}));

const operation = "11111111-1111-4111-8111-111111111111";
const input = { siteId:7, subscriberId:11, companyAccountId:10, amount:70.5, paymentMethod:"bank_transfer" as const, clientOperationId:operation };
const authSubject = "22222222-2222-4222-8222-222222222222";
const caller = () => quickSecurityDepositsRouter.createCaller({ user:{id:3,openId:authSubject,role:"admin",platform_role:"platform_admin",account_status:"active",platformRole:"platform_admin",accountStatus:"active"} as never, req:{} as never, res:{} as never });
afterEach(() => { for (const mock of Object.values(state)) mock.mockReset(); });

describe("quick deposit receipt", () => {
  it("rejects a queued receipt from a different authenticated account before the writer", async () => {
    state.access.mockResolvedValue({tenantId:2});
    state.rpc.mockResolvedValue({data:[{payment_id:91,replayed:false}],error:null});
    await expect(caller().receive({ ...input, expectedAuthUserId:operation })).rejects.toMatchObject({code:"CONFLICT"});
    expect(state.access).not.toHaveBeenCalled();
    expect(state.rpc).not.toHaveBeenCalled();
  });
  it("requires financial permission and passes the scoped idempotent operation to the atomic receipt RPC", async () => {
    state.access.mockResolvedValue({tenantId:2});
    state.rpc.mockResolvedValue({data:[{payment_id:"91",replayed:true}],error:null});
    await expect(caller().receive({...input,expectedAuthUserId:authSubject})).resolves.toEqual({paymentId:91,paymentNo:"DEP-"+operation,replayed:true});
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
  it("keeps the receipt fingerprint stable across UUID case after a lost confirmation", async () => {
    const canonical = "acbd1290-aabb-4cdd-8eef-001122334455";
    const committed = new Map<string, string>();
    state.access.mockResolvedValue({tenantId:2});
    state.rpc.mockImplementation(async (_name, args) => {
      const uuid = String(args.p_client_operation_id).toLowerCase();
      const existing = committed.get(uuid);
      if (existing === undefined) {
        committed.set(uuid, args.p_payment_no);
        return {data:null,error:{message:"confirmation lost"}};
      }
      if (existing !== args.p_payment_no)
        return {data:null,error:{message:"SECURITY_DEPOSIT_OPERATION_CONFLICT"}};
      return {data:[{payment_id:91,replayed:true}],error:null};
    });
    await expect(caller().receive({...input,clientOperationId:canonical.toUpperCase()}))
      .rejects.toMatchObject({code:"INTERNAL_SERVER_ERROR"});
    await expect(caller().receive({...input,clientOperationId:canonical}))
      .resolves.toEqual({paymentId:91,paymentNo:"DEP-"+canonical,replayed:true});
    expect([...committed]).toEqual([[canonical,"DEP-"+canonical]]);
    expect(state.rpc).toHaveBeenCalledTimes(2);
    expect(state.rpc.mock.calls[1]).toEqual(state.rpc.mock.calls[0]);
  });

  it("uses the original database client for a confirmed transaction rollback retry", async () => {
    const original = vi.fn()
      .mockResolvedValueOnce({ data: null, error: { code: "40001" } })
      .mockResolvedValueOnce({data:[{payment_id:91,replayed:false}],error:null});
    const other = vi.fn().mockResolvedValue({data:[{payment_id:92,replayed:false}],error:null});
    state.access.mockResolvedValue({tenantId:2});
    state.target.mockReturnValueOnce(original).mockReturnValue(other);
    await expect(caller().receive(input)).resolves.toMatchObject({paymentId:91});
    expect(original).toHaveBeenCalledTimes(2);
    expect(original.mock.calls[1]).toEqual(original.mock.calls[0]);
    expect(other).not.toHaveBeenCalled();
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
    ],count:3,error:null});
    state.linksResult.mockResolvedValue({data:[{account_id:10,site_id:7},{account_id:11,site_id:8}],count:2,error:null});
    await expect(caller().accounts({siteId:7})).resolves.toEqual([
      {id:10,name:"Branch cash",cash:true},{id:12,name:"Unrestricted bank",cash:false},
    ]);
    expect(state.accountScope.mock.calls).toEqual([["tenant_id",2],["is_active",true]]);
    expect(state.linkScope).toHaveBeenCalledWith("tenant_id",2);
    expect(state.linkFilter).toHaveBeenCalledWith("account_id",[10,11,12]);
    expect(state.linksResult).toHaveBeenCalledWith(0,99);
    expect(state.rpc).not.toHaveBeenCalled();
  });
  it("accepts canonical bigint text from PostgREST", async () => {
    state.access.mockResolvedValue({tenantId:2});
    state.accountsResult.mockResolvedValue({data:[{id:"10",name:"Branch cash",account_type:"cash"}],count:1,error:null});
    state.linksResult.mockResolvedValue({data:[{account_id:"10",site_id:"7"}],count:1,error:null});
    await expect(caller().accounts({siteId:7})).resolves.toEqual([{id:10,name:"Branch cash",cash:true}]);
  });
  it.each(["1e1","010","10\n","9007199254740993",true,null])("rejects unusable account identity %j", async (id) => {
    state.access.mockResolvedValue({tenantId:2});
    state.accountsResult.mockResolvedValue({data:[{id,name:"Cash",account_type:"cash"}],count:1,error:null});
    await expect(caller().accounts({siteId:7})).rejects.toMatchObject({code:"INTERNAL_SERVER_ERROR"});
    expect(state.linksResult).not.toHaveBeenCalled();
  });
  it.each([{account_id:"010",site_id:8},{account_id:10,site_id:"7e0"},{account_id:99,site_id:8},null])
  ("rejects a branch-link result outside the requested account batch or with unusable IDs: %j", async (row) => {
    state.access.mockResolvedValue({tenantId:2});
    state.accountsResult.mockResolvedValue({data:[{id:10,name:"Cash",account_type:"cash"}],count:1,error:null});
    state.linksResult.mockResolvedValue({data:[row],count:1,error:null});
    await expect(caller().accounts({siteId:7})).rejects.toMatchObject({code:"INTERNAL_SERVER_ERROR"});
  });
  it("does not return account choices when their branch scope could not be read", async () => {
    state.access.mockResolvedValue({tenantId:2});
    state.accountsResult.mockResolvedValue({data:[{id:10,name:"Cash",account_type:"cash"}],count:1,error:null});
    state.linksResult.mockResolvedValue({data:null,error:{message:"query failed"}});
    await expect(caller().accounts({siteId:7})).rejects.toMatchObject({code:"INTERNAL_SERVER_ERROR"});
  });
  it("does not mistake an account with a later-page link for an unrestricted account", async () => {
    state.access.mockResolvedValue({tenantId:2});
    state.accountsResult
      .mockResolvedValueOnce({data:[{id:10,name:"Local",account_type:"cash"}],count:3,error:null})
      .mockResolvedValueOnce({data:[{id:11,name:"Remote",account_type:"cash"},{id:12,name:"Open",account_type:"bank"}],count:3,error:null});
    state.linksResult
      .mockResolvedValueOnce({data:[{account_id:10,site_id:7}],count:2,error:null})
      .mockResolvedValueOnce({data:[{account_id:11,site_id:8}],count:2,error:null});
    await expect(caller().accounts({siteId:7})).resolves.toEqual([
      {id:10,name:"Local",cash:true},{id:12,name:"Open",cash:false},
    ]);
    expect(state.accountsResult.mock.calls).toEqual([[0,99],[1,100]]);
    expect(state.linksResult.mock.calls).toEqual([[0,99],[1,100]]);
  });
  it("keeps account-link filters bounded across multiple account pages", async () => {
    state.access.mockResolvedValue({tenantId:2});
    const rows = Array.from({length:101}, (_, i) => ({id:i+1,name:String(i+1),account_type:"cash"}));
    state.accountsResult
      .mockResolvedValueOnce({data:rows.slice(0,100),count:101,error:null})
      .mockResolvedValueOnce({data:rows.slice(100),count:101,error:null});
    state.linksResult
      .mockResolvedValueOnce({data:[],count:0,error:null})
      .mockResolvedValueOnce({data:[{account_id:101,site_id:8}],count:1,error:null});
    await expect(caller().accounts({siteId:7})).resolves.toHaveLength(100);
    expect(state.linkFilter.mock.calls).toEqual([
      ["account_id",rows.slice(0,100).map(row => row.id)],["account_id",[101]],
    ]);
  });
  it.each([
    {data:[],count:2,error:null},
    {data:[{account_id:10,site_id:7}],count:2,error:null},
    {data:[{account_id:11,site_id:8}],count:3,error:null},
  ])("fails closed if a link page is missing, repeated, or count drifted (%j)", async (secondPage) => {
    state.access.mockResolvedValue({tenantId:2});
    state.accountsResult.mockResolvedValue({data:[{id:10,name:"Cash",account_type:"cash"}],count:1,error:null});
    state.linksResult
      .mockResolvedValueOnce({data:[{account_id:10,site_id:7}],count:2,error:null})
      .mockResolvedValueOnce(secondPage);
    await expect(caller().accounts({siteId:7})).rejects.toMatchObject({code:"INTERNAL_SERVER_ERROR"});
  });
});
