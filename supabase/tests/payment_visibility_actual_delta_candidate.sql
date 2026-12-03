\set ON_ERROR_STOP on
-- Run after company_account_delta_sync_history.sql, in its disposable database.
do $guard$ begin
  if current_database()<>'company_account_delta_sync_test' then
    raise exception 'payment visibility actual Delta test requires disposable company-account fixture';
  end if;
  if to_regprocedure('public.powerhub_update_company_account_payment_visibility(bigint,bigint,bigint,bigint,boolean)') is not null then
    raise exception 'payment visibility fixture expected no preexisting mutation definition';
  end if;
end $guard$;

-- Keep all synthetic schema, rows and Delta emissions transaction-local.
BEGIN;

create temp table payment_visibility_original_delta_metadata as
select md5(pg_get_functiondef('public.powerhub_capture_company_account_delta_sync_change()'::regprocedure)) definition_md5,
       (select proacl::text from pg_proc where oid='public.powerhub_capture_company_account_delta_sync_change()'::regprocedure) acl_text;

alter table public.tenants add column status text not null default 'active';
-- The inherited Delta history fixture seeds sites without status. Explicitly
-- activate only the linked sites in this disposable authorization scenario.
update public.sites set status='active' where tenant_id=1 and id in (10,20);
create table public.users(id bigint primary key,role text,platform_role text,account_status text);
create table public.tenant_subscriptions(id bigint primary key,tenant_id bigint,status text,
  ends_at timestamptz,created_at timestamptz,package_code text);
create table public.tenant_members(id bigint primary key,tenant_id bigint,user_id bigint,role text,
  is_active boolean,membership_status text,expires_at timestamptz);
create table public.tenant_member_capability_overrides(tenant_id bigint,user_id bigint,capability text,is_allowed boolean);
create table public.staff_profiles(id bigint primary key,tenant_id bigint,user_id bigint,site_id bigint,
  role text,is_active boolean,archived_at timestamptz,suspension_started_at timestamptz,
  suspension_ends_at timestamptz,permissions jsonb,custom_role_id bigint);
create table public.custom_permission_roles(id bigint primary key,tenant_id bigint,is_active boolean,permissions jsonb);
create table public.staff_profile_capability_overrides(tenant_id bigint,profile_id bigint,capability text,is_allowed boolean);
create table public.platform_role_policies(role text,capability text,is_allowed boolean);
create table public.audit_logs(tenant_id bigint,site_id bigint,user_id bigint,entity_type text,entity_id text,
  action text,before_data jsonb,after_data jsonb);
create table public.feature_catalog(feature_key text,is_active boolean);
create table public.platform_settings(setting_key text,is_enabled boolean,value jsonb);
create table public.tenant_feature_controls(tenant_id bigint,feature_key text,status text);
create table public.tenant_feature_entitlements(tenant_id bigint,feature_key text,is_enabled boolean);
insert into public.users values(1,'owner',null,'active'),(2,'member',null,'active');
insert into public.tenant_subscriptions values(1,1,'active',now()+interval '1 day',now(),'plus');
insert into public.tenant_members values(1,1,1,'owner',true,'active',null),
  (2,1,2,'member',true,'active',null);
insert into public.staff_profiles values(2,1,2,10,'manager',true,null,null,null,null,null);
insert into public.feature_catalog values('payment_documentation',true);
insert into public.platform_settings values('subscription_package_catalog',true,
  '{"packages":[{"code":"plus","active":true,"paymentDocumentationPolicy":"included"}]}'::jsonb);
insert into public.tenant_feature_entitlements values(1,'payment_documentation',true);

\ir /tmp/pr359_payment_visibility_actual_feature_resolver.sql
\ir fixtures/pr359_payment_visibility_candidate_20261201.sql

insert into public.company_accounts(id,tenant_id,name,account_type,opening_balance,is_active,allow_payment_documentation)
  values(995,1,'Visibility test','cash',0,true,false);
insert into public.company_account_sites(tenant_id,account_id,site_id)
  values(1,995,10),(1,995,20);

do $actual_delta$
declare v_before bigint; v_audit bigint; v_error text; v_delta bigint;
  v_expected_scopes text[]; v_actual_scopes text[];
