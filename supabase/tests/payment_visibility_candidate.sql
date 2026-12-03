\set ON_ERROR_STOP on
do $guard$ begin
  if current_database() <> 'payment_visibility_candidate_test' then
    raise exception 'disposable payment visibility fixture only';
  end if;
end $guard$;
-- Isolated schema for the caller-ID-aware payment-visibility candidate.
do $$ begin create role anon nologin; exception when duplicate_object then null; end $$;
do $$ begin create role authenticated nologin; exception when duplicate_object then null; end $$;
do $$ begin create role service_role nologin bypassrls; exception when duplicate_object then null; end $$;
create table public.tenants(id bigint primary key,status text not null);
create table public.sites(id bigint primary key,tenant_id bigint not null,status text not null);
create table public.users(id bigint primary key,role text,platform_role text,account_status text);
create table public.tenant_subscriptions(tenant_id bigint,status text,ends_at timestamptz);
create table public.tenant_members(id bigint primary key,tenant_id bigint,user_id bigint,role text,
  is_active boolean,membership_status text,expires_at timestamptz);
create table public.tenant_member_capability_overrides(tenant_id bigint,user_id bigint,capability text,is_allowed boolean);
create table public.staff_profiles(id bigint primary key,tenant_id bigint,user_id bigint,site_id bigint,
  role text,is_active boolean,archived_at timestamptz,suspension_started_at timestamptz,
  suspension_ends_at timestamptz,permissions jsonb,custom_role_id bigint);
create table public.custom_permission_roles(id bigint primary key,tenant_id bigint,is_active boolean,permissions jsonb);
create table public.staff_profile_capability_overrides(tenant_id bigint,profile_id bigint,capability text,is_allowed boolean);
create table public.platform_role_policies(role text,capability text,is_allowed boolean);
create table public.company_accounts(id bigint primary key,tenant_id bigint,is_active boolean not null,
  allow_payment_documentation boolean not null default false,updated_at timestamptz not null default now());
create table public.company_account_sites(tenant_id bigint,account_id bigint,site_id bigint);
create table public.audit_logs(tenant_id bigint,site_id bigint,user_id bigint,entity_type text,entity_id text,
  action text,before_data jsonb,after_data jsonb);
create table public.test_delta_emissions(account_id bigint);
create function public.test_emit_visibility_delta() returns trigger language plpgsql as $$
begin insert into public.test_delta_emissions values(new.id); return new; end $$;
create trigger test_delta after update on public.company_accounts for each row
execute function public.test_emit_visibility_delta();
create table public.test_payment_feature(tenant_id bigint,allowed boolean);
create function public.powerhub_payment_documentation_access(p_tenant_id bigint)
returns table(allowed boolean) language sql stable as $$
  select f.allowed from public.test_payment_feature f where f.tenant_id=p_tenant_id
$$;
insert into public.tenants values(1,'active'),(2,'active');
insert into public.sites values(10,1,'active'),(11,1,'active'),(20,2,'active');
insert into public.users values(1,'owner',null,'active'),(2,'member',null,'active'),
 (3,'member',null,'active'),(4,'admin','platform_admin','active'),
 (5,'member',null,'active'),(6,'member',null,'active');
insert into public.tenant_subscriptions values(1,'active',now()+interval '1 day');
insert into public.tenant_members values(1,1,1,'owner',true,'active',null),
 (2,1,2,'member',true,'active',null),(3,1,3,'member',true,'active',null),
 (4,1,5,'member',true,'active',now()-interval '1 minute'),
 (5,1,6,'member',true,'active',null);
insert into public.staff_profiles values
 (21,1,2,10,'manager',true,null,null,null,null,null),
 (31,1,3,null,'viewer',true,null,null,null,null,31),
 (51,1,5,null,'manager',true,null,null,null,null,null),
 (61,1,6,null,'manager',true,null,now()-interval '1 minute',now()+interval '1 day',null,null);
