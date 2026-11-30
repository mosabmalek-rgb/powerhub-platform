-- TEST ONLY: read-only Staging catalog capture, 2026-11-30. Not release SQL.
DO $guard$ BEGIN IF current_database()<>'maintenance_phase_c_test' THEN RAISE EXCEPTION 'disposable composition fixture only'; END IF; END $guard$;
-- prosrc md5: 8f609efa0067d3a003241f5d76544c60
CREATE OR REPLACE FUNCTION public.powerhub_resolve_tenant_feature_policy(p_tenant_id bigint, p_feature_key text)
 RETURNS TABLE(feature_key text, package_code text, package_policy text, eligible boolean, enabled boolean, package_limit integer, effective_limit integer, effective_limit_mode text, control_status text)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
  with subscription as (
    select ts.package_code
    from public.tenant_subscriptions ts
    where ts.tenant_id = p_tenant_id
      and ts.status in ('trial','active')
      and (ts.ends_at is null or ts.ends_at > now())
    order by ts.created_at desc
    limit 1
  ),
  feature as (
    select fc.is_active
    from public.feature_catalog fc
    where fc.feature_key = p_feature_key
    limit 1
  ),
  package_policy as (
    select p.package_code, p.policy, p.default_limit, p.limit_mode
    from public.package_feature_policies p
    where p.package_code = (select package_code from subscription)
      and p.feature_key = p_feature_key
  ),
  control as (
    select c.status, c.limit_mode, c.manual_limit
    from public.tenant_feature_controls c
    where c.tenant_id = p_tenant_id
      and c.feature_key = p_feature_key
  ),
  sms_addons as (
    select coalesce(sum(a.quantity),0)::integer as messages
    from public.tenant_addon_requests a
    where p_feature_key='sms'
      and a.tenant_id=p_tenant_id
      and a.addon_code='sms'
      and a.status='approved'
      and (a.starts_at is null or a.starts_at<=now())
      and (a.ends_at is null or a.ends_at>now())
  ),
  sms_topups as (
    select coalesce(sum(l.credited_messages),0)::integer as messages
    from public.tenant_sms_recharge_ledger l
    where p_feature_key='sms'
      and l.tenant_id=p_tenant_id
      and l.status in ('provider_confirmed','manual_confirmed')
      and l.confirmed_at is not null
  )
  select
    p_feature_key,
    pp.package_code,
    coalesce(pp.policy, 'not_included') as package_policy,
    coalesce((select is_active from feature), false)
      and (p_feature_key <> 'sms' or exists(select 1 from subscription))
      and (p_feature_key='sms' or coalesce(pp.policy in ('included','addon'), false)) as eligible,
    case
      when coalesce((select is_active from feature), false) = false then false
      -- Keep prepaid balance visible without a subscription, but never let a
      -- tenant control override authorize dispatch after subscription expiry.
      when p_feature_key='sms' and not exists(select 1 from subscription) then false
      when p_feature_key <> 'sms' and coalesce(pp.policy in ('included','addon'), false) = false then false
      when coalesce(c.status, 'inherit') = 'enabled' then true
      when coalesce(c.status, 'inherit') = 'disabled' then false
      else (p_feature_key='sms' or pp.policy = 'included')
        and p_feature_key not in ('subscriber_portal_logo','payment_documentation')
    end as enabled,
    case when p_feature_key='sms' then 0 else pp.default_limit end as package_limit,
    case
      when p_feature_key <> 'sms' and coalesce(c.limit_mode, 'inherit') = 'manual' then c.manual_limit
      when p_feature_key <> 'sms' and coalesce(c.limit_mode, 'inherit') = 'unlimited' then null
      when p_feature_key='sms' then public.powerhub_effective_tenant_quota(p_tenant_id,'sms')
      else pp.default_limit
    end as effective_limit,
    case
      when p_feature_key='sms' then 'wallet'
      when coalesce(c.limit_mode, 'inherit') = 'manual' then 'manual'
      when coalesce(c.limit_mode, 'inherit') = 'unlimited' then 'unlimited'
      else coalesce(pp.limit_mode, 'inherit')
    end as effective_limit_mode,
    coalesce(c.status, 'inherit') as control_status
  -- SMS uses the prepaid wallet even for a newly configured subscription
  -- package that has no legacy package_feature_policies row. Anchor the result
  -- so missing package/control rows do not make the feature policy disappear.
  from (select 1) as anchor
  left join package_policy pp on true
  left join control c on true;
