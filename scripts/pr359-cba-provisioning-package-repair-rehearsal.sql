-- Independently restored disposable database only. Caller owns the rollback
-- transaction. This is not a migration or an authorized hosted installer.
DO $provisioning_package_repair$
DECLARE
 fn record;
 target record;
 n integer:=0;
 changed integer:=0;
 current_body text;
 before_body text;
 after_body text;
 old_fragment constant text:=$old$insert into public.tenants(name,slug,status)
 values(p_tenant_name,p_slug,case when p_subscription_status='cancelled' then 'suspended' else 'active' end)$old$;
 new_fragment constant text:=$new$insert into public.tenants(name,slug,status,package_code)
 values(p_tenant_name,p_slug,case when p_subscription_status='cancelled' then 'suspended' else 'active' end,v_package_code)$new$;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
    OR session_user<>'postgres' OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
    OR pg_is_in_recovery() OR EXISTS(SELECT FROM public.tenants)
    OR EXISTS(SELECT FROM public.tenant_subscriptions)
 THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_REPAIR_DISPOSABLE_EMPTY_ONLY'; END IF;
 -- A working tenant trigger alone is not a package contract. The
 -- independently restored subscription column is nullable by design;
 -- its exact enabled trigger is therefore also required.
 FOR target IN SELECT * FROM (VALUES
   ('public.tenants'::regclass,'trg_powerhub_validate_tenant_package',true),
   ('public.tenant_subscriptions'::regclass,'trg_powerhub_validate_subscription_package',false)
 ) AS expected(relation_oid,trigger_name,not_null) LOOP
  IF NOT EXISTS(SELECT FROM pg_attribute a
    JOIN pg_trigger t ON t.tgrelid=a.attrelid
    WHERE a.attrelid=target.relation_oid AND a.attname='package_code'
      AND a.atttypid='text'::regtype AND a.attnotnull=target.not_null AND NOT a.attisdropped
      AND t.tgname=target.trigger_name AND t.tgfoid=to_regprocedure('public.powerhub_validate_tenant_package()')
      AND t.tgenabled='O' AND t.tgtype=23 AND t.tgattr[0]=a.attnum AND cardinality(t.tgattr::smallint[])=1
      AND t.tgqual IS NULL AND t.tgnargs=0 AND NOT t.tgisinternal)
  THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_REPAIR_TARGET_CONTRACT_DRIFT: %',target.trigger_name; END IF;
 END LOOP;
 FOR fn IN SELECT p.* FROM pg_proc p JOIN pg_namespace ns ON ns.oid=p.pronamespace
   WHERE ns.nspname='public' AND p.proname='powerhub_admin_complete_generator_owner_provisioning' ORDER BY p.oid
 LOOP
  n:=n+1;
  CASE fn.pronargs
  WHEN 20 THEN
   before_body:='f322b06a33c39361810522145735fa4347aa2c41c675b479507daece30365c4e';
   after_body:='5e5ca0485fc6ba812c3b836a86152f36e2a3c9a99afa2107ae2ac87f2ed5a117';
  WHEN 21 THEN
   before_body:='521975a67f051c088bdc4633619274fbcce1d44f3040e8ee0682d3e8d545f812';
   after_body:='bd30e4baede462f45c190671b85353d1428fe4511b7de1e0c3cf34ef53504f36';
  ELSE RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PROVISIONING_SIGNATURE_SET_DRIFT';
  END CASE;
  current_body:=encode(sha256(convert_to(fn.prosrc,'UTF8')),'hex');
  IF current_body NOT IN (before_body,after_body)
    OR pg_get_userbyid(fn.proowner)<>'postgres' OR NOT fn.prosecdef
    OR NOT has_function_privilege('service_role',fn.oid,'EXECUTE')
    OR has_function_privilege('anon',fn.oid,'EXECUTE')
    OR has_function_privilege('authenticated',fn.oid,'EXECUTE')
  THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PROVISIONING_UNREVIEWED_ROUTINE'; END IF;
  IF current_body=after_body THEN CONTINUE; END IF;
  IF length(fn.prosrc)-length(replace(fn.prosrc,old_fragment,''))<>length(old_fragment)
  THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PROVISIONING_UNREVIEWED_ROUTINE'; END IF;
  changed:=changed+1;
  EXECUTE replace(pg_get_functiondef(fn.oid),old_fragment,new_fragment);
  IF NOT EXISTS(SELECT FROM pg_proc p WHERE p.oid=fn.oid AND p.proowner=fn.proowner
     AND p.proacl IS NOT DISTINCT FROM fn.proacl AND p.proconfig IS NOT DISTINCT FROM fn.proconfig
     AND p.proargtypes=fn.proargtypes AND p.prorettype=fn.prorettype AND p.prosecdef
     AND p.prosrc=replace(fn.prosrc,old_fragment,new_fragment)
     AND encode(sha256(convert_to(p.prosrc,'UTF8')),'hex')=after_body)
  THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PROVISIONING_ROUTINE_DRIFT'; END IF;
 END LOOP;
 IF n<>2 THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_PROVISIONING_SIGNATURE_SET_DRIFT'; END IF;
 IF changed NOT IN (0,2) THEN RAISE EXCEPTION 'CB_A_FIRST_COMPANY_REPAIR_PARTIAL_STATE'; END IF;
 RAISE NOTICE 'PR359_CBA_PROVISIONING_REPAIR_REHEARSAL; patched=%; already_repaired=%; hosted_install_authorized=false',changed,n-changed;
END $provisioning_package_repair$;
