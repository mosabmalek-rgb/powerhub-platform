// Native disposable staff recovery continuation. GitHub Actions opt-in only.
// Uses an existing synthetic staff session and ordinary mounted tRPC only.
import fs from "node:fs";
import path from "node:path";
import {randomBytes} from "node:crypto";
import {isDeepStrictEqual} from "node:util";
const revision=process.env.GITHUB_SHA||"",temp=process.env.RUNNER_TEMP||"";
const require=v=>{if(!v)throw Error("guard");};
const uuid=v=>typeof v==="string"&&/^[a-f0-9]{8}(-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i.test(v);
const id=v=>Number.isSafeInteger(v)&&v>0;
let invoked=false;
export async function verifyNativeStaffRecovery({ctx,staff,call}){
 const out=path.join(temp,"cba-native-local-staff-recovery-evidence.json");
 const base={revision,syntheticOnly:true,hosted:false,releaseAuthorized:false,realEmailSent:false};
 let stage="scope",observations={};
 try{
  require(!invoked);invoked=true;
  require(process.env.POWERHUB_CBA_NATIVE_STAFF_RECOVERY==="1"&&process.env.POWERHUB_CBA_NATIVE_STAFF_FIXTURE==="1"&&
   process.env.POWERHUB_CBA_NATIVE_TENANT_OWNER_FIXTURE==="1"&&process.env.POWERHUB_CBA_NATIVE_FIRST_OWNER_FIXTURE==="1"&&
   process.env.POWERHUB_CBA_NATIVE_REFERENCE_APP_PROOF==="1"&&process.env.POWERHUB_CBA_NATIVE_AUTH_LINKAGE_PROOF==="1"&&
   process.env.POWERHUB_CBA_NATIVE_REST_PROOF==="1"&&process.env.POWERHUB_CBA_REPAIRED_STORAGE_PREP==="1"&&
   !process.env.POWERHUB_CBA_NATIVE_STAFF_BROWSER&&!process.env.POWERHUB_CBA_NATIVE_PAYMENT_RECEIPT_FIXTURE&&!process.env.POWERHUB_CBA_NATIVE_MESSAGE_CONFIG&&!process.env.POWERHUB_CBA_NATIVE_MAINTENANCE_FIXTURE&&!process.env.POWERHUB_CBA_NATIVE_SUBSCRIBER_LIFECYCLE&&!process.env.POWERHUB_CBA_NATIVE_FUEL_FIXTURE&&
   process.env.GITHUB_ACTIONS==="true"&&process.env.GITHUB_REF==="refs/heads/test/cba-runtime-integration-20261207"&&
   /^[a-f0-9]{40}$/.test(revision)&&path.isAbsolute(temp)&&!process.env.VERCEL&&!process.env.VERCEL_ENV&&
   process.env.POWERHUB_BLOCK_REAL_SMS==="true");
  const {binding,api,anonKey,catalogSql,before,seed,projSql,tenantId,siteId,ownerId,ownerSubject,ownerDevice,ownerBearer}=ctx;
  const {sql}=binding;
  const {email,subject,userId,profileId,device,bearer,password,expected}=staff;
  require(typeof call==="function"&&binding.revision===revision&&binding.temp===temp&&
   binding.localProject===path.join(temp,"pr359-cba-independent-restore")&&fs.realpathSync(binding.localProject)===binding.localProject&&
   !fs.lstatSync(path.join(binding.localProject,"supabase/.temp/project-ref"),{throwIfNoEntry:false})&&
   api.protocol==="http:"&&["127.0.0.1","localhost"].includes(api.hostname)&&api.port===binding.port&&
   api.origin===process.env.SUPABASE_URL&&api.origin===process.env.VITE_SUPABASE_URL&&
   anonKey===process.env.VITE_SUPABASE_PUBLISHABLE_KEY&&anonKey!==process.env.SUPABASE_SERVICE_ROLE_KEY&&
   [tenantId,siteId,ownerId,userId,profileId].every(id)&&[subject,ownerSubject,device,ownerDevice].every(uuid)&&userId!==ownerId&&subject!==ownerSubject&&
   email==="cba-native-staff-custom@example.invalid"&&isDeepStrictEqual(expected,["recordReadings"])&&
   [bearer,password,ownerBearer].every(v=>typeof v==="string"&&v.length>=8));
  const prior=JSON.parse(fs.readFileSync(path.join(temp,"cba-native-local-staff-fixture-evidence.json"),"utf8"));
  require(prior.revision===revision&&prior.syntheticOnly===true&&prior.hosted===false&&prior.releaseAuthorized===false&&
   prior.staffCreationVerified===true&&prior.defaultRightsVerified===true&&prior.customRightsVerified===true&&prior.exactPersistedAssignments===true);
  require(isDeepStrictEqual(JSON.parse(sql(catalogSql)),before)&&isDeepStrictEqual(JSON.parse(sql(projSql)),seed));
  const identityState=()=>sql(`SELECT concat_ws('|',
    (SELECT count(*) FROM auth.users),(SELECT count(*) FROM public.users),
    (SELECT count(*) FROM public.tenants),(SELECT count(*) FROM public.sites),
    (SELECT count(*) FROM public.tenant_members WHERE user_id=${userId}),
    (SELECT count(*) FROM public.staff_profiles WHERE user_id=${userId}),
    (SELECT count(*) FROM public.staff_profiles WHERE id=${profileId} AND user_id=${userId} AND tenant_id=${tenantId} AND site_id=${siteId} AND role='accountant' AND is_active AND archived_at IS NULL),
    (SELECT count(*) FROM public.notification_messages));`);
  require(identityState()==="4|4|1|1|1|1|1|0");
  require(sql(`SELECT current_database()='postgres' AND current_user='postgres' AND session_user='postgres' AND inet_server_addr() IS NULL AND NOT pg_is_in_recovery()
   AND current_setting('cron.launch_active_jobs',true)='off' AND current_setting('cron.database_name',true)='pr359_cba_cron_idle' AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle'
   AND EXISTS(SELECT FROM public.users WHERE id=${userId} AND auth_user_id='${subject}' AND email='${email}' AND role='user' AND platform_role IS NULL AND NOT must_change_password)
   AND EXISTS(SELECT FROM public.users WHERE id=${ownerId} AND auth_user_id='${ownerSubject}' AND email='cba-native-first-tenant-owner@example.invalid' AND role='user' AND platform_role IS NULL AND NOT must_change_password)
   AND EXISTS(SELECT FROM public.tenant_members WHERE tenant_id=${tenantId} AND user_id=${ownerId} AND role='owner' AND is_active)
   AND NOT EXISTS(SELECT FROM public.staff_password_reset_intents);`)==="t");
  const me=await call("auth.me",bearer,device);
  require(me.status===200&&me.data?.id===userId&&me.data?.openId===subject&&me.data?.mustChangePassword===false);
  stage="ordinary-reset-denial";
  const denied=await call("powerhub.staff.resetPassword",bearer,device,{siteId,profileId},true);observations.deniedStatus=denied.status;
  require(denied.status===403&&denied.code==="FORBIDDEN"&&sql("SELECT count(*) FROM public.staff_password_reset_intents;")==="0");
  stage="ordinary-owner-reset";
  const reset=await call("powerhub.staff.resetPassword",ownerBearer,ownerDevice,{siteId,profileId},true);observations.resetStatus=reset.status;
  const temporary=reset.data?.temporaryPassword;
  // Observe bounded, non-sensitive committed outcomes before making any new request.
  // Never retry the reset: Auth may have advanced independently of the relational intent.
  observations.resetCode=["FORBIDDEN","CONFLICT","NOT_FOUND","PRECONDITION_FAILED","BAD_REQUEST","INTERNAL_SERVER_ERROR"].includes(reset.code)?reset.code:null;
  observations.resetSuccessShape=reset.data?.success===true&&reset.data?.userId===userId&&typeof temporary==="string"&&temporary.length>=8&&temporary!==password;
  observations.resetCustody=sql(`SELECT concat_ws('|',
    (SELECT count(*) FROM public.staff_password_reset_intents),
    (SELECT count(*) FROM public.staff_password_reset_intents WHERE status='pending'),
    (SELECT count(*) FROM public.staff_password_reset_intents WHERE status='completed'),
    (SELECT count(*) FROM public.staff_password_reset_intents WHERE status='failed'),
    (SELECT count(*) FROM public.users WHERE id=${userId} AND must_change_password),
    (SELECT count(*) FROM public.audit_logs WHERE entity_type='staff_password_reset' AND tenant_id=${tenantId} AND site_id=${siteId} AND user_id=${ownerId}));`);
  require(/^\d+\|\d+\|\d+\|\d+\|\d+\|\d+$/.test(observations.resetCustody));
  observations.lockSignatures=sql("SELECT concat_ws('|',CASE WHEN to_regprocedure('pg_catalog.pg_advisory_xact_lock(bigint,integer)') IS NOT NULL THEN 't' ELSE 'f' END,CASE WHEN to_regprocedure('pg_catalog.pg_advisory_xact_lock(integer,integer)') IS NOT NULL THEN 't' ELSE 'f' END);");
  require(typeof observations.lockSignatures==="string"&&/^[tf]\|[tf]$/.test(observations.lockSignatures));
  console.log("PR359_CBA_NATIVE_LOCAL_STAFF_RESET_OBSERVATION http="+reset.status+" code="+(observations.resetCode??"none")+" success_shape="+observations.resetSuccessShape+" custody="+observations.resetCustody+" lock_signatures="+observations.lockSignatures);
  // Only after an ordinary 500 proved zero committed relational effects,
  // run the existing begin routine alone in a rollback-only subtransaction.
  // No Auth call, reset retry, role/grant change, or error text is emitted.
  if(reset.status===500&&observations.resetCode==="INTERNAL_SERVER_ERROR"&&observations.resetCustody==="0|0|0|0|0|0"){
   stage="ordinary-owner-reset-rollback-probe";
   const witness=sql(`BEGIN;
SET LOCAL ROLE service_role;
DO $probe$
DECLARE v_state text; v_message text; v_kind text;
BEGIN
  BEGIN
    PERFORM public.powerhub_staff_reset_password_begin(${tenantId}::bigint,${siteId}::bigint,${ownerId}::bigint,${profileId}::bigint);
    RAISE EXCEPTION 'cba_begin_succeeded_rollback' USING ERRCODE='ZC001';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_state=RETURNED_SQLSTATE,v_message=MESSAGE_TEXT;
    v_kind:=CASE WHEN v_state='42883' AND position('pg_advisory_xact_lock(bigint, integer)' in v_message)>0 THEN 'missing_lock_signature'
      WHEN v_state='42702' AND position('column reference "expires_at"' in v_message)>0 THEN 'ambiguous_expires_at'
      WHEN v_state='42702' AND position('column reference "auth_user_id"' in v_message)>0 THEN 'ambiguous_auth_user_id'
      WHEN v_state='42702' AND position('column reference "target_user_id"' in v_message)>0 THEN 'ambiguous_target_user_id'
      WHEN v_state='42702' AND position('column reference "status"' in v_message)>0 THEN 'ambiguous_status'
      WHEN v_state='42702' THEN 'ambiguous_reference'
      WHEN v_state='ZC001' AND v_message='cba_begin_succeeded_rollback' THEN 'begin_returned_rollback'
      ELSE 'other' END;
    PERFORM set_config('powerhub.cba_staff_reset_probe',v_state||'|'||v_kind,true);
  END;
END;
$probe$;
SELECT current_setting('powerhub.cba_staff_reset_probe');
ROLLBACK;`);
   require(/^[A-Z0-9]{5}\|(missing_lock_signature|ambiguous_expires_at|ambiguous_auth_user_id|ambiguous_target_user_id|ambiguous_status|ambiguous_reference|begin_returned_rollback|other)$/.test(witness));
   require(sql("SELECT count(*) FROM public.staff_password_reset_intents;")==="0"&&identityState()==="4|4|1|1|1|1|1|0"&&
    sql(`SELECT count(*) FROM public.audit_logs WHERE entity_type='staff_password_reset' AND tenant_id=${tenantId} AND site_id=${siteId} AND user_id=${ownerId};`)==="0"&&
    sql(`SELECT count(*) FROM public.users WHERE id=${userId} AND must_change_password;`)==="0"&&
    isDeepStrictEqual(JSON.parse(sql(catalogSql)),before)&&isDeepStrictEqual(JSON.parse(sql(projSql)),seed));
   // Compute inert source fingerprints from the actual restored definitions.
   // Proposed text is never executed; exact replacement counts and scope are
   // reported for reviewed alias-only repair composition, not as acceptance.
   const pins=JSON.parse(sql(`WITH src AS (
     SELECT p.oid,p.proname,p.prosrc,pg_get_functiondef(p.oid) AS definition
     FROM pg_proc p
     WHERE p.oid IN (to_regprocedure('public.powerhub_staff_reset_password_begin(bigint,bigint,bigint,bigint)'),
      to_regprocedure('public.powerhub_staff_reset_password_complete(bigint,bigint,bigint,bigint,boolean)'))
    ), shapes AS (
     SELECT *, 'where tenant_id=p_tenant_id and status=''pending'' and expires_at<=now();' AS f1,
       'where tenant_id=p_tenant_id and status=''pending'' and staff_password_reset_intents.expires_at<=now();' AS r1,
       'select auth_user_id into v_auth_user_id' AS f2, 'select users.auth_user_id into v_auth_user_id' AS r2 FROM src
    ), checks AS (
     SELECT *, (length(prosrc)-length(replace(prosrc,f1,'')))/length(f1) AS n1,
       (length(prosrc)-length(replace(prosrc,f2,'')))/length(f2) AS n2 FROM shapes
    ) SELECT jsonb_build_object(
     'publicBigintIntLock',to_regprocedure('public.pg_advisory_xact_lock(bigint,integer)') IS NOT NULL,
     'routines',jsonb_agg(jsonb_build_object(
      'name',proname,'raw',encode(sha256(convert_to(prosrc,'UTF8')),'hex'),
      'definition',encode(sha256(convert_to(definition,'UTF8')),'hex'),
      'originalBigintLock',position('pg_advisory_xact_lock(p_tenant_id, hashtext(' in prosrc)>0,
      'expiresFragmentCount',n1,'authFragmentCount',n2,
      'aliasOnlyRaw',CASE WHEN proname='powerhub_staff_reset_password_begin' AND n1=1 AND n2=1
        THEN encode(sha256(convert_to(replace(replace(prosrc,f1,r1),f2,r2),'UTF8')),'hex') END,
      'aliasOnlyDefinition',CASE WHEN proname='powerhub_staff_reset_password_begin' AND n1=1 AND n2=1
        THEN encode(sha256(convert_to(replace(replace(definition,f1,r1),f2,r2),'UTF8')),'hex') END
     ) ORDER BY proname)) FROM checks;`));
   require(pins.routines.length===2&&pins.routines.every(p=>/^[a-f0-9]{64}$/.test(p.raw)&&/^[a-f0-9]{64}$/.test(p.definition)));
   observations.resetCatalogFingerprints=pins;
   console.log("PR359_CBA_NATIVE_LOCAL_STAFF_RESET_CATALOG_FINGERPRINTS "+JSON.stringify(pins));
   observations.beginRollbackWitness=witness;
   console.log("PR359_CBA_NATIVE_LOCAL_STAFF_RESET_BEGIN_ROLLBACK_WITNESS sqlstate_kind="+witness+" unchanged=true auth_call=false hosted=false");
  }
  require(reset.status===200&&observations.resetSuccessShape);
  stage="ordinary-owner-reset-audit";
  const audit=()=>sql(`SELECT concat_ws('|',(SELECT count(*) FROM public.staff_password_reset_intents),(SELECT count(*) FROM public.staff_password_reset_intents WHERE status='completed' AND target_user_id=${userId} AND target_profile_id=${profileId} AND actor_user_id=${ownerId} AND tenant_id=${tenantId} AND site_id=${siteId} AND auth_user_id='${subject}'),(SELECT count(*) FROM public.audit_logs WHERE entity_type='staff_password_reset' AND tenant_id=${tenantId} AND site_id=${siteId} AND user_id=${ownerId} AND action='request'),(SELECT count(*) FROM public.audit_logs WHERE entity_type='staff_password_reset' AND tenant_id=${tenantId} AND site_id=${siteId} AND user_id=${ownerId} AND action='complete'));`);
  require(audit()==="1|1|1|1"&&identityState()==="4|4|1|1|1|1|1|0");
  const signIn=secret=>fetch(new URL("/auth/v1/token?grant_type=password",api.origin),{method:"POST",redirect:"error",signal:AbortSignal.timeout(10000),headers:{apikey:anonKey,"content-type":"application/json"},body:JSON.stringify({email,password:secret})});
  stage="reset-login-gate";
  const old=await signIn(password);observations.oldDenied=old.status;require(old.status===400);await old.body?.cancel();
  const first=await signIn(temporary);observations.temporaryStatus=first.status;require(first.status===200);
  const session=await first.json();require(session.user?.id===subject&&typeof session.access_token==="string");
  const pending=await call("auth.me",session.access_token,device);
  require(pending.status===200&&pending.data?.id===userId&&pending.data?.openId===subject&&pending.data?.mustChangePassword===true);
  const gated=await call("powerhub.sites.list",session.access_token,device);
  require(gated.status!==200&&gated.code==="PRECONDITION_FAILED");
  stage="ordinary-new-password";
  const replacement=randomBytes(36).toString("base64url");
  const changed=await call("auth.updatePassword",session.access_token,device,{password:replacement},true);observations.changeStatus=changed.status;
  require(changed.status===200&&isDeepStrictEqual(changed.data,{success:true}));
  const stale=await signIn(temporary);observations.tempDenied=stale.status;require(stale.status===400);await stale.body?.cancel();
  const newLogin=await signIn(replacement);observations.newStatus=newLogin.status;require(newLogin.status===200);
  const next=await newLogin.json();require(next.user?.id===subject&&typeof next.access_token==="string");
  stage="recovered-assignment";
  const ready=await call("auth.me",next.access_token,device);require(ready.status===200&&ready.data?.id===userId&&ready.data?.openId===subject&&ready.data?.role==="user"&&ready.data?.mustChangePassword===false);
  const sites=await call("powerhub.sites.list",next.access_token,device);require(sites.status===200&&sites.data?.length===1&&sites.data[0]?.id===siteId&&sites.data[0]?.tenantId===tenantId);
  const access=await call("powerhub.staff.myAccess",next.access_token,device,{siteId});require(access.status===200&&access.data?.role==="accountant"&&access.data?.tenantId===tenantId&&access.data?.usesPermissionOverride===true&&isDeepStrictEqual(access.data.permissions,expected));
  require(audit()==="1|1|1|1"&&identityState()==="4|4|1|1|1|1|1|0"&&isDeepStrictEqual(JSON.parse(sql(catalogSql)),before)&&isDeepStrictEqual(JSON.parse(sql(projSql)),seed));
  fs.writeFileSync(out,JSON.stringify({...base,passed:true,oneResetIntent:true,auditCompleted:true,ordinaryPasswordGate:true,assignedRightsUnchanged:true,observations})+"\n",{flag:"wx",mode:0o600});
  console.log("PR359_CBA_NATIVE_LOCAL_STAFF_RECOVERY_PASS synthetic_only=true authorized_owner_reset=true staff_denied=true audit_completed=true password_handoff=true rights_unchanged=true hosted=false release_authorized=false");
 }catch{
  if(temp&&path.isAbsolute(temp)&&!fs.existsSync(out))fs.writeFileSync(out,JSON.stringify({...base,passed:false,stage,observations})+"\n",{flag:"wx",mode:0o600});
  console.log("PR359_CBA_NATIVE_LOCAL_STAFF_RECOVERY_PENDING stage="+stage+" hosted=false release_authorized=false");process.exitCode=1;
 }
}
