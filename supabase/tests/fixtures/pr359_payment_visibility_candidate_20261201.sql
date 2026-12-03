-- Disposable CB-A candidate. Install only in an isolated database; never as a release migration.
-- The caller-ID-aware predicate mirrors B5.20's manageExpenses decision. Unlike
-- private.powerhub_has_site_capability it does not read a JWT from service_role.
create or replace function public.powerhub_payment_visibility_actor_can_manage_site_candidate(
  p_tenant_id bigint, p_site_id bigint, p_user_id bigint
) returns boolean language plpgsql stable security invoker
set search_path = pg_catalog, public, pg_temp as $candidate$
declare
  v_user public.users%rowtype;
  v_member public.tenant_members%rowtype;
  v_profile public.staff_profiles%rowtype;
  v_allowed boolean := false;
  v_override boolean;
  v_permissions jsonb;
  v_role text;
begin
  select * into v_user from public.users where id=p_user_id;
  if not found or v_user.account_status is distinct from 'active' then return false; end if;
  if not exists(select 1 from public.sites s join public.tenants t on t.id=s.tenant_id
      where s.id=p_site_id and s.tenant_id=p_tenant_id and s.status='active' and t.status='active') then return false; end if;
  if v_user.role='admin' and v_user.platform_role in ('platform_owner','platform_admin','finance_admin') then return true; end if;
  if not exists(select 1 from public.tenant_subscriptions s where s.tenant_id=p_tenant_id
      and s.status in ('trial','active') and s.ends_at>now()) then return false; end if;
  select * into v_member from public.tenant_members m where m.tenant_id=p_tenant_id
    and m.user_id=p_user_id and m.is_active and m.membership_status='active'
    and (m.expires_at is null or m.expires_at>now()) order by m.id desc limit 1;
  if not found then return false; end if;
  if v_member.role='owner' then
    v_role:='owner'; v_allowed:=true;
    select o.is_allowed into v_override from public.tenant_member_capability_overrides o
      where o.tenant_id=p_tenant_id and o.user_id=p_user_id and o.capability='manageExpenses';
    if found then v_allowed:=v_override; end if;
  else
    select * into v_profile from public.staff_profiles p where p.tenant_id=p_tenant_id
      and p.user_id=p_user_id and p.is_active and p.archived_at is null
      and (p.site_id=p_site_id or p.site_id is null)
      order by case when p.site_id=p_site_id then 0 else 1 end,p.id limit 1;
    if not found then return false; end if;
    if v_profile.suspension_started_at is not null and v_profile.suspension_ends_at is not null
       and now()>=v_profile.suspension_started_at and now()<v_profile.suspension_ends_at then return false; end if;
    v_role:=v_profile.role;
    -- B5.20 rejects invalid profile roles before applying explicit/custom grants.
    if v_role not in ('owner','manager','accountant','collector','technician','viewer') then return false; end if;
    if v_profile.permissions is not null then
      v_allowed:=v_profile.permissions @> '["manageExpenses"]'::jsonb;
    elsif v_profile.custom_role_id is not null then
      select r.permissions into v_permissions from public.custom_permission_roles r
        where r.id=v_profile.custom_role_id and r.tenant_id=p_tenant_id and r.is_active;
      v_allowed:=found and coalesce(v_permissions @> '["manageExpenses"]'::jsonb,false);
    else
      v_allowed:=v_role in ('owner','manager','accountant');
    end if;
    select o.is_allowed into v_override from public.staff_profile_capability_overrides o
      where o.tenant_id=p_tenant_id and o.profile_id=v_profile.id and o.capability='manageExpenses';
    if found then v_allowed:=v_override; end if;
  end if;
  return coalesce(v_allowed,false) and not exists(
    select 1 from public.platform_role_policies p where p.role=v_role
      and p.capability='manageExpenses' and p.is_allowed=false);
end;
$candidate$;