begin
  -- Prove the negative actor is authorized for the requested branch, but not
  -- the other linked branch. The owner must be authorized for both.
  if public.powerhub_payment_visibility_actor_can_manage_site_candidate(1,10,2) is distinct from true
    or public.powerhub_payment_visibility_actor_can_manage_site_candidate(1,20,2) is distinct from false
    or public.powerhub_payment_visibility_actor_can_manage_site_candidate(1,10,1) is distinct from true
    or public.powerhub_payment_visibility_actor_can_manage_site_candidate(1,20,1) is distinct from true then
    raise exception 'ACTUAL_DELTA_ACTOR_PRECONDITION_FAILED';
  end if;
  if (select allowed from public.powerhub_payment_documentation_access(1)) is distinct from true then
    raise exception 'ACTUAL_DELTA_ENTITLEMENT_PRECONDITION_FAILED';
  end if;
  select array_agg(scope order by scope) into v_expected_scopes from (
    select 'company_accounts:'||site_id::text as scope from public.company_account_sites
      where tenant_id=1 and account_id=995
    union all
    select 'company_accounts_all:'||id::text from public.sites where tenant_id=1
  ) expected;
  select count(*) into v_before from public.powerhub_sync_changes
    where tenant_id=1 and entity_id='995' and entity_type in ('company_accounts','company_accounts_all');
  begin
    perform public.powerhub_update_company_account_payment_visibility(1,10,2,995,true);
    raise exception 'SHARED_ACCOUNT_ONE_SITE_WAS_ALLOWED';
  exception when sqlstate 'P0001' then
    get stacked diagnostics v_error=message_text;
    if v_error<>'COMPANY_ACCOUNT_PAYMENT_VISIBILITY_FORBIDDEN' then raise; end if;
  end;
  if (select count(*) from public.powerhub_sync_changes
       where tenant_id=1 and entity_id='995' and entity_type in ('company_accounts','company_accounts_all'))<>v_before then
    raise exception 'DENIED_SHARED_ACCOUNT_PUBLISHED_DELTA';
  end if;

  perform public.powerhub_update_company_account_payment_visibility(1,10,1,995,true);
  select count(*)-v_before into v_delta from public.powerhub_sync_changes
    where tenant_id=1 and entity_id='995' and entity_type in ('company_accounts','company_accounts_all');
  -- The preceding link-move test adds site 40. Compare the actual scope
  -- multiset, not a hard-coded count: exactly one upsert per linked branch
  -- and per tenant-wide cursor anchor, including unlinked site 40.
  select array_agg(entity_type||':'||site_id::text order by entity_type||':'||site_id::text)
    into v_actual_scopes from public.powerhub_sync_changes
    where tenant_id=1 and entity_id='995' and entity_type in ('company_accounts','company_accounts_all')
      and change_type='upsert' and row_data->>'allow_payment_documentation'='true';
  if v_delta<>cardinality(v_expected_scopes)
    or v_actual_scopes is distinct from v_expected_scopes
    or (select count(*) from public.audit_logs where entity_id='995')<>1 then
    raise exception 'ACTUAL_DELTA_VISIBILITY_PROJECTION_MISMATCH: delta=% expected=% actual=%',
      v_delta,v_expected_scopes,v_actual_scopes;
  end if;
  select count(*) into v_before from public.powerhub_sync_changes
    where tenant_id=1 and entity_id='995' and entity_type in ('company_accounts','company_accounts_all');
  select count(*) into v_audit from public.audit_logs where entity_id='995';
  perform public.powerhub_update_company_account_payment_visibility(1,10,1,995,true);
  if (select count(*) from public.powerhub_sync_changes where tenant_id=1 and entity_id='995'
      and entity_type in ('company_accounts','company_accounts_all'))<>v_before
    or (select count(*) from public.audit_logs where entity_id='995')<>v_audit then
    raise exception 'ACTUAL_DELTA_NOOP_REPUBLISHED';
  end if;
  begin
    perform public.powerhub_update_company_account_payment_visibility(1,10,1,995,false);
    raise exception using errcode='P0001',message='VISIBILITY_ATOMIC_ROLLBACK';
  exception when sqlstate 'P0001' then
    get stacked diagnostics v_error=message_text;
    if v_error<>'VISIBILITY_ATOMIC_ROLLBACK' then raise; end if;
  end;
  if (select count(*) from public.powerhub_sync_changes where tenant_id=1 and entity_id='995'
      and entity_type in ('company_accounts','company_accounts_all'))<>v_before
    or (select count(*) from public.audit_logs where entity_id='995')<>v_audit
    or not (select allow_payment_documentation from public.company_accounts where id=995) then
    raise exception 'ACTUAL_DELTA_ROLLBACK_FAILED';
  end if;
  -- A real feature-control transition must not prevent disabling a currently
  -- visible account. It must prevent re-enabling until entitlement is restored.
  insert into public.tenant_feature_controls values(1,'payment_documentation','disabled');
  if (select allowed from public.powerhub_payment_documentation_access(1)) is distinct from false then
    raise exception 'ACTUAL_DELTA_DISABLED_ENTITLEMENT_PRECONDITION_FAILED';
  end if;
  perform public.powerhub_update_company_account_payment_visibility(1,10,1,995,false);
  select count(*)-v_before into v_delta from public.powerhub_sync_changes
    where tenant_id=1 and entity_id='995' and entity_type in ('company_accounts','company_accounts_all');
  select array_agg(entity_type||':'||site_id::text order by entity_type||':'||site_id::text)
    into v_actual_scopes from (
      select distinct on (entity_type,site_id) entity_type,site_id,change_type,row_data
      from public.powerhub_sync_changes
      where tenant_id=1 and entity_id='995' and entity_type in ('company_accounts','company_accounts_all')
      order by entity_type,site_id,cursor desc
    ) latest where change_type='upsert' and row_data->>'allow_payment_documentation'='false';
  if v_delta<>cardinality(v_expected_scopes) or v_actual_scopes is distinct from v_expected_scopes
    or (select allow_payment_documentation from public.company_accounts where tenant_id=1 and id=995) is distinct from false
    or (select count(*) from public.audit_logs where entity_id='995')<>v_audit+1
    or (select count(*) from public.audit_logs where tenant_id=1 and site_id=10 and user_id=1 and entity_id='995'
      and before_data->>'allowPaymentDocumentation'='true' and after_data->>'allowPaymentDocumentation'='false')<>1 then
    raise exception 'ACTUAL_DELTA_DISABLE_TRANSITION_MISMATCH';
  end if;
  select count(*) into v_before from public.powerhub_sync_changes
    where tenant_id=1 and entity_id='995' and entity_type in ('company_accounts','company_accounts_all');
  select count(*) into v_audit from public.audit_logs where entity_id='995';
  perform public.powerhub_update_company_account_payment_visibility(1,10,1,995,false);
  begin
    perform public.powerhub_update_company_account_payment_visibility(1,10,1,995,true);
    raise exception 'DISABLED_ENTITLEMENT_REENABLE_WAS_ALLOWED';
  exception when sqlstate 'P0001' then
    get stacked diagnostics v_error=message_text;
    if v_error<>'PAYMENT_DOCUMENTATION_TENANT_DISABLED' then raise; end if;
  end;
  if (select count(*) from public.powerhub_sync_changes where tenant_id=1 and entity_id='995'
    and entity_type in ('company_accounts','company_accounts_all'))<>v_before
    or (select count(*) from public.audit_logs where entity_id='995')<>v_audit
    or (select allow_payment_documentation from public.company_accounts where tenant_id=1 and id=995) is distinct from false then
    raise exception 'ACTUAL_DELTA_DISABLED_ENTITLEMENT_CHANGED_STATE';
  end if;
  delete from public.tenant_feature_controls where tenant_id=1 and feature_key='payment_documentation';
  if (select allowed from public.powerhub_payment_documentation_access(1)) is distinct from true then
    raise exception 'ACTUAL_DELTA_RESTORED_ENTITLEMENT_PRECONDITION_FAILED';
  end if;
  perform public.powerhub_update_company_account_payment_visibility(1,20,1,995,true);
  select count(*)-v_before into v_delta from public.powerhub_sync_changes
    where tenant_id=1 and entity_id='995' and entity_type in ('company_accounts','company_accounts_all');
  select array_agg(entity_type||':'||site_id::text order by entity_type||':'||site_id::text)
    into v_actual_scopes from (
      select distinct on (entity_type,site_id) entity_type,site_id,change_type,row_data
      from public.powerhub_sync_changes
      where tenant_id=1 and entity_id='995' and entity_type in ('company_accounts','company_accounts_all')
      order by entity_type,site_id,cursor desc
    ) latest where change_type='upsert' and row_data->>'allow_payment_documentation'='true';
  if v_delta<>cardinality(v_expected_scopes) or v_actual_scopes is distinct from v_expected_scopes
    or (select allow_payment_documentation from public.company_accounts where tenant_id=1 and id=995) is distinct from true
    or (select count(*) from public.audit_logs where entity_id='995')<>v_audit+1
    or (select count(*) from public.audit_logs where tenant_id=1 and site_id=20 and user_id=1 and entity_id='995'
      and before_data->>'allowPaymentDocumentation'='false' and after_data->>'allowPaymentDocumentation'='true')<>1 then
    raise exception 'ACTUAL_DELTA_REENABLE_TRANSITION_MISMATCH';
  end if;
  raise notice 'PAYMENT_VISIBILITY_ACTUAL_DELTA_ENTITLEMENT_LIFECYCLE_CANDIDATE_PASS';
  if exists(select 1 from public.powerhub_sync_changes where tenant_id=2 and entity_id='995') then
    raise exception 'ACTUAL_DELTA_CROSSTENANT_LEAK';
  end if;
  if exists(select 1 from payment_visibility_original_delta_metadata m
    where m.definition_md5<>md5(pg_get_functiondef('public.powerhub_capture_company_account_delta_sync_change()'::regprocedure))
      or m.acl_text is distinct from (select proacl::text from pg_proc
        where oid='public.powerhub_capture_company_account_delta_sync_change()'::regprocedure)) then
    raise exception 'ACTUAL_DELTA_TRIGGER_DEFINITION_CHANGED';
  end if;
  raise notice 'PAYMENT_VISIBILITY_ACTUAL_DELTA_TRIGGER_CANDIDATE_PASS';
