-- Preserve the previously verified contract boundary when changing OUT parameters.
-- Fresh replay repair: no CASCADE and no privilege expansion.
CREATE TEMP TABLE cba_repair_20260912132000 ON COMMIT DROP AS
SELECT p.proowner,p.prosecdef,p.proconfig,p.proacl,pg_get_function_result(p.oid) AS result_type,array_to_string(p.proargnames,',') AS argnames
FROM pg_proc p WHERE p.oid=to_regprocedure('public.powerhub_admin_set_platform_account_status(bigint,bigint,text)');
DO $verify$
BEGIN
 IF (SELECT count(*) FROM cba_repair_20260912132000)<>1 OR NOT EXISTS(
 SELECT 1 FROM cba_repair_20260912132000 WHERE result_type='void' AND argnames='p_actor_user_id,p_target_user_id,p_account_status'
 AND prosecdef AND proowner=(SELECT oid FROM pg_roles WHERE rolname=current_user)
 AND has_function_privilege('service_role','public.powerhub_admin_set_platform_account_status(bigint,bigint,text)','EXECUTE')
 AND NOT has_function_privilege('anon','public.powerhub_admin_set_platform_account_status(bigint,bigint,text)','EXECUTE')
 AND NOT has_function_privilege('authenticated','public.powerhub_admin_set_platform_account_status(bigint,bigint,text)','EXECUTE')
 AND NOT EXISTS(SELECT 1 FROM aclexplode(proacl) a WHERE a.grantee=0))
 THEN RAISE EXCEPTION 'CB_A_REPAIRED_SOURCE_CONTRACT_MISMATCH'; END IF;
END $verify$;
DROP FUNCTION public.powerhub_admin_set_platform_account_status(bigint,bigint,text) RESTRICT;

create or replace function public.powerhub_admin_set_platform_account_status(
  p_actor_user_id bigint,
  p_user_id bigint,
  p_account_status text
)
returns table(success boolean, account_status text)
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_actor public.users%rowtype;
  v_target public.users%rowtype;
begin
  if p_account_status not in ('active', 'locked', 'disabled') then
    raise exception 'INVALID_ACCOUNT_STATUS';
  end if;

  select *
    into v_actor
    from public.users
   where id = p_actor_user_id
     and role = 'admin'
     and platform_role = 'platform_owner'
     and account_status = 'active'
   for update;

  if not found then
    raise exception 'FORBIDDEN';
  end if;

  if p_user_id = p_actor_user_id then
    raise exception 'SELF_STATUS_CHANGE';
  end if;

  select *
    into v_target
    from public.users
   where id = p_user_id
     and role = 'admin'
   for update;

  if not found then
    raise exception 'ACCOUNT_NOT_FOUND';
  end if;

  if v_target.platform_role = 'platform_owner' then
    raise exception 'PLATFORM_OWNER_PROTECTED';
  end if;

  update public.users
     set account_status = p_account_status,
         updated_at = now()
   where id = v_target.id;

  insert into public.platform_security_events(
    event_type,
    severity,
    status,
    title,
    metadata,
    related_user_id,
    created_by_user_id,
    created_at,
    updated_at
  )
  values (
    'security_change',
    'info',
    'success',
    'تغيير حالة حساب منصة',
    jsonb_build_object(
      'before', v_target.account_status,
      'after', p_account_status,
      'targetPlatformRole', v_target.platform_role,
      'actorPlatformRole', v_actor.platform_role
    ),
    v_target.id,
    v_actor.id,
    now(),
    now()
  );

  return query
  select true, p_account_status;
end;
$$;

revoke all on function public.powerhub_admin_set_platform_account_status(bigint, bigint, text) from public, anon, authenticated;
grant execute on function public.powerhub_admin_set_platform_account_status(bigint, bigint, text) to service_role;

DO $verify$
DECLARE old record; actual record; fn regprocedure:=to_regprocedure('public.powerhub_admin_set_platform_account_status(bigint,bigint,text)');
BEGIN
 SELECT * INTO STRICT old FROM cba_repair_20260912132000;
 IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_REPAIRED_CONTRACT_MISSING'; END IF;
 SELECT p.proowner,p.prosecdef,p.proconfig,p.proacl,pg_get_function_result(p.oid) AS result_type,
 array_to_string(p.proargnames,',') AS argnames INTO STRICT actual FROM pg_proc p WHERE p.oid=fn;
 IF actual.proowner IS DISTINCT FROM old.proowner OR actual.prosecdef IS DISTINCT FROM old.prosecdef
 OR actual.proconfig IS DISTINCT FROM old.proconfig
 OR actual.result_type IS DISTINCT FROM 'TABLE(success boolean, account_status text)'
 OR actual.argnames IS DISTINCT FROM 'p_actor_user_id,p_user_id,p_account_status,success,account_status'
 OR NOT has_function_privilege('service_role',fn,'EXECUTE')
 OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 OR EXISTS((SELECT * FROM aclexplode(old.proacl) EXCEPT SELECT * FROM aclexplode(actual.proacl))
 UNION ALL (SELECT * FROM aclexplode(actual.proacl) EXCEPT SELECT * FROM aclexplode(old.proacl)))
 THEN RAISE EXCEPTION 'CB_A_REPAIRED_CONTRACT_METADATA_MISMATCH: %',fn; END IF;
 RAISE NOTICE 'PR359_CBA_REPAIRED_DATED_CONTRACT_PASS: %',fn;
END $verify$;
