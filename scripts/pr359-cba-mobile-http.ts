// Real Express mobile endpoints and real PostgREST on the restored clone.
// Password authentication uses real GoTrue on the unlinked provider stack;
// application RPC and durable sessions/reading writes use its restored clone.
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { writeFile } from "node:fs/promises";
import { join, resolve } from "node:path";
import { supabaseAdmin } from "../server/supabase-admin";

type StaffSuspensionAction=(profileId:number,window:{startsAt:string;endsAt:string}|null)=>Promise<void>;

export async function proveMobileHttp(origin:string,tenant:number,site:number,otherSite:number,setStaffSuspension:StaffSuspensionAction){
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
 const password=process.env.CBA_MOBILE_AUTH_PASSWORD;
 assert.ok(password&&password.length>=32);
 const credentials={email:"cba-mobile-http-reader@example.invalid",password,tenantId:tenant,deviceLabel:"CB-A disposable HTTP reader"};
 expectStatus(await invoke("/auth/login","POST",undefined,{...credentials,password:password+"-invalid"}),401,"real Auth rejects wrong password");
 const login=await invoke("/auth/login","POST",undefined,credentials);
 expectStatus(login,200,"real password login");
 assert.equal(login.data.user.id,actor);assert.equal(login.data.user.tenantId,tenant);
 assert.deepEqual(login.data.user.branchIds,[site]);
 const initialId=Number(login.data.sessionId);
 assert.ok(Number.isSafeInteger(initialId)&&initialId>0);
 const refreshToken=login.data.refreshToken;
 assert.equal(typeof refreshToken,"string");
 const duplicate=await invoke("/auth/login","POST",undefined,{...credentials,deviceLabel:"CB-A second device"});
 expectStatus(duplicate,409,"single active device enforced through login");
 assert.equal(duplicate.data.error.code,"MOBILE_SESSION_ALREADY_ACTIVE");
 console.log("PR359_CBA_MOBILE_PASSWORD_LOGIN_SINGLE_DEVICE_PASS; real GoTrue credentials; restored application session");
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
 // A previously authenticated field device may have queued work. The
 // adopted owner/staff lifecycle must stop reads and both types of upload
 // until authorization is restored, not merely reject new sign-ins.
 const {data:profile,error:profileError}=await admin.from("staff_profiles").select("id,suspension_started_at,suspension_ends_at")
  .eq("tenant_id",tenant).eq("site_id",site).eq("user_id",actor).eq("role","technician").eq("is_active",true).single();
 assert.ok(!profileError&&profile&&profile.suspension_started_at===null&&profile.suspension_ends_at===null);
 const profileId=Number(profile.id);
 assert.ok(Number.isSafeInteger(profileId)&&profileId>0);
 const queued={...input,clientOperationId:randomUUID(),readingValue:"26.00"};
 // Reading rows inherit branch scope from their subscriber, not a site_id column.
 const readOperationRows=()=>admin.from("meter_readings").select("id,subscriber_id,reading_value")
  .eq("tenant_id",tenant).in("client_operation_id",[input.clientOperationId,queued.clientOperationId]);
 const beforeSuspension=await readOperationRows();
 assert.equal(beforeSuspension.error?.code,undefined,"pre-suspension operation lookup");
 assert.deepEqual(beforeSuspension.data,[{id:rows.data![0].id,subscriber_id:rows.data![0].subscriber_id,reading_value:rows.data![0].reading_value}]);
 const suspensionNow=Date.now();
 await setStaffSuspension(profileId,{startsAt:new Date(suspensionNow-1000).toISOString(),endsAt:new Date(suspensionNow+3_600_000).toISOString()});
 try{
  expectStatus(await invoke("/auth/me","GET",access),401,"suspended reader cannot access profile");
  expectStatus(await invoke(branchPath+"&cursor="+encodeURIComponent(next),"GET",access),401,"suspended reader cannot consume its old delta");
  expectStatus(await invoke("/readings","POST",access,input),401,"suspended reader cannot replay an already committed reading");
  expectStatus(await invoke("/readings","POST",access,queued),401,"suspended reader cannot flush uncommitted outbox entry");
  const deniedLogin=await invoke("/auth/login","POST",undefined,credentials);
  expectStatus(deniedLogin,403,"valid password cannot bypass staff suspension");
  assert.equal(deniedLogin.data.error.code,"MOBILE_ACCESS_DENIED");
  assert.equal(deniedLogin.data.accessToken,undefined);
  const suspendedRows=await readOperationRows();
  assert.ok(!suspendedRows.error);
  assert.deepEqual(suspendedRows.data,beforeSuspension.data,"suspension denial must create no reading or replay change");
 }finally{
  await setStaffSuspension(profileId,null);
 }
 expectStatus(await invoke("/auth/me","GET",access),200,"owner clearance restores live field scope");
 const recoveredReplay=await invoke("/readings","POST",access,input);
 expectStatus(recoveredReplay,200,"same committed outbox entry after owner clearance");
 assert.equal(recoveredReplay.data.replayed,true);
 assert.equal(recoveredReplay.data.id,first.data.id);
 const afterClear=await readOperationRows();
 assert.ok(!afterClear.error);assert.deepEqual(afterClear.data,beforeSuspension.data);
 console.log("PR359_CBA_MOBILE_STAFF_SUSPENSION_OUTBOX_BOUNDARY_PASS active_device_denied=true stored_cursor_denied=true new_and_replayed_writes_denied=true clear_restores_exact_replay=true; disposable only");
 expectStatus(await invoke("/auth/logout","POST",access),204,"logout");
 expectStatus(await invoke("/auth/me","GET",access),401,"revoked signed token denied");
 expectStatus(await invoke("/auth/refresh","POST",undefined,{refreshToken:rotated.data.refreshToken}),401,"revoked refresh denied");
 const session=await admin.from("mobile_api_sessions").select("revoked_at").eq("id",initialId).eq("user_id",actor).eq("tenant_id",tenant).single();
 assert.ok(!session.error&&session.data?.revoked_at);
 const relogin=await invoke("/auth/login","POST",undefined,{...credentials,deviceLabel:"CB-A replacement device"});
 expectStatus(relogin,200,"relogin after logout");assert.notEqual(relogin.data.sessionId,initialId);
 expectStatus(await invoke("/auth/me","GET",access),401,"old token remains revoked after relogin");
 expectStatus(await invoke("/auth/logout","POST",relogin.data.accessToken),204,"replacement logout");
 const runnerTemp=process.env.RUNNER_TEMP,revision=process.env.GITHUB_SHA;
 assert.ok(runnerTemp&&resolve(runnerTemp)===runnerTemp);assert.match(revision??"",/^[a-f0-9]{40}$/);
 await writeFile(join(runnerTemp,"cba-local-mobile-suspension-evidence.json"),JSON.stringify({format:"powerhub-cba-local-mobile-suspension-v1",revision,scope:"independent disposable restore only",activeDeviceDenied:true,storedCursorDenied:true,newAndReplayedWritesDenied:true,validPasswordDeniedDuringSuspension:true,storedRowsBefore:beforeSuspension.data?.length,storedRowsAfterClear:afterClear.data?.length,exactReplayRestored:recoveredReplay.data.replayed,logoutRevokedOldCredentials:true,physicalDeviceTested:false},null,2)+"\n",{flag:"wx",mode:0o600});
 console.log("PR359_CBA_MOBILE_REAL_HTTP_REFRESH_BOOTSTRAP_READING_DELTA_LOGOUT_PASS; real password login, one committed reading, exact retry, wrong branch, duplicate device and revoked credentials denied; no Android physical device claim");
}