end;
$actual_delta$;

drop function public.powerhub_update_company_account_payment_visibility(bigint,bigint,bigint,bigint,boolean);
drop function public.powerhub_payment_visibility_actor_can_manage_site_candidate(bigint,bigint,bigint);
do $restored$ begin
  if to_regprocedure('public.powerhub_update_company_account_payment_visibility(bigint,bigint,bigint,bigint,boolean)') is not null
    or exists(select 1 from payment_visibility_original_delta_metadata m
      where m.definition_md5<>md5(pg_get_functiondef('public.powerhub_capture_company_account_delta_sync_change()'::regprocedure))
        or m.acl_text is distinct from (select proacl::text from pg_proc
          where oid='public.powerhub_capture_company_account_delta_sync_change()'::regprocedure)) then
    raise exception 'PAYMENT_VISIBILITY_ACTUAL_DELTA_DEFINITIONS_NOT_RESTORED';
  end if;
  raise notice 'PAYMENT_VISIBILITY_ACTUAL_DELTA_TRIGGER_DEFINITIONS_RESTORED_PASS';
end $restored$;

ROLLBACK;

-- The later Company RPC composition uses this same disposable database.
DO $cleanup$ BEGIN
  IF to_regclass('public.users') IS NOT NULL
    OR to_regclass('public.audit_logs') IS NOT NULL
    OR to_regclass('public.tenant_subscriptions') IS NOT NULL
    OR to_regclass('public.company_accounts') IS NULL
    OR to_regprocedure('public.powerhub_update_company_account_payment_visibility(bigint,bigint,bigint,bigint,boolean)') IS NOT NULL
    OR EXISTS (SELECT 1 FROM public.company_accounts WHERE id=995 AND tenant_id=1)
    OR EXISTS (SELECT 1 FROM public.powerhub_sync_changes WHERE tenant_id=1 AND entity_id='995' AND entity_type IN ('company_accounts','company_accounts_all'))
  THEN RAISE EXCEPTION 'PAYMENT_VISIBILITY_DISPOSABLE_STATE_NOT_RESTORED'; END IF;
  RAISE NOTICE 'PAYMENT_VISIBILITY_DISPOSABLE_STATE_RESTORED_PASS';
END $cleanup$;
