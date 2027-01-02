-- Exact candidate applied only to the unlinked runtime clone. Serializes
-- aggregate provider-balance attribution until a started attempt is resolved.
DO $unresolved_claim$
DECLARE
 fn constant oid:='public.powerhub_claim_sms_notification(bigint,bigint)'::regprocedure::oid;
 body text; ddl text; target text; expected text; metadata jsonb;
 anchor constant text:=$a$  if v_account.sms_dispatch_lease_until is not null
     and v_account.sms_dispatch_lease_until > now() then
    return;
  end if;
$a$;
 guard constant text:=$g$
  if current_setting('transaction_isolation') is distinct from 'read committed' then
    raise exception 'TWEETSMS_CUSTODY_READ_COMMITTED_REQUIRED' using errcode='25001';
  end if;

  if exists (
    select 1 from public.notification_messages m
    where m.tenant_id=v_message.tenant_id and m.id<>v_message.id
      and m.channel='sms' and m.status in ('processing','needs_review')
      and m.provider_request_started_at is not null
  ) then
    raise exception 'SMS_ACCOUNT_UNRESOLVED_PROVIDER_CUSTODY' using errcode='P0001';
  end if;
$g$;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres' OR session_user<>'postgres'
 OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 THEN RAISE EXCEPTION 'CB_A_SMS_UNRESOLVED_CLAIM_DISPOSABLE_ONLY'; END IF;
 SELECT p.prosrc,pg_get_functiondef(p.oid),to_jsonb(p)-'prosrc' INTO STRICT body,ddl,metadata
 FROM pg_proc p WHERE p.oid=fn AND NOT p.prosecdef AND p.proowner='postgres'::regrole;
 IF encode(sha256(convert_to(body,'UTF8')),'hex')<>'a6e10ab983746f8d097d4f23d55e9d0e409e9039a3e68ec01f167f9516f14935'
 OR cardinality(string_to_array(body,anchor))<>2 OR strpos(body,'where account.tenant_id = v_message.tenant_id' || E'\n  for update;')=0
 OR NOT has_function_privilege('service_role',fn,'EXECUTE')
 OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_SMS_UNRESOLVED_CLAIM_SOURCE_DRIFT'; END IF;
 target:=replace(body,anchor,anchor||guard);
 IF encode(sha256(convert_to(target,'UTF8')),'hex')<>'9d8608c733f1a9d1d251ae7faf5f998aca26624d42b228a9fe6644382b5825c5'
 OR cardinality(string_to_array(ddl,body))<>2
 THEN RAISE EXCEPTION 'CB_A_SMS_UNRESOLVED_CLAIM_TARGET_DRIFT'; END IF;
 expected:=replace(ddl,body,target); EXECUTE expected;
 IF NOT EXISTS(SELECT FROM pg_proc p WHERE p.oid=fn AND p.prosrc=target AND (to_jsonb(p)-'prosrc')=metadata)
 OR pg_get_functiondef(fn) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_SMS_UNRESOLVED_CLAIM_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_SMS_UNRESOLVED_CLAIM_CANDIDATE_APPLIED exact_source=true metadata_unchanged=true disposable_only=true';
END $unresolved_claim$;
