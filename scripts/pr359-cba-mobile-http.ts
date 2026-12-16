// Real Express mobile endpoints and real PostgREST on the restored clone.
// Only initial session creation uses the service-role RPC fixture, not Auth sign-in.
import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { supabaseAdmin } from "../server/supabase-admin";
import { hashMobileToken } from "../server/mobile-api";

export async function proveMobileHttp(origin:string,tenant:number,site:number,otherSite:number){
 assert.equal(process.env.GITHUB_ACTIONS,"true");
 assert.equal(process.env.GITHUB_REF,"refs/heads/test/cba-runtime-integration-20261207");
 assert.equal(new URL(origin).hostname,"127.0.0.1");
 assert.equal(new URL(process.env.SUPABASE_URL??"").hostname,"127.0.0.1");
 const admin=supabaseAdmin();
 const user=await admin.from("users").select("id").eq("email","cba-mobile-http-reader@example.invalid").single();
 assert.ok(!user.error&&user.data);
 const actor=Number(user.data.id);
 assert.ok(Number.isSafeInteger(actor)&&actor>0);
 const sub=await admin.from("subscribers").select("id").eq("tenant_id",tenant).eq("site_id",site).eq("phone","0000000991").single();
 assert.ok(!sub.error&&sub.data);
 const subscriber=Number(sub.data.id);
 assert.ok(Number.isSafeInteger(subscriber)&&subscriber>0);
 const prefix="/api/mobile/v1";
 const invoke=async(path:string,method:"GET"|"POST",access?:string,body?:unknown)=>{
  const response=await fetch(origin+prefix+path,{method,headers:{"content-type":"application/json",...(access?{authorization:"Bearer "+access}:{})},
   ...(body===undefined?{}:{body:JSON.stringify(body)}),signal:AbortSignal.timeout(15000)});
  const data=response.status===204?null:await response.json();
  return {status:response.status,data};
 };
 const expectStatus=(r:{status:number;data:any},status:number,label:string)=>{
  assert.equal(r.status,status,label+" code="+String(r.data?.error?.code??"none"));
 };
 const refreshToken=randomBytes(48).toString("base64url");
 const created=await admin.rpc("powerhub_mobile_create_single_device_session",{
  p_user_id:actor,p_tenant_id:tenant,p_refresh_token_hash:hashMobileToken(refreshToken),
  p_device_label:"CB-A disposable HTTP reader",p_expires_at:new Date(Date.now()+86400000).toISOString(),p_now:new Date().toISOString(),
 });
 assert.ok(!created.error);
 assert.equal(created.data?.[0]?.session_status,"created");
 const initialId=Number(created.data?.[0]?.session_id);
 assert.ok(Number.isSafeInteger(initialId)&&initialId>0);
 const rotated=await invoke("/auth/refresh","POST",undefined,{refreshToken});
 expectStatus(rotated,200,"real refresh");
 const access=rotated.data.accessToken;
 assert.equal(typeof access,"string");assert.equal(typeof rotated.data.refreshToken,"string");
 assert.notEqual(rotated.data.refreshToken,refreshToken);
 assert.equal(rotated.data.user.id,actor);assert.equal(rotated.data.user.tenantId,tenant);
 assert.deepEqual(rotated.data.user.branchIds,[site]);
 expectStatus(await invoke("/auth/refresh","POST",undefined,{refreshToken}),401,"old refresh denied");
 expectStatus(await invoke("/auth/me","GET"),401,"missing access");
 expectStatus(await invoke("/auth/me","GET",access+"x"),401,"tampered access");
 expectStatus(await invoke("/auth/me","GET",access),200,"signed access accepted");
 const branchPath="/subscribers/delta?branchId="+site;
 expectStatus(await invoke("/subscribers/delta?branchId="+otherSite+"&bootstrap=true","GET",access),403,"foreign branch denied");
 const noCursor=await invoke(branchPath,"GET",access);expectStatus(noCursor,409,"bootstrap required");
 let next="",hasMore=true,found=false;
 for(let page=0;hasMore&&page<20;page++){
  const result=await invoke(branchPath+(next?"&cursor="+encodeURIComponent(next):"&bootstrap=true")+"&limit=2","GET",access);
  expectStatus(result,200,"bootstrap page");
  assert.equal(result.data.tenantId,tenant);assert.equal(result.data.userId,actor);assert.equal(result.data.branchId,site);
  assert.ok(result.data.upserts.every((x:any)=>x.branchId===site));
  found||=result.data.upserts.some((x:any)=>x.id===subscriber);
  assert.equal(typeof result.data.nextCursor,"string");
  next=result.data.nextCursor;hasMore=result.data.hasMore;
 }
 assert.equal(hasMore,false);assert.ok(found,"fixture subscriber missing from bootstrap");
 expectStatus(await invoke(branchPath+"&cursor="+encodeURIComponent(next+"x"),"GET",access),400,"tampered cursor");
 const input={clientOperationId:randomUUID(),branchId:site,subscriberId:subscriber,readingValue:"25.50",readingAt:new Date().toISOString(),captureMethod:"manual"};
 const concurrent=await Promise.all([invoke("/readings","POST",access,input),invoke("/readings","POST",access,input)]);
 assert.deepEqual(concurrent.map(r=>r.status).sort((a,b)=>a-b),[200,201],"two exact concurrent requests");
 const first=concurrent.find(r=>r.status===201)!;
 const replay=concurrent.find(r=>r.status===200)!;
 assert.equal(first.data.replayed,false);assert.equal(replay.data.replayed,true);assert.equal(replay.data.id,first.data.id);
 const exact=await invoke("/readings","POST",access,{...input,readingValue:"25.5"});expectStatus(exact,200,"equivalent decimal retry");
 assert.equal(exact.data.id,first.data.id);
 for(const change of [{readingValue:"26.00"},{notes:"changed retry"},{fieldVerified:true},{isReadingReset:true},{readingAt:new Date(Date.parse(input.readingAt)+1000).toISOString()}]){
  const denied=await invoke("/readings","POST",access,{...input,...change});expectStatus(denied,409,"changed reading intent");
  assert.equal(denied.data.error.code,"IDEMPOTENCY_KEY_REUSED");
 }
 console.log("PR359_CBA_MOBILE_HTTP_EXACT_INTENT_PASS; two concurrent exact requests, five changed intents denied");
 const changedBranch=await invoke("/readings","POST",access,{...input,branchId:otherSite});expectStatus(changedBranch,403,"foreign branch write");
 const rows=await admin.from("meter_readings").select("id,subscriber_id,entered_by_user_id,reading_value").eq("tenant_id",tenant).eq("client_operation_id",input.clientOperationId);
 assert.ok(!rows.error);assert.equal(rows.data?.length,1);
 assert.equal(Number(rows.data?.[0]?.id),first.data.id);
 assert.equal(Number(rows.data?.[0]?.subscriber_id),subscriber);assert.equal(Number(rows.data?.[0]?.entered_by_user_id),actor);
 assert.equal(Number(rows.data?.[0]?.reading_value),25.5);
 let seen=false;hasMore=true;
 for(let page=0;hasMore&&page<20;page++){
  const delta=await invoke(branchPath+"&cursor="+encodeURIComponent(next)+"&limit=2","GET",access);expectStatus(delta,200,"delta after reading");
  assert.equal(delta.data.mode,"delta");
  seen||=delta.data.upserts.some((x:any)=>x.id===subscriber&&x.currentCycleReading?.readingId===first.data.id);
  next=delta.data.nextCursor;hasMore=delta.data.hasMore;
 }
 assert.equal(hasMore,false);assert.ok(seen,"committed reading not projected by delta");
 expectStatus(await invoke("/auth/logout","POST",access),204,"logout");
 expectStatus(await invoke("/auth/me","GET",access),401,"revoked signed token denied");
 expectStatus(await invoke("/auth/refresh","POST",undefined,{refreshToken:rotated.data.refreshToken}),401,"revoked refresh denied");
 const session=await admin.from("mobile_api_sessions").select("revoked_at").eq("id",initialId).eq("user_id",actor).eq("tenant_id",tenant).single();
 assert.ok(!session.error&&session.data?.revoked_at);
 console.log("PR359_CBA_MOBILE_REAL_HTTP_REFRESH_BOOTSTRAP_READING_DELTA_LOGOUT_PASS; real issued JWT, one committed reading, exact retry, wrong branch and revoked credentials denied; initial session seeded, no Auth password sign-in or Android device claim");
}
