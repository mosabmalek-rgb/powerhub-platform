import {beforeEach,afterEach,describe,expect,it,vi} from "vitest";
const m=vi.hoisted(()=>({entitlement:vi.fn(),cycle:vi.fn(),scope:vi.fn(),fence:vi.fn(),roster:vi.fn(),global:vi.fn(),verify:vi.fn(),profile:vi.fn()}));
vi.mock("./_core/trpc",async()=>{const {initTRPC}=await import("@trpc/server");const t=initTRPC.context<any>().create();return {router:t.router,protectedProcedure:t.procedure};});
vi.mock("./supabase-admin",async(importOriginal)=>{const actual=await importOriginal<typeof import("./supabase-admin")>();return {...actual,supabaseAdmin:m.global};});
vi.mock("./powerhub-supabase",()=>({resolveSupabaseOfflineReadingEntitlement:m.entitlement}));
vi.mock("@supabase/supabase-js",()=>({createClient:(url:string,key:string)=>({auth:{getClaims:(token:string)=>m.verify(url,key,token)}})}));
vi.mock("./supabase-profile",()=>({syncSupabaseProfile:m.profile}));
vi.mock("./mobile-api",()=>({resolveMobileReadingCycle:m.cycle}));
vi.mock("./mobile-delta-service",()=>({loadMobileDeltaScope:m.scope,mobileDeltaFence:m.fence,mobileBootstrapIds:m.roster}));
import {createPinnedOfflineReadingRuntimeTransport as create,createPinnedOfflineReadingCandidateRouter} from "./offline-reading-runtime-router";
import {authenticateSupabaseRequestForCandidate as verifyCandidate} from "./_core/supabase-auth";
import {generateKeyPair,exportJWK} from "jose";
import {verifyOfflineReadingGrant} from "../shared/offline-reading-grant";
import type {ReviewedRuntimeTuple} from "./cba-launch-runtime-observer-candidate";
const origin="http://127.0.0.1:54321",actor={id:3,openId:"abcdef12-3456-7890-abcd-ef1234567890"},deviceId="aabbccdd-1111-4111-8111-aabbccddeeff",siteId=5,tenantId=7;
const draft={siteId,subscriberId:8,clientOperationId:"aabbccdd-1111-4111-8111-aabbccddeeaa",readingValue:"23.45",readingAt:"2026-12-31T10:00:00.000Z"};
const scope={tenantId,siteId,userPk:actor.id};
beforeEach(()=>{
 m.global.mockReset().mockImplementation(()=>{throw new Error("ambient admin prohibited");});
 m.verify.mockReset();m.profile.mockReset();
 m.entitlement.mockReset().mockResolvedValue({tenantId,siteId,entitlementUntil:1893456000});
 m.cycle.mockReset().mockResolvedValue({cycle:{key:"2026-12",startAt:"2026-12-01",endAt:"2027-01-01"},error:null});
 m.scope.mockReset().mockResolvedValue({distributionEnabled:false,scopeVersion:"s1"});
 m.fence.mockReset().mockResolvedValue({highwater:0,retainedFloor:0,ceiling:10});
 m.roster.mockReset().mockResolvedValue({ids:[8],hasMore:false});
 for(const [k,v] of Object.entries({GITHUB_ACTIONS:"true",GITHUB_REF:"refs/heads/test/cba-runtime-integration-20261207",NODE_ENV:"test",POWERHUB_CBA_LOCAL_OFFLINE_READINGS:"1",SUPABASE_URL:origin,VITE_SUPABASE_URL:origin,VITE_SUPABASE_PUBLISHABLE_KEY:"sb_publishable_fixture",SUPABASE_SERVICE_ROLE_KEY:"sb_secret_fixture",VERCEL:undefined,VERCEL_ENV:undefined,CF_PAGES:undefined,POWERHUB_CLOUDFLARE_PAGES:undefined,POWERHUB_CLEAN_LAUNCH_PHASE:undefined}))vi.stubEnv(k,v);
});
afterEach(()=>vi.unstubAllEnvs());
let seq=0;
function query(data:unknown){const q:any={maybeSingle:vi.fn().mockResolvedValue({data,error:null})};for(const name of ["select","eq","order","limit"])q[name]=vi.fn().mockReturnThis();return q;}
async function fixture(){
 const maintenance=query({is_enabled:false,message:null}),site=query({id:siteId,tenant_id:tenantId}),sub=query({tenant_id:tenantId,status:"active",read_only_until:null});
 const admin={rpc:vi.fn(),from:vi.fn((table:string)=>table==="platform_settings"?maintenance:table==="sites"?site:sub)};
 const enc=(v:unknown)=>Buffer.from(JSON.stringify(v)).toString("base64url"),claims={sub:actor.openId,role:"authenticated",email:"offline-fixture@example.test",exp:Math.floor(Date.now()/1000)+600,jti:String(++seq)};
 const req={headers:{authorization:"Bearer "+enc({alg:"HS256"})+"."+enc(claims)+".synthetic","x-powerhub-device-id":deviceId}};
 m.verify.mockResolvedValueOnce({data:{claims},error:null});m.profile.mockResolvedValueOnce({...actor,role:"user",platformRole:null,accountStatus:"active",mustChangePassword:false});m.global.mockReturnValueOnce(admin);
 const pinned=await verifyCandidate(req);m.global.mockClear();const ctx={req,user:pinned.user} as any;
 return {admin,ctx,req,pinned,maintenance,site,sub,stop:()=>{req.headers.authorization="Bearer invalid";},transport:create(ctx,siteId,deviceId)};
}
describe("unmounted pinned offline transport (mock transport only)",()=>{
 it("uses the same verified admin for all entitlement, roster, cycle, fence, reservation, and narrow reconnect operations",async()=>{
  const f=await fixture(),t=f.transport;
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
  const f=await fixture(),t=f.transport;await expect(t.loadFence(tenantId,siteId)).rejects.toMatchObject({code:"FORBIDDEN"});await t.resolveEntitlement(actor.id,siteId);
  await expect(t.writePendingReview({...scope,tenantId:11},draft)).rejects.toMatchObject({code:"FORBIDDEN"});await expect(t.writePendingReview(scope,{...draft,siteId:12})).rejects.toMatchObject({code:"FORBIDDEN"});await expect(t.reserve({userId:actor.openId,deviceId:"aabbccdd-1111-4111-8111-aabbccddeeaa",issuedAt:1,expiresAt:2})).rejects.toMatchObject({code:"FORBIDDEN"});expect(f.admin.rpc).not.toHaveBeenCalled();
  for(const [error,code] of [[{code:"42501",message:"CB_A_COMBINED_LANE_NOT_APPROVED"},"FORBIDDEN"],[{code:"42883"},"SERVICE_UNAVAILABLE"]] as const){f.admin.rpc.mockResolvedValueOnce({data:null,error});await expect(t.writePendingReview(scope,draft)).rejects.toMatchObject({code});}
  expect(f.admin.rpc.mock.calls.map(x=>x[0])).toEqual(["powerhub_cba_reconnect_offline_reading_candidate","powerhub_cba_reconnect_offline_reading_candidate"]);expect(m.global).not.toHaveBeenCalled();
 });
 it("does not return a receipt after Auth drift during a possibly committed reconnect",async()=>{
  const f=await fixture(),t=f.transport;await t.resolveEntitlement(actor.id,siteId);f.admin.rpc.mockImplementationOnce(async()=>{f.stop();return {data:[{reading_id:31,status:"pending_review",replayed:false}],error:null};});
  await expect(t.writePendingReview(scope,draft)).rejects.toMatchObject({code:"PRECONDITION_FAILED"});await expect(t.writePendingReview(scope,draft)).rejects.toMatchObject({code:"PRECONDITION_FAILED"});expect(f.admin.rpc).toHaveBeenCalledTimes(1);
 });
 it("rejects copied request/profile or a foreign device before provider transport",async()=>{
  const f=await fixture();expect(()=>create({...f.ctx,req:{...f.req}},siteId,deviceId)).toThrow();
  expect(()=>create({...f.ctx,user:{...f.pinned.user}},siteId,deviceId)).toThrow();
  expect(()=>create(f.ctx,siteId,"22222222-2222-4222-8222-222222222222")).toThrow();
  expect(f.admin.rpc).not.toHaveBeenCalled();expect(m.global).not.toHaveBeenCalled();
 });
});
const tuple={origin:"https://wfsaitbkrxjufhihjyim.supabase.co",projectRef:"wfsaitbkrxjufhihjyim",epoch:2,revision:"a".repeat(40),repairedSha:"b".repeat(64),catalogSha:"c".repeat(64),sourceInventorySha:"d".repeat(64),preparedInventorySha:"e".repeat(64)} as ReviewedRuntimeTuple;
const statusArgs={p_lane:"offline",p_origin:tuple.origin,p_project_ref:tuple.projectRef,p_epoch:2,p_revision:tuple.revision,p_repaired_sha:tuple.repairedSha,p_catalog_sha:tuple.catalogSha,p_source_inventory_sha:tuple.sourceInventorySha,p_prepared_inventory_sha:tuple.preparedInventorySha};
async function runtimeFixture(){
 const f=await fixture(),keys=await generateKeyPair("ES256",{extractable:true});vi.stubEnv("POWERHUB_CBA_OFFLINE_PRIVATE_JWK",JSON.stringify(await exportJWK(keys.privateKey)));vi.stubEnv("POWERHUB_CBA_OFFLINE_PUBLIC_JWK",JSON.stringify(await exportJWK(keys.publicKey)));
 const t=Math.floor(Date.now()/1000),at=(s:number)=>new Date(s*1000).toISOString();
 m.entitlement.mockResolvedValue({tenantId,siteId,entitlementUntil:t+1800});
 m.cycle.mockResolvedValue({cycle:{key:"MONTHLY:"+at(t).slice(0,10),startAt:at(t-60),endAt:at(t+3600)},error:null});
 const state={status:[] as unknown[],statusCalls:0,afterReserve:()=>{},afterStatus:(_ordinal:number)=>{}};
 f.admin.rpc.mockImplementation(async(name:string,args:any)=>{
  if(name==="powerhub_claim_user_device")return {data:[{allowed:true}],error:null};
  if(name==="powerhub_cba_launch_lane_status_candidate"){state.statusCalls++;state.afterStatus(state.statusCalls);return {data:state.status.length?state.status.shift():true,error:null};}
  if(name==="powerhub_cba_reserve_offline_reading_device"){state.afterReserve();return {data:[{user_id:args.p_user,device_id:args.p_device,reserved_until:args.p_until}],error:null};}
  if(name==="powerhub_cba_reconnect_offline_reading_candidate")return {data:[{reading_id:31,status:"pending_review",replayed:false}],error:null};
  throw new Error("unexpected RPC "+name);
 });
 const router=createPinnedOfflineReadingCandidateRouter(tuple);return {...f,keys,state,router,caller:router.createCaller(f.ctx)};
}
describe("unmounted verified candidate factory (mock transport and actual signer)",()=>{
 it("uses same verified request for issue/sign/verification-only reconnect and narrow writer",async()=>{
  const f=await runtimeFixture();const grant=await f.caller.issue({siteId});
  expect(grant.binding).toMatchObject({userId:actor.openId,userPk:actor.id,tenantId,siteId,deviceId});expect(grant.roster.ids).toEqual([8]);
  expect(await verifyOfflineReadingGrant(grant.token,f.keys.publicKey,grant.binding,Math.floor(Date.now()/1000))).toEqual({expiresAt:grant.expiresAt});
  expect(f.admin.rpc.mock.calls.map(x=>x[0])).toEqual(["powerhub_claim_user_device","powerhub_cba_launch_lane_status_candidate","powerhub_cba_reserve_offline_reading_device","powerhub_cba_launch_lane_status_candidate"]);
  expect(f.admin.rpc).toHaveBeenNthCalledWith(2,"powerhub_cba_launch_lane_status_candidate",statusArgs);expect(f.site.eq).toHaveBeenCalledWith("id",siteId);expect(f.sub.eq).toHaveBeenCalledWith("tenant_id",tenantId);
  vi.stubEnv("POWERHUB_CBA_OFFLINE_PRIVATE_JWK",undefined);const captured={...draft,readingAt:new Date().toISOString()};
  const saved=await f.caller.reconnectReview({...captured,grant});expect(saved).toMatchObject({readingId:31,status:"pending_review",replayed:false,clientOperationId:captured.clientOperationId});
  expect(f.admin.rpc).toHaveBeenLastCalledWith("powerhub_cba_reconnect_offline_reading_candidate",{p_tenant_id:tenantId,p_site_id:siteId,p_user_id:actor.id,p_subscriber_id:captured.subscriberId,p_client_operation_id:captured.clientOperationId,p_reading_at:captured.readingAt,p_reading_value:captured.readingValue});
  expect(f.admin.rpc.mock.calls.some(x=>x[0]==="powerhub_mobile_create_field_reading")).toBe(false);expect(m.global).not.toHaveBeenCalled();
 });
 it("denies stale context or observed revoke before returning a grant",async()=>{
  const a=await runtimeFixture();a.state.afterReserve=()=>a.stop();await expect(a.caller.issue({siteId})).rejects.toMatchObject({code:"PRECONDITION_FAILED"});expect(a.state.statusCalls).toBe(1);expect(a.admin.rpc.mock.calls.filter(x=>x[0]==="powerhub_cba_reserve_offline_reading_device")).toHaveLength(1);expect(m.global).not.toHaveBeenCalled();
  const b=await runtimeFixture();b.state.status=[true,false];await expect(b.caller.issue({siteId})).rejects.toMatchObject({code:"PRECONDITION_FAILED"});expect(b.state.statusCalls).toBe(2);expect(b.admin.rpc.mock.calls.filter(x=>x[0]==="powerhub_cba_reserve_offline_reading_device")).toHaveLength(1);expect(m.global).not.toHaveBeenCalled();
  const c=await runtimeFixture();c.state.afterStatus=n=>{if(n===2)c.req.headers["x-powerhub-device-id"]="22222222-2222-4222-8222-222222222222";};await expect(c.caller.issue({siteId})).rejects.toMatchObject({code:"PRECONDITION_FAILED"});expect(c.state.statusCalls).toBe(2);expect(m.global).not.toHaveBeenCalled();
 });
 it("parsed mutation retention and exact request deny before grant/reading writes",async()=>{
  const f=await runtimeFixture();f.sub.maybeSingle.mockResolvedValue({data:{tenant_id:tenantId,status:"cancelled",read_only_until:new Date(Date.now()+60000).toISOString()},error:null});await expect(f.caller.issue({siteId})).rejects.toMatchObject({code:"FORBIDDEN"});expect(f.state.statusCalls).toBe(0);expect(f.admin.rpc.mock.calls.some(x=>x[0]==="powerhub_cba_reserve_offline_reading_device")).toBe(false);expect(m.global).not.toHaveBeenCalled();
  const g=await runtimeFixture();const copied=g.router.createCaller({req:{...g.req},user:g.pinned.user} as any);await expect(copied.issue({siteId})).rejects.toMatchObject({code:"PRECONDITION_FAILED"});expect(g.admin.rpc).not.toHaveBeenCalled();expect(m.global).not.toHaveBeenCalled();
 });
});
