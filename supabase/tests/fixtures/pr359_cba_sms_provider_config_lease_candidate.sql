-- Disposable candidate only; do not install against managed targets.
-- Both platform-admin account mutation RPCs already hold the tenant-account
-- row lock. Keep that lock and freeze configuration while a dispatch lease
-- is active, so an admitted worker cannot send with a superseded identity.
DO $lease_patch$
DECLARE
 fn oid;
 body text;
 definition text;
 expected text;
 before_meta jsonb;
 pin text;
 anchor text;
 guard constant text := $guard$  if v_account.sms_dispatch_lease_until > now() then
    raise exception 'TWEETSMS_DISPATCH_LEASE_ACTIVE' using errcode = 'P0001';
  end if;
$guard$;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_SMS_CONFIGURATION_LEASE_DISPOSABLE_ONLY'; END IF;
 FOR fn,pin,anchor IN
  SELECT 'public.powerhub_save_tenant_tweetsms_account(bigint,bigint,text,text,text,text,integer,boolean)'::regprocedure::oid,
   'e78cfe644bc00d8bb85f2b09ff9765da1bb6a4be9b4d84329e13b25bdcf98747',
   $a$  v_exists := found;
  if v_exists then
$a$
  UNION ALL
  SELECT 'public.powerhub_record_tenant_tweetsms_test(bigint,bigint,timestamptz,boolean,integer,text)'::regprocedure::oid,
   '88b9c2292fa66bd7e996ad19bd4138f7c0ec0537dba68996a67cbc4e9bd25bf1',
   $a$  if not found then raise exception 'TWEETSMS_ACCOUNT_NOT_FOUND' using errcode = 'P0001'; end if;
$a$
 LOOP
  SELECT p.prosrc,pg_get_functiondef(p.oid),to_jsonb(p)-'prosrc'
   INTO STRICT body,definition,before_meta FROM pg_proc p
   WHERE p.oid=fn AND NOT p.prosecdef AND p.proowner='postgres'::regrole;
  IF encode(sha256(convert_to(body,'UTF8')),'hex')<>pin
     OR cardinality(string_to_array(body,anchor))<>2
     OR strpos(body,'for update;')=0 OR strpos(body,'for update;')>=strpos(body,anchor)
     OR NOT has_function_privilege('service_role',fn,'EXECUTE')
     OR has_function_privilege('anon',fn,'EXECUTE')
     OR has_function_privilege('authenticated',fn,'EXECUTE')
  THEN RAISE EXCEPTION 'CB_A_SMS_CONFIGURATION_LEASE_SOURCE_OR_ACCESS_DRIFT: %',fn::regprocedure; END IF;
  expected:=replace(definition,anchor,anchor||guard);
  EXECUTE expected;
  IF NOT EXISTS(SELECT 1 FROM pg_proc p WHERE p.oid=fn AND
    p.prosrc=replace(body,anchor,anchor||guard) AND (to_jsonb(p)-'prosrc')=before_meta)
   OR pg_get_functiondef(fn) IS DISTINCT FROM expected
  THEN RAISE EXCEPTION 'CB_A_SMS_CONFIGURATION_LEASE_METADATA_DRIFT'; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_SMS_PROVIDER_CONFIG_LEASE_CANDIDATE_APPLIED exact_source=true metadata_unchanged=true disposable_only=true';
END $lease_patch$;