insert into public.custom_permission_roles values(31,1,true,'["manageExpenses"]');
insert into public.company_accounts(id,tenant_id,is_active) values(100,1,true),(200,2,true);
insert into public.company_account_sites values(1,100,10),(1,100,11),(2,200,20);
insert into public.test_payment_feature values(1,true);
\ir fixtures/pr359_payment_visibility_candidate_20261201.sql
do $test$
declare v_before timestamptz; v_error text;
begin
  if not public.powerhub_payment_visibility_actor_can_manage_site_candidate(1,10,2)
    or public.powerhub_payment_visibility_actor_can_manage_site_candidate(1,11,2)
    or not public.powerhub_payment_visibility_actor_can_manage_site_candidate(1,11,3)
    or public.powerhub_payment_visibility_actor_can_manage_site_candidate(1,10,5)
    or public.powerhub_payment_visibility_actor_can_manage_site_candidate(1,10,6) then
    raise exception 'PAYMENT_VISIBILITY_CANDIDATE_PERMISSION_SETUP_FAILED';
  end if;
  -- A policy deny applies even to an explicit custom role grant.
  insert into public.platform_role_policies values('viewer','manageExpenses',false);
  if public.powerhub_payment_visibility_actor_can_manage_site_candidate(1,10,3) then
    raise exception 'ROLE_POLICY_DENY_BYPASSED';
  end if;
  delete from public.platform_role_policies where role='viewer';
  update public.staff_profiles set role='unrecognized' where id=31;
  if public.powerhub_payment_visibility_actor_can_manage_site_candidate(1,10,3) then
    raise exception 'UNKNOWN_STAFF_ROLE_WAS_ACCEPTED';
  end if;
  update public.staff_profiles set role='viewer' where id=31;
  insert into public.staff_profile_capability_overrides values(1,31,'manageExpenses',false);
  if public.powerhub_payment_visibility_actor_can_manage_site_candidate(1,10,3) then
    raise exception 'PROFILE_DENY_BYPASSED';
  end if;
  delete from public.staff_profile_capability_overrides where profile_id=31;
  if not public.powerhub_payment_visibility_actor_can_manage_site_candidate(1,10,4)
    or public.powerhub_payment_visibility_actor_can_manage_site_candidate(2,20,3) then
    raise exception 'PLATFORM_ADMIN_OR_TENANT_BOUNDARY_FAILED';
  end if;
  insert into public.tenant_member_capability_overrides values(1,1,'manageExpenses',false);
  if public.powerhub_payment_visibility_actor_can_manage_site_candidate(1,10,1) then
    raise exception 'OWNER_CAPABILITY_DENY_BYPASSED';
  end if;
  delete from public.tenant_member_capability_overrides where user_id=1;
  begin
    perform public.powerhub_update_company_account_payment_visibility(1,10,2,100,true);
    raise exception 'ONE_SITE_PERMISSION_WAS_ACCEPTED';
  exception when sqlstate 'P0001' then
    get stacked diagnostics v_error=message_text;
    if v_error<>'COMPANY_ACCOUNT_PAYMENT_VISIBILITY_FORBIDDEN' then raise; end if;
  end;
  if exists(select 1 from public.audit_logs) or exists(select 1 from public.test_delta_emissions) then
    raise exception 'DENIED_VISIBILITY_CHANGED_STATE';
  end if;
  begin
    perform public.powerhub_update_company_account_payment_visibility(1,10,5,100,true);
    raise exception 'EXPIRED_MEMBER_WAS_ACCEPTED';
  exception when sqlstate 'P0001' then
    get stacked diagnostics v_error=message_text;
    if v_error<>'COMPANY_ACCOUNT_PAYMENT_VISIBILITY_FORBIDDEN' then raise; end if;
  end;
  perform public.powerhub_update_company_account_payment_visibility(1,10,3,100,true);
  if (select count(*) from public.audit_logs)<>1 or (select count(*) from public.test_delta_emissions)<>1
      or not (select allow_payment_documentation from public.company_accounts where id=100) then
    raise exception 'VISIBILITY_MUTATION_AUDIT_DELTA_FAILED';
  end if;
  select updated_at into v_before from public.company_accounts where id=100;
  perform public.powerhub_update_company_account_payment_visibility(1,10,3,100,true);
  if (select count(*) from public.audit_logs)<>1 or (select count(*) from public.test_delta_emissions)<>1
      or (select updated_at from public.company_accounts where id=100) is distinct from v_before then
    raise exception 'VISIBILITY_NOOP_CHANGED_STATE';
  end if;
  update public.test_payment_feature set allowed=false where tenant_id=1;
  begin
    perform public.powerhub_update_company_account_payment_visibility(1,10,3,100,true);
    raise exception 'DISABLED_FEATURE_WAS_ACCEPTED';
  exception when sqlstate 'P0001' then
    get stacked diagnostics v_error=message_text;
    if v_error<>'PAYMENT_DOCUMENTATION_TENANT_DISABLED' then raise; end if;
  end;
  perform public.powerhub_update_company_account_payment_visibility(1,10,3,100,false);
  if (select count(*) from public.audit_logs)<>2 or (select count(*) from public.test_delta_emissions)<>2 then
    raise exception 'FEATURE_DISABLED_HIDE_FAILED';
  end if;
  begin
    perform public.powerhub_update_company_account_payment_visibility(1,10,3,200,false);
    raise exception 'CROSS_TENANT_ACCOUNT_WAS_ACCEPTED';
  exception when sqlstate 'P0001' then
    get stacked diagnostics v_error=message_text;
    if v_error<>'ACCOUNT_NOT_FOUND' then raise; end if;
  end;
  update public.company_accounts set is_active=false where id=100;
  update public.test_payment_feature set allowed=true where tenant_id=1;
  begin
    perform public.powerhub_update_company_account_payment_visibility(1,10,3,100,true);
    raise exception 'INACTIVE_ACCOUNT_WAS_SHOWN';
  exception when sqlstate 'P0001' then
    get stacked diagnostics v_error=message_text;
    if v_error<>'ACCOUNT_INACTIVE' then raise; end if;
  end;
  update public.sites set status='inactive' where id=11;
  if public.powerhub_payment_visibility_actor_can_manage_site_candidate(1,11,3) then
    raise exception 'INACTIVE_LINKED_SITE_PERMISSION_WAS_ACCEPTED';
  end if;
  raise notice 'PAYMENT_VISIBILITY_ALL_LINKED_SITES_CANDIDATE_PASS';
