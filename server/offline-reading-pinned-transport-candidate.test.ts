import {beforeEach,afterEach,describe,expect,it,vi} from "vitest";
const m=vi.hoisted(()=>({entitlement:vi.fn(),cycle:vi.fn(),scope:vi.fn(),fence:vi.fn(),roster:vi.fn(),global:vi.fn()}));
vi.mock("./_core/trpc",async()=>{const {initTRPC}=await import("@trpc/server");const t=initTRPC.context<any>().create();return {router:t.router,protectedProcedure:t.procedure};});
vi.mock("./supabase-admin",async(importOriginal)=>{const actual=await importOriginal<typeof import("./supabase-admin")>();return {...actual,supabaseAdmin:m.global};});
vi.mock("./powerhub-supabase",()=>({resolveSupabaseOfflineReadingEntitlement:m.entitlement}));
vi.mock("./mobile-api",()=>({resolveMobileReadingCycle:m.cycle}));
vi.mock("./mobile-delta-service",()=>({loadMobileDeltaScope:m.scope,mobileDeltaFence:m.fence,mobileBootstrapIds:m.roster}));
import {createPinnedOfflineReadingRuntimeTransport as create} from "./offline-reading-runtime-router";
const origin="http://127.0.0.1:54321",actor={id:3,openId:"abcdef12-3456-7890-abcd-ef1234567890"},deviceId="aabbccdd-1111-4111-8111-aabbccddeeff",siteId=5,tenantId=7;
const draft={siteId,subscriberId:8,clientOperationId:"aabbccdd-1111-4111-8111-aabbccddeeaa",readingValue:"23.45",readingAt:"2026-12-31T10:00:00.000Z"};
const scope={tenantId,siteId,userPk:actor.id};
beforeEach(()=>{
 m.global.mockReset().mockImplementation(()=>{throw new Error("ambient admin prohibited");});
 m.entitlement.mockReset().mockResolvedValue({tenantId,siteId,entitlementUntil:1893456000});
 m.cycle.mockReset().mockResolvedValue({cycle:{key:"2026-12",startAt:"2026-12-01",endAt:"2027-01-01"},error:null});
 m.scope.mockReset().mockResolvedValue({distributionEnabled:false,scopeVersion:"s1"});
 m.fence.mockReset().mockResolvedValue({highwater:0,retainedFloor:0,ceiling:10});
 m.roster.mockReset().mockResolvedValue({ids:[8],hasMore:false});
 for(const [k,v] of Object.entries({GITHUB_ACTIONS:"true",GITHUB_REF:"refs/heads/test/cba-runtime-integration-20261207",NODE_ENV:"test",POWERHUB_CBA_LOCAL_OFFLINE_READINGS:"1",SUPABASE_URL:origin,VITE_SUPABASE_URL:origin,VERCEL:undefined,VERCEL_ENV:undefined,CF_PAGES:undefined,POWERHUB_CLOUDFLARE_PAGES:undefined,POWERHUB_CLEAN_LAUNCH_PHASE:undefined}))vi.stubEnv(k,v);
});
afterEach(()=>vi.unstubAllEnvs());
function fixture(patch:Record<string,unknown>={}){
 let current=true;const admin={rpc:vi.fn()};const pinned={user:{...actor,accountStatus:"active",mustChangePassword:false},authProjectUrl:origin,admin,isCurrent:()=>current,...patch};
 return {admin,stop:()=>{current=false;},transport:create(pinned as unknown as Parameters<typeof create>[0],actor,siteId,deviceId)};
}
describe("unmounted pinned offline transport (mock transport only)",()=>{
 it("uses the same verified admin for all entitlement, roster, cycle, fence, reservation, and narrow reconnect operations",async()=>{
  const f=fixture(),t=f.transport;
  await t.resolveEntitlement(actor.id,siteId);
  await t.resolveCycle(tenantId,siteId,draft.readingAt);await t.loadScope(tenantId,actor.id,siteId);await t.loadFence(tenantId,siteId);
  const roster={tenantId,branchId:siteId,userId:actor.id,distributed:false,after:0,ceiling:10,limit:10};await t.loadRoster(roster);
  expect(m.entitlement).toHaveBeenCalledWith(actor.id,siteId,f.admin);expect(m.cycle).toHaveBeenCalledWith(tenantId,siteId,draft.readingAt,f.admin);expect(m.scope).toHaveBeenCalledWith(tenantId,actor.id,siteId,f.admin);expect(m.fence).toHaveBeenCalledWith(tenantId,siteId,f.admin);expect(m.roster).toHaveBeenCalledWith(roster,f.admin);
  f.admin.rpc.mockResolvedValueOnce({data:[{user_id:actor.openId,device_id:deviceId,reserved_until:"2027-01-01T00:00:00.000Z"}],error:null});
  const issuedAt=1798711200,expiresAt=1798711300;await t.reserve({userId:actor.openId,deviceId,issuedAt,expiresAt});
  expect(f.admin.rpc).toHaveBeenNthCalledWith(1,"powerhub_cba_reserve_offline_reading_device",{p_user:actor.openId,p_device:deviceId,p_issued:new Date(issuedAt*1000).toISOString(),p_until:new Date(expiresAt*1000).toISOString()});
  f.admin.rpc.mockResolvedValueOnce({data:[{reading_id:31,status:"approved",replayed:true}],error:null});expect(await t.writePendingReview(scope,draft)).toEqual({id:31,status:"approved",replayed:true});
  expect(f.admin.rpc).toHaveBeenNthCalledWith(2,"powerhub_cba_reconnect_offline_reading_candidate",{p_tenant_id:tenantId,p_site_id:siteId,p_user_id:actor.id,p_subscriber_id:draft.subscriberId,p_client_operation_id:draft.clientOperationId,p_reading_at:draft.readingAt,p_reading_value:draft.readingValue});expect(m.global).not.toHaveBeenCalled();
 });
 it("rejects foreign scope and never falls back when the transactional reconnect gate denies or is absent",async()=>{
  const f=fixture(),t=f.transport;await expect(t.loadFence(tenantId,siteId)).rejects.toMatchObject({code:"FORBIDDEN"});await t.resolveEntitlement(actor.id,siteId);
  await expect(t.writePendingReview({...scope,tenantId:11},draft)).rejects.toMatchObject({code:"FORBIDDEN"});await expect(t.writePendingReview(scope,{...draft,siteId:12})).rejects.toMatchObject({code:"FORBIDDEN"});await expect(t.reserve({userId:actor.openId,deviceId:"aabbccdd-1111-4111-8111-aabbccddeeaa",issuedAt:1,expiresAt:2})).rejects.toMatchObject({code:"FORBIDDEN"});expect(f.admin.rpc).not.toHaveBeenCalled();
  for(const [error,code] of [[{code:"42501",message:"CB_A_COMBINED_LANE_NOT_APPROVED"},"FORBIDDEN"],[{code:"42883"},"SERVICE_UNAVAILABLE"]] as const){f.admin.rpc.mockResolvedValueOnce({data:null,error});await expect(t.writePendingReview(scope,draft)).rejects.toMatchObject({code});}
  expect(f.admin.rpc.mock.calls.map(x=>x[0])).toEqual(["powerhub_cba_reconnect_offline_reading_candidate","powerhub_cba_reconnect_offline_reading_candidate"]);expect(m.global).not.toHaveBeenCalled();
 });
 it("does not return a receipt after Auth drift during a possibly committed reconnect",async()=>{
  const f=fixture(),t=f.transport;await t.resolveEntitlement(actor.id,siteId);f.admin.rpc.mockImplementationOnce(async()=>{f.stop();return {data:[{reading_id:31,status:"pending_review",replayed:false}],error:null};});
  await expect(t.writePendingReview(scope,draft)).rejects.toMatchObject({code:"PRECONDITION_FAILED"});await expect(t.writePendingReview(scope,draft)).rejects.toMatchObject({code:"PRECONDITION_FAILED"});expect(f.admin.rpc).toHaveBeenCalledTimes(1);
 });
});