$function$;
REVOKE ALL ON FUNCTION public.powerhub_resolve_tenant_feature_policy(p_tenant_id bigint, p_feature_key text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_resolve_tenant_feature_policy(p_tenant_id bigint, p_feature_key text) TO service_role;

-- prosrc md5: a4c9e6d7a154144f09a037d03885ed2e
CREATE OR REPLACE FUNCTION public.powerhub_create_subscriber_with_opening_reading(p_tenant_id bigint, p_site_id bigint, p_user_id bigint, p_full_name text, p_phone text, p_whatsapp_number text, p_address text, p_subscription_type text, p_client_operation_id uuid, p_quota_limit integer, p_opening_reading numeric, p_opening_reading_at timestamp with time zone, p_opening_image_key text, p_opening_image_hash text, p_opening_reading_approved boolean)
 RETURNS TABLE(subscriber_id bigint, subscriber_no text, opening_reading_id bigint, opening_reading_status text, replayed boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_subscriber_id bigint;
  v_subscriber_no text;
  v_reading_id bigint;
  v_response jsonb;
  v_platform_role text;
  v_current_count integer;
  v_effective_limit integer;
  v_feature_policy record;
  v_owner boolean := false;
begin
  if p_client_operation_id is not null then
    select response into v_response
    from public.offline_sync_operations
    where user_id = p_user_id
      and client_operation_id = p_client_operation_id::text
    limit 1;

    if found then
      if coalesce(v_response->>'id','') = '' then
        raise exception 'INVALID_SUBSCRIBER_OPERATION_REPLAY';
      end if;
      return query select
        (v_response->>'id')::bigint,
        v_response->>'subscriberNo',
        (v_response->>'openingReadingId')::bigint,
        v_response->>'openingReadingStatus',
        true;
      return;
    end if;
  end if;

  perform pg_advisory_xact_lock(p_tenant_id);

  if not exists (
    select 1 from public.sites
    where id = p_site_id and tenant_id = p_tenant_id and status <> 'archived'
  ) then
    raise exception 'SITE_OUT_OF_SCOPE' using errcode = 'P0001';
  end if;

  select * into v_feature_policy
  from public.powerhub_resolve_tenant_feature_policy(p_tenant_id, 'subscriber_management');

  if not coalesce(v_feature_policy.eligible, false)
     or not coalesce(v_feature_policy.enabled, false) then
    raise exception 'SUBSCRIBER_FEATURE_DISABLED' using errcode = 'P0001';
  end if;

  if p_full_name is null or length(trim(p_full_name)) < 2 then
    raise exception 'INVALID_SUBSCRIBER_NAME' using errcode = 'P0001';
  end if;
  if p_phone is null or length(trim(p_phone)) < 5 then
    raise exception 'INVALID_SUBSCRIBER_PHONE' using errcode = 'P0001';
  end if;
  if p_subscription_type not in ('residential','commercial','institution','mosque') then
    raise exception 'INVALID_SUBSCRIPTION_TYPE' using errcode = 'P0001';
  end if;
  if p_opening_reading is null and (p_opening_image_key is not null or p_opening_image_hash is not null or p_opening_reading_approved) then
    raise exception 'OPENING_READING_REQUIRED' using errcode = 'P0001';
  end if;
  if p_opening_reading is not null and p_opening_reading < 0 then
    raise exception 'INVALID_OPENING_READING' using errcode = 'P0001';
  end if;

  select exists (
    select 1 from public.tenant_members tm
    where tm.tenant_id = p_tenant_id
      and tm.user_id = p_user_id
      and tm.role = 'owner'
      and tm.is_active
      and tm.membership_status = 'active'
  ) into v_owner;

  -- Opening baselines are approved immediately for authorized subscriber creation.

  select count(*)::integer into v_current_count
  from public.subscribers where tenant_id=p_tenant_id and archived_at is null;
  v_effective_limit := v_feature_policy.effective_limit;
  if v_effective_limit is not null and v_current_count >= v_effective_limit then
    raise exception 'SUBSCRIBER_QUOTA_REACHED' using errcode = 'P0001';
  end if;

  v_subscriber_no := format('SUB-%s', lpad(nextval('public.subscriber_global_number_seq')::text,6,'0'));

  insert into public.subscribers (
    tenant_id, site_id, subscriber_no, client_operation_id, full_name, phone,
    whatsapp_number, address, subscription_type
  ) values (
    p_tenant_id, p_site_id, v_subscriber_no, p_client_operation_id::text,
    trim(p_full_name), trim(p_phone), nullif(trim(p_whatsapp_number),''),
    nullif(trim(p_address),''), p_subscription_type
  )
  returning id into v_subscriber_id;

  if p_opening_reading is not null then
    insert into public.meter_readings (
      tenant_id, subscriber_id, client_operation_id, reading_at, reading_value,
      previous_reading_value, consumption_kwh, capture_method,
      image_key, image_hash, status, entered_by_user_id,
      reviewed_by_user_id, reviewed_at, notes, is_opening_baseline
    ) values (
      p_tenant_id, v_subscriber_id, p_client_operation_id::text,
      coalesce(p_opening_reading_at, now()),
      p_opening_reading, null, 0,
      case when nullif(trim(coalesce(p_opening_image_key,'')),'') is null then 'manual' else 'photo' end,
      nullif(trim(coalesce(p_opening_image_key,'')),''),
      nullif(trim(coalesce(p_opening_image_hash,'')),''),
      case when p_opening_reading_approved then 'approved' else 'pending_review' end,
      p_user_id,
      case when p_opening_reading_approved then p_user_id else null end,
      case when p_opening_reading_approved then now() else null end,
      'قراءة افتتاحية عند إضافة المشترك',
      true
    )
    returning id into v_reading_id;
  end if;

  select platform_role into v_platform_role
  from public.users where id = p_user_id;

  insert into public.audit_logs (
    tenant_id, site_id, user_id, actor_platform_role,
    entity_type, entity_id, action, after_data
  ) values (
    p_tenant_id, p_site_id, p_user_id, v_platform_role,
    'subscriber', v_subscriber_id::text, 'create_with_opening_reading',
    jsonb_build_object(
      'siteId', p_site_id,
      'subscriberNo', v_subscriber_no,
      'openingReadingId', v_reading_id,
      'openingReading', p_opening_reading,
      'openingReadingStatus', case when p_opening_reading is null then null when p_opening_reading_approved then 'approved' else 'pending_review' end
    )
  );

  if p_client_operation_id is not null then
    insert into public.offline_sync_operations (
      tenant_id, site_id, user_id, client_operation_id,
      operation_type, entity_type, entity_id, response
    ) values (
      p_tenant_id, p_site_id, p_user_id, p_client_operation_id::text,
      'subscriber_create', 'subscriber', v_subscriber_id,
      jsonb_build_object(
        'id', v_subscriber_id,
        'subscriberNo', v_subscriber_no,
        'openingReadingId', v_reading_id,
        'openingReadingStatus', case when p_opening_reading is null then null when p_opening_reading_approved then 'approved' else 'pending_review' end,
        'referenceNotifications', jsonb_build_array()
      )
    );
  end if;

  return query select
    v_subscriber_id,
    v_subscriber_no,
    v_reading_id,
    case when p_opening_reading is null then null
         when p_opening_reading_approved then 'approved'
         else 'pending_review' end,
    false;

exception when unique_violation then
  if p_client_operation_id is not null then
    select id, subscriber_no into v_subscriber_id, v_subscriber_no
    from public.subscribers
    where client_operation_id = p_client_operation_id::text
    limit 1;
    if found then
      select response into v_response
      from public.offline_sync_operations
      where user_id = p_user_id
        and client_operation_id = p_client_operation_id::text
      limit 1;
      return query select
        v_subscriber_id,
        v_subscriber_no,
        (v_response->>'openingReadingId')::bigint,
        v_response->>'openingReadingStatus',
        true;
      return;
    end if;
  end if;
  raise;
end;
$function$;
REVOKE ALL ON FUNCTION public.powerhub_create_subscriber_with_opening_reading(p_tenant_id bigint, p_site_id bigint, p_user_id bigint, p_full_name text, p_phone text, p_whatsapp_number text, p_address text, p_subscription_type text, p_client_operation_id uuid, p_quota_limit integer, p_opening_reading numeric, p_opening_reading_at timestamp with time zone, p_opening_image_key text, p_opening_image_hash text, p_opening_reading_approved boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_create_subscriber_with_opening_reading(p_tenant_id bigint, p_site_id bigint, p_user_id bigint, p_full_name text, p_phone text, p_whatsapp_number text, p_address text, p_subscription_type text, p_client_operation_id uuid, p_quota_limit integer, p_opening_reading numeric, p_opening_reading_at timestamp with time zone, p_opening_image_key text, p_opening_image_hash text, p_opening_reading_approved boolean) TO service_role;

-- prosrc md5: cc6b9c5305aa722bf7a3c2dc21055f82
CREATE OR REPLACE FUNCTION public.powerhub_create_subscriber_with_security_deposit(p_tenant_id bigint, p_site_id bigint, p_user_id bigint, p_full_name text, p_phone text, p_whatsapp_number text, p_address text, p_subscription_type text, p_client_operation_id uuid, p_quota_limit integer, p_opening_reading numeric, p_opening_reading_at timestamp with time zone, p_opening_image_key text, p_opening_image_hash text, p_opening_reading_approved boolean, p_offline_device_id uuid, p_offline_grant_id uuid, p_offline_number_value text, p_security_deposit_amount numeric, p_security_deposit_company_account_id bigint, p_security_deposit_payment_method text, p_security_deposit_payment_no text, p_security_deposit_reference_no text, p_security_deposit_operation_id uuid)
 RETURNS TABLE(subscriber_id bigint, subscriber_no text, opening_reading_id bigint, opening_reading_status text, replayed boolean, security_deposit_payment_id bigint)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_subscriber_id bigint;
  v_subscriber_no text;
  v_opening_reading_id bigint;
  v_opening_reading_status text;
  v_replayed boolean;
  v_deposit_payment_id bigint;
  v_base record;
begin
  if p_security_deposit_amount is null or p_security_deposit_amount<=0
     or round(p_security_deposit_amount,2)<>p_security_deposit_amount
     or p_security_deposit_company_account_id is null
     or p_security_deposit_payment_no is null or length(btrim(p_security_deposit_payment_no))<3
     or p_security_deposit_operation_id is null
     or p_client_operation_id is null then
    raise exception 'SECURITY_DEPOSIT_INPUT_INVALID' using errcode='P0001';
  end if;
  if p_offline_grant_id is not null then
    if p_offline_device_id is null or p_offline_number_value is null
       or p_opening_reading is not null or p_opening_image_key is not null
       or p_opening_image_hash is not null or p_opening_reading_approved then
      raise exception 'OFFLINE_SUBSCRIBER_INPUT_INVALID' using errcode='P0001';
    end if;
    select x.subscriber_id,x.subscriber_no,null::bigint,null::text,x.replayed
      into v_subscriber_id,v_subscriber_no,v_opening_reading_id,v_opening_reading_status,v_replayed
    from public.powerhub_create_subscriber_with_offline_number(
      p_tenant_id,p_site_id,p_user_id,p_offline_device_id,p_offline_grant_id,p_offline_number_value,
      p_full_name,p_phone,p_whatsapp_number,p_address,p_subscription_type,p_client_operation_id
    ) x;
  elsif p_opening_reading is not null or p_opening_image_key is not null then
    select x.subscriber_id,x.subscriber_no,x.opening_reading_id,x.opening_reading_status,x.replayed
      into v_subscriber_id,v_subscriber_no,v_opening_reading_id,v_opening_reading_status,v_replayed
    from public.powerhub_create_subscriber_with_opening_reading(
      p_tenant_id,p_site_id,p_user_id,p_full_name,p_phone,p_whatsapp_number,p_address,p_subscription_type,
      p_client_operation_id,p_quota_limit,p_opening_reading,p_opening_reading_at,p_opening_image_key,
      p_opening_image_hash,p_opening_reading_approved
    ) x;
  else
    select x.subscriber_id,x.subscriber_no,null::bigint,null::text,x.replayed
      into v_subscriber_id,v_subscriber_no,v_opening_reading_id,v_opening_reading_status,v_replayed
    from public.powerhub_create_subscriber(
      p_tenant_id,p_site_id,p_user_id,p_full_name,p_phone,p_whatsapp_number,p_address,p_subscription_type,
      p_client_operation_id,p_quota_limit
    ) x;
  end if;

  select r.payment_id into v_deposit_payment_id
  from public.powerhub_record_security_deposit_receipt(
    p_tenant_id,p_site_id,p_user_id,v_subscriber_id,p_security_deposit_payment_no,
    p_security_deposit_amount,p_security_deposit_company_account_id,p_security_deposit_payment_method,
    p_security_deposit_reference_no,p_security_deposit_operation_id
  ) r;

  return query select v_subscriber_id,v_subscriber_no,v_opening_reading_id,v_opening_reading_status,
    coalesce(v_replayed,false),v_deposit_payment_id;
end;
$function$;
REVOKE ALL ON FUNCTION public.powerhub_create_subscriber_with_security_deposit(p_tenant_id bigint, p_site_id bigint, p_user_id bigint, p_full_name text, p_phone text, p_whatsapp_number text, p_address text, p_subscription_type text, p_client_operation_id uuid, p_quota_limit integer, p_opening_reading numeric, p_opening_reading_at timestamp with time zone, p_opening_image_key text, p_opening_image_hash text, p_opening_reading_approved boolean, p_offline_device_id uuid, p_offline_grant_id uuid, p_offline_number_value text, p_security_deposit_amount numeric, p_security_deposit_company_account_id bigint, p_security_deposit_payment_method text, p_security_deposit_payment_no text, p_security_deposit_reference_no text, p_security_deposit_operation_id uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_create_subscriber_with_security_deposit(p_tenant_id bigint, p_site_id bigint, p_user_id bigint, p_full_name text, p_phone text, p_whatsapp_number text, p_address text, p_subscription_type text, p_client_operation_id uuid, p_quota_limit integer, p_opening_reading numeric, p_opening_reading_at timestamp with time zone, p_opening_image_key text, p_opening_image_hash text, p_opening_reading_approved boolean, p_offline_device_id uuid, p_offline_grant_id uuid, p_offline_number_value text, p_security_deposit_amount numeric, p_security_deposit_company_account_id bigint, p_security_deposit_payment_method text, p_security_deposit_payment_no text, p_security_deposit_reference_no text, p_security_deposit_operation_id uuid) TO service_role;