end;
$test$;

-- Additional isolated contract checks; not a hosted authorization acceptance.
do $extended$
declare
  v_audit bigint;
  v_delta bigint;
  v_before timestamptz;
  v_error text;
  v_signature text;
begin
  foreach v_signature in array array[
    'public.powerhub_payment_visibility_actor_can_manage_site_candidate(bigint,bigint,bigint)',
    'public.powerhub_update_company_account_payment_visibility(bigint,bigint,bigint,bigint,boolean)'
  ] loop
    if has_function_privilege('anon',v_signature,'EXECUTE')
       or has_function_privilege('authenticated',v_signature,'EXECUTE')
       or not has_function_privilege('service_role',v_signature,'EXECUTE') then
      raise exception 'PAYMENT_VISIBILITY_EFFECTIVE_ACL_MISMATCH';
    end if;
  end loop;
  -- Reset only synthetic fixture rows changed by the preceding checks.
  update public.sites set status='active' where id=11;
  update public.company_accounts set is_active=true where id=100;
  select count(*) into v_audit from public.audit_logs;
  select count(*) into v_delta from public.test_delta_emissions;
  perform public.powerhub_update_company_account_payment_visibility(1,10,1,100,true);
  perform public.powerhub_update_company_account_payment_visibility(1,10,4,100,false);
  if (select allow_payment_documentation from public.company_accounts where id=100)
     or (select count(*) from public.audit_logs)<>v_audit+2
     or (select count(*) from public.test_delta_emissions)<>v_delta+2 then
    raise exception 'PAYMENT_VISIBILITY_OWNER_ADMIN_EFFECTS_MISMATCH';
  end if;
  select count(*) into v_audit from public.audit_logs;
  select count(*) into v_delta from public.test_delta_emissions;
  select updated_at into v_before from public.company_accounts where id=100;
  begin
    perform public.powerhub_update_company_account_payment_visibility(1,10,1,100,true);
    raise exception using errcode='P0001', message='PAYMENT_VISIBILITY_TEST_ROLLBACK';
  exception when sqlstate 'P0001' then
    get stacked diagnostics v_error=message_text;
    if v_error <> 'PAYMENT_VISIBILITY_TEST_ROLLBACK' then raise; end if;
  end;
  if (select allow_payment_documentation from public.company_accounts where id=100)
     or (select updated_at from public.company_accounts where id=100) is distinct from v_before
     or (select count(*) from public.audit_logs)<>v_audit
     or (select count(*) from public.test_delta_emissions)<>v_delta then
    raise exception 'PAYMENT_VISIBILITY_ROLLBACK_EFFECTS_MISMATCH';
  end if;
  insert into public.company_accounts(id,tenant_id,is_active) values(101,1,true);
  begin
    perform public.powerhub_update_company_account_payment_visibility(1,10,1,101,true);
    raise exception 'UNLINKED_ACCOUNT_ACCEPTED';
  exception when sqlstate 'P0001' then
    get stacked diagnostics v_error=message_text;
    if v_error <> 'ACCOUNT_SITE_OUT_OF_SCOPE' then raise; end if;
  end;
  update public.users set account_status='inactive' where id=3;
  if public.powerhub_payment_visibility_actor_can_manage_site_candidate(1,10,3) then
    raise exception 'INACTIVE_ACTOR_ACCEPTED';
  end if;
  update public.users set account_status='active' where id=3;
  update public.tenant_subscriptions set ends_at=now()-interval '1 day' where tenant_id=1;
  if public.powerhub_payment_visibility_actor_can_manage_site_candidate(1,10,1)
     or public.powerhub_payment_visibility_actor_can_manage_site_candidate(1,10,3) then
    raise exception 'EXPIRED_SUBSCRIPTION_ACCEPTED';
  end if;
  if (select count(*) from public.audit_logs)<>v_audit
     or (select count(*) from public.test_delta_emissions)<>v_delta then
    raise exception 'PAYMENT_VISIBILITY_DENIAL_EFFECTS_MISMATCH';
  end if;
  raise notice 'PAYMENT_VISIBILITY_ISOLATED_ACL_ACTOR_ROLLBACK_CANDIDATE_PASS';
