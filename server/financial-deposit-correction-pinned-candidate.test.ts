import {describe,expect,it,vi,beforeEach,afterEach} from "vitest";
const m=vi.hoisted(()=>({role:vi.fn(),global:vi.fn(),verify:vi.fn(),profile:vi.fn()}));
vi.mock("./_core/trpc",async()=>{const {initTRPC}=await import("@trpc/server");const t=initTRPC.context<any>().create();return {router:t.router,protectedProcedure:t.procedure};});
vi.mock("./powerhub-supabase",()=>({requireSupabaseSiteRole:m.role}));
vi.mock("@supabase/supabase-js",()=>({createClient:(url:string,key:string)=>({auth:{getClaims:(token:string)=>m.verify(url,key,token)}})}));
vi.mock("./supabase-profile",()=>({syncSupabaseProfile:m.profile}));
vi.mock("./supabase-admin",async(importOriginal)=>{const actual=await importOriginal<typeof import("./supabase-admin")>();return {...actual,supabaseAdmin:m.global};});
import {authenticateSupabaseRequestForCandidate as verifyCandidate} from "./_core/supabase-auth";
import {createPinnedFinancialDepositCorrectionCandidateRouter as create} from "./financial-deposit-correction-pinned-candidate";
import type {ReviewedRuntimeTuple} from "./cba-launch-runtime-observer-candidate";
const op="aabbccdd-1111-4111-8111-aabbccddeeff",siteId=5,actor={id:7,openId:"aabbccdd-1111-4111-8111-aabbccddeefd",accountStatus:"active",mustChangePassword:false,role:"user",platformRole:null};
const checker={...actor,id:9,openId:"aabbccdd-1111-4111-8111-aabbccddeeaa"};
const origin="http://127.0.0.1:54321";
const tuple={origin:"https://wfsaitbkrxjufhihjyim.supabase.co",projectRef:"wfsaitbkrxjufhihjyim",epoch:2,revision:"a".repeat(40),repairedSha:"b".repeat(64),catalogSha:"c".repeat(64),sourceInventorySha:"d".repeat(64),preparedInventorySha:"e".repeat(64)} as ReviewedRuntimeTuple;
const statusArgs={p_lane:"finance",p_origin:tuple.origin,p_project_ref:tuple.projectRef,p_epoch:2,p_revision:tuple.revision,p_repaired_sha:tuple.repairedSha,p_catalog_sha:tuple.catalogSha,p_source_inventory_sha:tuple.sourceInventorySha,p_prepared_inventory_sha:tuple.preparedInventorySha};
const receiptInput={siteId,operationId:op,kind:"receipt" as const,sourceId:8,reason:"documented source correction",reference:"refund-ref-123"};
const preview={operationId:op,status:"preview_only",executionAuthorized:false,accountingCertification:"NOT_CERTIFIED",amount:50,period:"2026-12",invoiceId:1,subscriberId:2,originalGLId:3,invoiceCreditBefore:50,invoiceCreditAfter:0,receivableBefore:0,receivableAfter:50,depositBefore:0,depositAfter:50,cashDelta:0,paymentDelta:0,paymentCompletionEventDelta:0,lotRestorations:[{allocationId:1,receiptId:2,amount:50}],proposedLines:[{code:"1200",side:"debit",amount:50},{code:"2260",side:"credit",amount:50}]};
beforeEach(()=>{m.role.mockReset().mockResolvedValue({tenantId:4});m.global.mockReset();m.verify.mockReset();m.profile.mockReset();for(const [k,v] of Object.entries({GITHUB_ACTIONS:"true",GITHUB_REF:"refs/heads/test/cba-runtime-integration-20261207",NODE_ENV:"test",POWERHUB_CBA_LOCAL_DEPOSIT_CORRECTIONS:"1",SUPABASE_URL:origin,VITE_SUPABASE_URL:origin,VITE_SUPABASE_PUBLISHABLE_KEY:"sb_publishable_fixture",SUPABASE_SERVICE_ROLE_KEY:"sb_secret_fixture",VERCEL:undefined,VERCEL_ENV:undefined,CF_PAGES:undefined,POWERHUB_CLOUDFLARE_PAGES:undefined,POWERHUB_CLEAN_LAUNCH_PHASE:undefined}))vi.stubEnv(k,v);});
afterEach(()=>vi.unstubAllEnvs());
let seq=0;
const device="11111111-1111-4111-8111-111111111111";
function query(data:unknown){const q:any={maybeSingle:vi.fn().mockResolvedValue({data,error:null})};for(const k of ["select","eq","order","limit"])q[k]=vi.fn().mockReturnThis();return q;}
async function fixture(acting=actor){
 const row={operation_id:op,tenant_id:4,site_id:siteId,original_gl_id:6,requested_by:7,original_payment_id:8,reason:receiptInput.reason,refund_document_reference:receiptInput.reference,amount:50,approved_by:null};
 const q=query(row),maintenance=query({is_enabled:false,message:null}),site=query({id:siteId,tenant_id:4}),sub=query({tenant_id:4,status:"active",read_only_until:null});
 const business=vi.fn();const admin={rpc:vi.fn((name:string,args:unknown)=>name==="powerhub_claim_user_device"?Promise.resolve({data:[{allowed:true}],error:null}):business(name,args)),from:vi.fn((table:string)=>table==="platform_settings"?maintenance:table==="sites"?site:table==="tenant_subscriptions"?sub:q)};
 const enc=(x:unknown)=>Buffer.from(JSON.stringify(x)).toString("base64url");const claims={sub:acting.openId,role:"authenticated",email:"fixture@example.test",exp:Math.floor(Date.now()/1000)+600,jti:String(++seq)};
 const req={headers:{authorization:"Bearer "+enc({alg:"HS256"})+"."+enc(claims)+".synthetic","x-powerhub-device-id":device}};
 m.verify.mockResolvedValueOnce({data:{claims},error:null});m.profile.mockResolvedValueOnce(acting);m.global.mockReturnValueOnce(admin);
 const pinned=await verifyCandidate(req);m.global.mockClear();const router=create(tuple);const caller=router.createCaller({req,user:pinned.user} as any);
 return {caller,router,admin,business,q,maintenance,site,sub,req,pinned,stop:()=>{req.headers.authorization="Bearer invalid";}};
}
const ok={data:true,error:null};
describe("unmounted pinned finance handler contract (mock transport only)",()=>{
 it("reuses actual verified request and pinned admin for permission/status/request/preview/review checks",async()=>{
  const f=await fixture();expect(await f.caller.availability({siteId})).toEqual({siteId,available:false});expect(f.admin.rpc).not.toHaveBeenCalled();
  f.business.mockResolvedValueOnce(ok).mockResolvedValueOnce({data:{operationId:op,status:"pending_review",replayed:false},error:null});expect((await f.caller.request(receiptInput)).executionAuthorized).toBe(false);
  expect(f.admin.rpc).toHaveBeenCalledWith("powerhub_claim_user_device",{p_user_id:actor.openId,p_device_id:device,p_lease_until:expect.any(String)});
  expect(f.site.eq).toHaveBeenCalledWith("id",siteId);expect(f.sub.eq).toHaveBeenCalledWith("tenant_id",4);
  expect(f.business).toHaveBeenNthCalledWith(1,"powerhub_cba_launch_lane_status_candidate",statusArgs);expect(f.business).toHaveBeenNthCalledWith(2,"powerhub_cba_deposit_receipt_correction_request",{p_tenant:4,p_site:siteId,p_maker:actor.id,p_operation:op,p_reason:receiptInput.reason,p_payment:8,p_reference:receiptInput.reference});
  f.business.mockResolvedValueOnce(ok).mockResolvedValueOnce({data:preview,error:null});expect((await f.caller.previewApplication({siteId,operationId:op})).status).toBe("preview_only");expect(f.business).toHaveBeenNthCalledWith(4,"powerhub_cba_deposit_application_correction_preview",{p_tenant:4,p_site:siteId,p_operation:op,p_reviewer:actor.id});
  f.business.mockResolvedValueOnce(ok);expect((await f.caller.review({siteId,operationId:op,kind:"receipt"})).canApprove).toBe(false);expect(f.admin.from).toHaveBeenCalledWith("financial_deposit_receipt_corrections_cba");expect(f.q.eq.mock.calls).toEqual([["tenant_id",4],["site_id",siteId],["operation_id",op]]);
  expect(m.global).not.toHaveBeenCalled();
  const c=await fixture(checker);c.business.mockResolvedValueOnce(ok).mockResolvedValueOnce({data:{operationId:op,status:"compensated",refundPaymentId:21,refundGLEntryId:22,replayed:false,accountingCertification:"NOT_CERTIFIED"},error:null});expect((await c.caller.approve({siteId,operationId:op,kind:"receipt",confirmIndependentReview:true})).candidateOnly).toBe(true);expect(c.business).toHaveBeenNthCalledWith(2,"powerhub_cba_deposit_receipt_correction_approve",{p_tenant:4,p_site:siteId,p_checker:checker.id,p_operation:op});
  expect(m.global).not.toHaveBeenCalled();for(const cap of ["collectPayments","viewFinancialReports"])expect(m.role).toHaveBeenCalledWith(actor.id,siteId,["owner","manager","accountant"],cap,f.admin);
 });
 it("closed, coercion, unavailable status and drift do not contact business RPCs",async()=>{
  for(const response of [{data:false,error:null},{data:"true",error:null},{data:true,error:{code:"PGRST"}},{data:null,error:null}]){
   const f=await fixture();f.business.mockResolvedValueOnce(response);await expect(f.caller.request(receiptInput)).rejects.toMatchObject({code:"PRECONDITION_FAILED"});expect(f.business).toHaveBeenCalledTimes(1);expect(f.admin.from).not.toHaveBeenCalledWith("financial_deposit_receipt_corrections_cba");
  }
  const f=await fixture();f.business.mockImplementationOnce(async()=>{f.stop();return ok;});await expect(f.caller.request(receiptInput)).rejects.toMatchObject({code:"INTERNAL_SERVER_ERROR"});expect(f.business).toHaveBeenCalledTimes(1);
 });
 it("denies foreign request/profile, permission and hosted configuration without status or business RPC",async()=>{
  const f=await fixture();for(const other of [{req:{...f.req},user:f.pinned.user},{req:f.req,user:{...f.pinned.user}}])await expect(f.router.createCaller(other as any).request(receiptInput)).rejects.toMatchObject({code:"PRECONDITION_FAILED"});expect(f.business).not.toHaveBeenCalled();expect(f.admin.rpc).not.toHaveBeenCalled();
  const g=await fixture();m.role.mockRejectedValueOnce(new Error("scope denied"));await expect(g.caller.request(receiptInput)).rejects.toThrow("scope denied");expect(g.business).not.toHaveBeenCalled();
  const h=await fixture();vi.stubEnv("VERCEL","1");await expect(h.caller.request(receiptInput)).rejects.toMatchObject({code:"PRECONDITION_FAILED"});expect(h.admin.rpc).not.toHaveBeenCalled();
 });
 it("uses parsed site and capability-derived tenant for mutation retention but not query",async()=>{
  const f=await fixture();f.sub.maybeSingle.mockResolvedValue({data:{tenant_id:4,status:"cancelled",read_only_until:new Date(Date.now()+60000).toISOString()},error:null});
  await expect(f.caller.request(receiptInput)).rejects.toMatchObject({code:"FORBIDDEN",message:expect.stringContaining("للقراءة فقط")});expect(f.business).not.toHaveBeenCalled();
  expect(f.site.eq).toHaveBeenCalledWith("id",siteId);expect(f.sub.eq).toHaveBeenCalledWith("tenant_id",4);for(const cap of ["collectPayments","viewFinancialReports"])expect(m.role).toHaveBeenCalledWith(actor.id,siteId,["owner","manager","accountant"],cap,f.admin);
  f.business.mockResolvedValueOnce(ok).mockResolvedValueOnce({data:preview,error:null});expect((await f.caller.previewApplication({siteId,operationId:op})).status).toBe("preview_only");expect(f.sub.maybeSingle).toHaveBeenCalledTimes(1);expect(f.business).toHaveBeenNthCalledWith(2,"powerhub_cba_deposit_application_correction_preview",{p_tenant:4,p_site:siteId,p_operation:op,p_reviewer:actor.id});expect(m.global).not.toHaveBeenCalled();
  const g=await fixture();g.site.maybeSingle.mockResolvedValue({data:{id:siteId,tenant_id:99},error:null});await expect(g.caller.request(receiptInput)).rejects.toMatchObject({code:"FORBIDDEN"});expect(g.sub.maybeSingle).not.toHaveBeenCalled();expect(g.business).not.toHaveBeenCalled();expect(m.global).not.toHaveBeenCalled();
 });
 it("denies replaced device/request during candidate operation without business mutation or fallback",async()=>{
  const f=await fixture();f.admin.rpc.mockImplementationOnce(async()=>{f.req.headers["x-powerhub-device-id"]="22222222-2222-4222-8222-222222222222";return {data:[{allowed:true}],error:null};});await expect(f.caller.request(receiptInput)).rejects.toMatchObject({code:"FORBIDDEN"});expect(f.business).not.toHaveBeenCalled();expect(m.global).not.toHaveBeenCalled();
  const g=await fixture();g.business.mockImplementationOnce(async()=>{g.req.headers["x-powerhub-device-id"]="22222222-2222-4222-8222-222222222222";return ok;});await expect(g.caller.request(receiptInput)).rejects.toMatchObject({code:"INTERNAL_SERVER_ERROR"});expect(g.business).toHaveBeenCalledTimes(1);expect(m.global).not.toHaveBeenCalled();
 });
});