create or replace function public.powerhub_update_company_account_payment_visibility(
  p_tenant_id bigint,p_site_id bigint,p_user_id bigint,p_account_id bigint,p_allow boolean
) returns table(account_id bigint,allow_payment_documentation boolean)
language plpgsql security definer set search_path = pg_catalog, public, pg_temp as $candidate$
declare
  v_account public.company_accounts%rowtype;
  v_branch bigint;
  v_allowed boolean;
begin
  if p_tenant_id is null or p_site_id is null or p_user_id is null
      or p_account_id is null or p_allow is null then
    raise exception 'COMPANY_ACCOUNT_PAYMENT_VISIBILITY_FORBIDDEN' using errcode='P0001';
  end if;
  -- Same tenant publication lock as other CB-A writers, before account row lock.
  perform pg_advisory_xact_lock(hashtextextended('powerhub:company-account-delta-tenant:'||p_tenant_id::text,0));
  if not public.powerhub_payment_visibility_actor_can_manage_site_candidate(p_tenant_id,p_site_id,p_user_id) then
    raise exception 'COMPANY_ACCOUNT_PAYMENT_VISIBILITY_FORBIDDEN' using errcode='P0001';
  end if;
  select * into v_account from public.company_accounts ca
    where ca.id=p_account_id and ca.tenant_id=p_tenant_id for update;
  if not found then raise exception 'ACCOUNT_NOT_FOUND' using errcode='P0001'; end if;
  if p_allow and not v_account.is_active then raise exception 'ACCOUNT_INACTIVE' using errcode='P0001'; end if;
  -- No implicit tenant-wide scope for an unlinked account.
  if not exists(select 1 from public.company_account_sites l where l.tenant_id=p_tenant_id
      and l.account_id=p_account_id and l.site_id=p_site_id) then
    raise exception 'ACCOUNT_SITE_OUT_OF_SCOPE' using errcode='P0001';
  end if;
  for v_branch in select l.site_id from public.company_account_sites l
    where l.tenant_id=p_tenant_id and l.account_id=p_account_id order by l.site_id
  loop
    if not public.powerhub_payment_visibility_actor_can_manage_site_candidate(p_tenant_id,v_branch,p_user_id) then
      raise exception 'COMPANY_ACCOUNT_PAYMENT_VISIBILITY_FORBIDDEN' using errcode='P0001';
    end if;
  end loop;
  if p_allow then
    select coalesce(a.allowed,false) into v_allowed
      from public.powerhub_payment_documentation_access(p_tenant_id) a limit 1;
    if not coalesce(v_allowed,false) then
      raise exception 'PAYMENT_DOCUMENTATION_TENANT_DISABLED' using errcode='P0001';
    end if;
  end if;
  if v_account.allow_payment_documentation is not distinct from p_allow then
    return query select p_account_id,v_account.allow_payment_documentation;
    return;
  end if;
  update public.company_accounts ca set allow_payment_documentation=p_allow,updated_at=now()
    where ca.id=p_account_id and ca.tenant_id=p_tenant_id;
  -- Existing company_accounts UPDATE trigger publishes exactly one Delta change.
  insert into public.audit_logs(tenant_id,site_id,user_id,entity_type,entity_id,action,before_data,after_data)
    values(p_tenant_id,p_site_id,p_user_id,'company_account',p_account_id::text,
      'update_payment_documentation_visibility',
      jsonb_build_object('allowPaymentDocumentation',v_account.allow_payment_documentation),
      jsonb_build_object('allowPaymentDocumentation',p_allow));
  return query select p_account_id,p_allow;
end;
$candidate$;

revoke all on function public.powerhub_payment_visibility_actor_can_manage_site_candidate(bigint,bigint,bigint)
  from public,anon,authenticated;
grant execute on function public.powerhub_payment_visibility_actor_can_manage_site_candidate(bigint,bigint,bigint) to service_role;
revoke all on function public.powerhub_update_company_account_payment_visibility(bigint,bigint,bigint,bigint,boolean)
  from public,anon,authenticated;
grant execute on function public.powerhub_update_company_account_payment_visibility(bigint,bigint,bigint,bigint,boolean) to service_role;