end;
$extended$;

-- Exercise the actual current feature resolver body, replacing the minimal stub.
-- The extracted source is produced by the isolated CI step from the versioned migration.
alter table public.tenant_subscriptions add column id bigint;
alter table public.tenant_subscriptions add column package_code text;
alter table public.tenant_subscriptions add column created_at timestamptz;
update public.tenant_subscriptions set id=1,package_code='plus',created_at=now(),ends_at=now()+interval '1 day'
  where tenant_id=1;
create table public.feature_catalog(feature_key text,is_active boolean);
create table public.platform_settings(setting_key text,is_enabled boolean,value jsonb);
create table public.tenant_feature_controls(tenant_id bigint,feature_key text,status text);
create table public.tenant_feature_entitlements(tenant_id bigint,feature_key text,is_enabled boolean);
insert into public.feature_catalog values('payment_documentation',true);
insert into public.platform_settings values('subscription_package_catalog',true,
  '{"packages":[{"code":"plus","active":true,"paymentDocumentationPolicy":"included"}]}'::jsonb);
insert into public.tenant_feature_entitlements values(1,'payment_documentation',true);
drop function public.powerhub_payment_documentation_access(bigint);
\ir /tmp/pr359_payment_visibility_actual_feature_resolver.sql
do $actual_feature$
declare v_error text; v_count bigint;
begin
  if not (select allowed from public.powerhub_payment_documentation_access(1)) then
    raise exception 'ACTUAL_FEATURE_RESOLVER_SETUP_FAILED';
  end if;
  perform public.powerhub_update_company_account_payment_visibility(1,10,1,100,true);
  insert into public.tenant_feature_controls values(1,'payment_documentation','disabled');
  if (select allowed from public.powerhub_payment_documentation_access(1)) then
    raise exception 'ACTUAL_ADMIN_DISABLE_WAS_IGNORED';
  end if;
  begin
    perform public.powerhub_update_company_account_payment_visibility(1,10,1,100,true);
    raise exception 'ACTUAL_ADMIN_DISABLE_VISIBILITY_WAS_ACCEPTED';
  exception when sqlstate 'P0001' then
    get stacked diagnostics v_error=message_text;
    if v_error<>'PAYMENT_DOCUMENTATION_TENANT_DISABLED' then raise; end if;
  end;
  select count(*) into v_count from public.audit_logs;
  perform public.powerhub_update_company_account_payment_visibility(1,10,1,100,false);
  if (select count(*) from public.audit_logs)<>v_count+1 then
    raise exception 'ACTUAL_FEATURE_DISABLE_HIDE_AUDIT_FAILED';
  end if;
  raise notice 'PAYMENT_VISIBILITY_ACTUAL_FEATURE_RESOLVER_CANDIDATE_PASS';
end;
$actual_feature$;
