// Real Express mobile endpoints and real PostgREST on the restored clone.
// Password authentication uses real GoTrue on the unlinked provider stack;
// application RPC and durable sessions/reading writes use its restored clone.
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { readFile, writeFile } from "node:fs/promises";
import { join, resolve } from "node:path";
import { supabaseAdmin } from "../server/supabase-admin";

import { ANDROID_HEAD, ANDROID_SOURCE_BLOB, androidResponseChecker } from "./pr359-canonical/check-android-routes.mjs";

type StaffSuspensionAction=(profileId:number,window:{startsAt:string;endsAt:string}|null)=>Promise<void>;

export async function proveMobileHttp(origin:string,tenant:number,site:number,otherSite:number,setStaffSuspension:StaffSuspensionAction){
 assert.equal(process.env.GITHUB_ACTIONS,"true");
 assert.equal(process.env.GITHUB_REF,"refs/heads/test/cba-runtime-integration-20261207");
 assert.equal(new URL(origin).hostname,"127.0.0.1");
 assert.equal(new URL(process.env.SUPABASE_URL??"").hostname,"127.0.0.1");
 const checkAndroid=androidResponseChecker(
  await readFile("scripts/pr359-canonical/fixtures/android-field-reading-api.kt","utf8"),ANDROID_SOURCE_BLOB);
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
 checkAndroid("MobileSessionResponse",login.data);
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
 checkAndroid("MobileSessionResponse",rotated.data);
 const access=rotated.data.accessToken;
 assert.equal(typeof access,"string");assert.equal(typeof rotated.data.refreshToken,"string");
 assert.notEqual(rotated.data.refreshToken,refreshToken);
 assert.equal(rotated.data.user.id,actor);assert.equal(rotated.data.user.tenantId,tenant);
 assert.deepEqual(rotated.data.user.branchIds,[site]);
 expectStatus(await invoke("/auth/refresh","POST",undefined,{refreshToken}),401,"old refresh denied");
 expectStatus(await invoke("/auth/me","GET"),401,"missing access");
 expectStatus(await invoke("/auth/me","GET",access+"x"),401,"tampered access");
 const profileResponse=await invoke("/auth/me","GET",access);
 expectStatus(profileResponse,200,"signed access accepted");
 checkAndroid("MobileMeResponse",profileResponse.data);
 const cycleResponse=await invoke("/reading-cycle?branchId="+site,"GET",access);
 expectStatus(cycleResponse,200,"Android reading cycle inputs");
 checkAndroid("MobileReadingCycleResponse",cycleResponse.data);
 const branchPath="/subscribers/delta?branchId="+site;
 expectStatus(await invoke("/subscribers/delta?branchId="+otherSite+"&bootstrap=true","GET",access),403,"foreign branch denied");
 const noCursor=await invoke(branchPath,"GET",access);expectStatus(noCursor,409,"bootstrap required");
 let next="",hasMore=true,found=false;
 for(let page=0;hasMore&&page<20;page++){
  const result=await invoke(branchPath+(next?"&cursor="+encodeURIComponent(next):"&bootstrap=true")+"&limit=2","GET",access);
  expectStatus(result,200,"bootstrap page");
  checkAndroid("MobileSubscriberDeltaResponse",result.data);
  assert.equal(result.data.tenantId,tenant);assert.equal(result.data.userId,actor);assert.equal(result.data.branchId,site);
  assert.ok(result.data.upserts.every((x:any)=>x.branchId===site));
  found||=result.data.upserts.some((x:any)=>x.id===subscriber);
  assert.equal(typeof result.data.nextCursor,"string");
  next=result.data.nextCursor;hasMore=result.data.hasMore;
 }
 assert.equal(hasMore,false);assert.ok(found,"fixture subscriber missing from bootstrap");
 expectStatus(await invoke(branchPath+"&cursor="+encodeURIComponent(next+"x"),"GET",access),400,"tampered cursor");
 const input={clientOperationId:randomUUID(),branchId:site,subscriberId:subscriber,readingValue:"25.50",readingAt:new Date().toISOString(),captureMethod:"manual",isReadingReset:false,fieldVerified:false};
 const concurrent=await Promise.all([invoke("/readings","POST",access,input),invoke("/readings","POST",access,input)]);
 assert.deepEqual(concurrent.map(r=>r.status).sort((a,b)=>a-b),[200,201],"two exact concurrent requests");
 const first=concurrent.find(r=>r.status===201)!;
 const replay=concurrent.find(r=>r.status===200)!;
 for(const r of concurrent)checkAndroid("MobileReadingResponse",r.data);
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
  checkAndroid("MobileSubscriberDeltaResponse",delta.data);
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
 const outboxSub=await admin.from("subscribers").select("id").eq("tenant_id",tenant).eq("site_id",site).eq("phone","0000000992").single();
 assert.ok(!outboxSub.error&&outboxSub.data,"disposable outbox subscriber missing");
 const outboxSubscriber=Number(outboxSub.data.id);
 assert.ok(Number.isSafeInteger(outboxSubscriber)&&outboxSubscriber>0&&outboxSubscriber!==subscriber);
 const queued={...input,subscriberId:outboxSubscriber,clientOperationId:randomUUID(),readingValue:"26.00"};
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
 // Clearance must not revive the pre-suspension scope cursor. Re-bootstrap
 // this same active device before sending previously queued work.
 const staleAfterClear=await invoke(branchPath+"&cursor="+encodeURIComponent(next),"GET",access);
 expectStatus(staleAfterClear,409,"prior delta scope remains invalid after clearance");
 assert.deepEqual([staleAfterClear.data.error.code,staleAfterClear.data.requiresBootstrap],["CURSOR_SCOPE_CHANGED",true]);
 let fresh="",rebootstrapMore=true,foundOutboxSubscriber=false;
 for(let page=0;rebootstrapMore&&page<20;page++){
  const response=await invoke(branchPath+(fresh?"&cursor="+encodeURIComponent(fresh):"&bootstrap=true")+"&limit=2","GET",access);
  expectStatus(response,200,"rebootstrap after staff clearance");
  assert.deepEqual([response.data.tenantId,response.data.userId,response.data.branchId],[tenant,actor,site]);
  assert.ok(response.data.upserts.every((x:any)=>x.branchId===site));
  const outboxProjection=response.data.upserts.find((x:any)=>x.id===outboxSubscriber);
  if(outboxProjection){assert.equal(outboxProjection.currentCycleReading,null);foundOutboxSubscriber=true;}
  assert.equal(typeof response.data.nextCursor,"string");
  fresh=response.data.nextCursor;rebootstrapMore=response.data.hasMore;
 }
 assert.equal(rebootstrapMore,false);assert.ok(foundOutboxSubscriber);
 const resumed=await Promise.all([invoke("/readings","POST",access,queued),invoke("/readings","POST",access,queued)]);
 assert.deepEqual(resumed.map(r=>r.status).sort((a,b)=>a-b),[200,201],"resumed outbox converges to one committed reading");
 const committed=resumed.find(r=>r.status===201)!;
 const retry=resumed.find(r=>r.status===200)!;
 assert.deepEqual([committed.data.replayed,retry.data.replayed,retry.data.id],[false,true,committed.data.id]);
 const persisted=await admin.from("meter_readings").select("id,subscriber_id,entered_by_user_id,reading_value,status")
  .eq("tenant_id",tenant).eq("client_operation_id",queued.clientOperationId);
 assert.ok(!persisted.error);assert.equal(persisted.data?.length,1);
 const row=persisted.data![0];
 assert.deepEqual([Number(row.id),Number(row.subscriber_id),Number(row.entered_by_user_id),Number(row.reading_value),row.status],
  [committed.data.id,outboxSubscriber,actor,26,"pending_review"]);
 let projected=false,deltaMore=true;
 for(let page=0;deltaMore&&page<20;page++){
  const delta=await invoke(branchPath+"&cursor="+encodeURIComponent(fresh)+"&limit=2","GET",access);
  expectStatus(delta,200,"delta projects resumed outbox commit");
  checkAndroid("MobileSubscriberDeltaResponse",delta.data);
  assert.equal(delta.data.mode,"delta");
  assert.ok(delta.data.upserts.every((x:any)=>x.branchId===site));
  projected||=delta.data.upserts.some((x:any)=>x.id===outboxSubscriber&&x.currentCycleReading?.readingId===committed.data.id);
  fresh=delta.data.nextCursor;deltaMore=delta.data.hasMore;
 }
 assert.equal(deltaMore,false);assert.ok(projected);
 console.log("PR359_CBA_MOBILE_OUTBOX_RECOVERY_AFTER_CLEAR_PASS stale_cursor_rejected=true bootstrap_rebound=true new_commits=1 exact_replays=1 delta_projected=true; disposable only");
 expectStatus(await invoke("/auth/logout","POST",access),204,"logout");
 expectStatus(await invoke("/auth/me","GET",access),401,"revoked signed token denied");
 expectStatus(await invoke("/auth/refresh","POST",undefined,{refreshToken:rotated.data.refreshToken}),401,"revoked refresh denied");
 const session=await admin.from("mobile_api_sessions").select("revoked_at").eq("id",initialId).eq("user_id",actor).eq("tenant_id",tenant).single();
 assert.ok(!session.error&&session.data?.revoked_at);
 const relogin=await invoke("/auth/login","POST",undefined,{...credentials,deviceLabel:"CB-A replacement device"});
 expectStatus(relogin,200,"relogin after logout");assert.notEqual(relogin.data.sessionId,initialId);
 expectStatus(await invoke("/auth/me","GET",access),401,"old token remains revoked after relogin");
 // Cover both live ordering outcomes of the replacement for the archived
 // touch RPC. Age only this disposable session; no app or server clock stubs.
 const prior=Number(relogin.data.sessionId);
 assert.ok(Number.isSafeInteger(prior)&&prior>0);
 const reloginAccess=relogin.data.accessToken as string;
 const ageSession=async()=>{
  const lastUsedAt=new Date(Date.now()-20*60_000).toISOString();
  const {data,error}=await admin.from("mobile_api_sessions").update({last_used_at:lastUsedAt})
   .eq("id",prior).eq("user_id",actor).eq("tenant_id",tenant).is("revoked_at",null)
   .select("id,last_used_at").single();
  assert.ok(!error&&data&&Number(data.id)===prior,"age only the active disposable session");
  assert.equal(Date.parse(data.last_used_at),Date.parse(lastUsedAt));
  return lastUsedAt;
 };
 const currentSession=()=>admin.from("mobile_api_sessions").select("last_used_at,revoked_at")
  .eq("id",prior).eq("user_id",actor).eq("tenant_id",tenant).single();
 const touchFirstLastUsed=await ageSession();
 expectStatus(await invoke("/auth/me","GET",reloginAccess),200,"active-device authentication refreshes activity");
 const touchFirst=await currentSession();
 assert.ok(!touchFirst.error&&touchFirst.data?.revoked_at===null&&
  Date.parse(touchFirst.data.last_used_at)>Date.parse(touchFirstLastUsed),"production HTTP touch refreshed the exact session");
 const refused=await invoke("/auth/login","POST",undefined,{...credentials,deviceLabel:"CB-A recently touched competitor"});
 expectStatus(refused,409,"fresh touch prevents replacement");
 assert.equal(refused.data.error.code,"MOBILE_SESSION_ALREADY_ACTIVE");

 const recoveryFirstLastUsed=await ageSession();
 const competitors=await Promise.all(["A","B"].map(label=>
  invoke("/auth/login","POST",undefined,{...credentials,deviceLabel:"CB-A stale recovery "+label})));
 assert.deepEqual(competitors.map(r=>r.status).sort((a,b)=>a-b),[200,409],"one concurrent replacement wins");
 const winner=competitors.find(r=>r.status===200)!;
 const loser=competitors.find(r=>r.status===409)!;
 assert.equal(loser.data.error.code,"MOBILE_SESSION_ALREADY_ACTIVE");
 const winnerId=Number(winner.data.sessionId);
 assert.ok(Number.isSafeInteger(winnerId)&&winnerId>0&&winnerId!==prior);
 expectStatus(await invoke("/auth/me","GET",reloginAccess),401,"revoked device cannot refresh activity");
 expectStatus(await invoke("/auth/refresh","POST",undefined,{refreshToken:relogin.data.refreshToken}),401,"revoked device cannot rotate credentials");
 const recoveryFirst=await currentSession();
 assert.ok(!recoveryFirst.error&&recoveryFirst.data?.revoked_at,"stale device is durably revoked");
 assert.equal(Date.parse(recoveryFirst.data.last_used_at),Date.parse(recoveryFirstLastUsed),"denied old credential rewrote activity");
 const {data:activeRows,error:activeError}=await admin.from("mobile_api_sessions").select("id,tenant_id")
  .eq("user_id",actor).is("revoked_at",null).gt("expires_at",new Date().toISOString());
 assert.ok(!activeError);
 assert.deepEqual(activeRows?.map(row=>[Number(row.id),Number(row.tenant_id)]),[[winnerId,tenant]]);
 expectStatus(await invoke("/auth/me","GET",winner.data.accessToken),200,"winning device remains usable");
 expectStatus(await invoke("/auth/logout","POST",winner.data.accessToken),204,"replacement logout");
 // Race the actual HTTP touch and recovery paths, not just two recoveries.
 // Either serialization is valid, but both devices must never be admitted.
 const racePrior=await invoke("/auth/login","POST",undefined,{...credentials,deviceLabel:"CB-A race incumbent"});
 expectStatus(racePrior,200,"prepare contender race");
 const racePriorId=Number(racePrior.data.sessionId);
 assert.ok(Number.isSafeInteger(racePriorId)&&racePriorId>0&&racePriorId!==winnerId);
 const staleAt=new Date(Date.now()-20*60_000).toISOString();
 const raceRow=()=>admin.from("mobile_api_sessions").select("id,last_used_at,revoked_at")
  .eq("id",racePriorId).eq("user_id",actor).eq("tenant_id",tenant);
 const aged=await admin.from("mobile_api_sessions").update({last_used_at:staleAt})
  .eq("id",racePriorId).eq("user_id",actor).eq("tenant_id",tenant).is("revoked_at",null).select("id,last_used_at").single();
 assert.ok(!aged.error&&Number(aged.data?.id)===racePriorId&&Date.parse(aged.data.last_used_at)===Date.parse(staleAt));
 const [racedTouch,racedRecovery]=await Promise.all([
  invoke("/auth/me","GET",racePrior.data.accessToken),
  invoke("/auth/login","POST",undefined,{...credentials,deviceLabel:"CB-A race challenger"}),
 ]);
 const observed=await raceRow().single();
 assert.ok(!observed.error&&observed.data);
 let raceWinner=racePrior;
 if(racedTouch.status===200){
  expectStatus(racedRecovery,409,"concurrent stale recovery must lose to successful touch");
  assert.equal(racedRecovery.data.error.code,"MOBILE_SESSION_ALREADY_ACTIVE");
  assert.equal(observed.data.revoked_at,null);
  assert.ok(Date.parse(observed.data.last_used_at)>Date.parse(staleAt));
 }else{
  expectStatus(racedTouch,401,"old device must lose to concurrent recovery");
  expectStatus(racedRecovery,200,"concurrent recovery is the sole winner");
  assert.ok(observed.data.revoked_at);
  assert.equal(Date.parse(observed.data.last_used_at),Date.parse(staleAt));
  assert.notEqual(Number(racedRecovery.data.sessionId),racePriorId);
  raceWinner=racedRecovery;
 }
 const remaining=await admin.from("mobile_api_sessions").select("id,tenant_id")
  .eq("user_id",actor).is("revoked_at",null).gt("expires_at",new Date().toISOString());
 assert.ok(!remaining.error);
 assert.deepEqual(remaining.data?.map(row=>[Number(row.id),Number(row.tenant_id)]),[[Number(raceWinner.data.sessionId),tenant]]);
 expectStatus(await invoke("/auth/me","GET",raceWinner.data.accessToken),200,"sole retained device remains usable");
 expectStatus(await invoke("/auth/logout","POST",raceWinner.data.accessToken),204,"clean up contender race");
 console.log("PR359_CBA_MOBILE_CONCURRENT_TOUCH_VS_RECOVERY_PASS single_admission=true single_persisted_device=true historical_retirement_authorized=false");
 const sessionReplacement={concurrentHttpTouchVsRecoverySingleDevice:true,touchBeforeRecoveryKeptCurrent:true,concurrentRecoveryWinners:1,concurrentRecoveryRefusals:1,
  recoveryBeforeTouchDeniedOldDevice:true,revokedActivityUnchanged:true,revokedRefreshDenied:true,winningDeviceUsable:true};
 console.log("PR359_CBA_MOBILE_SESSION_TOUCH_REPLACEMENT_PASS touch_first_keeps_device=true concurrent_recovery_one_winner=true recovery_first_denies_touch_and_refresh=true historical_retirement_authorized=false");
 const runnerTemp=process.env.RUNNER_TEMP,revision=process.env.GITHUB_SHA;
 assert.ok(runnerTemp&&resolve(runnerTemp)===runnerTemp);assert.match(revision??"",/^[a-f0-9]{40}$/);
 await writeFile(join(runnerTemp,"cba-local-mobile-suspension-evidence.json"),JSON.stringify({format:"powerhub-cba-local-mobile-suspension-v4",revision,scope:"independent disposable restore only",activeDeviceDenied:true,storedCursorDenied:true,newAndReplayedWritesDenied:true,validPasswordDeniedDuringSuspension:true,storedRowsBefore:beforeSuspension.data?.length,storedRowsAfterClear:afterClear.data?.length,exactReplayRestored:recoveredReplay.data.replayed,staleCursorRejectedAfterClear:true,rebootstrapRestored:true,resumedOutboxCommits:persisted.data?.length,resumedOutboxExactReplays:resumed.filter(r=>r.data?.replayed===true).length,resumedReadingDeltaProjected:projected,logoutRevokedOldCredentials:true,sessionReplacement,pinnedAndroidResponse:{head:ANDROID_HEAD,blob:ANDROID_SOURCE_BLOB,operations:["login","refresh","profile","reading-cycle","bootstrap","delta","reading"]},physicalDeviceTested:false},null,2)+"\n",{flag:"wx",mode:0o600});
 console.log("PR359_CBA_PINNED_ANDROID_JSON_RESPONSE_PASS source_head="+ANDROID_HEAD+" source_blob="+ANDROID_SOURCE_BLOB+
  " login_refresh_profile_cycle_bootstrap_delta_reading=true physical_device_tested=false hosted=false");
 console.log("PR359_CBA_MOBILE_REAL_HTTP_REFRESH_BOOTSTRAP_READING_DELTA_LOGOUT_PASS; real password login, committed readings, exact retry, wrong branch, duplicate device and revoked credentials denied; no Android physical device claim");
}
