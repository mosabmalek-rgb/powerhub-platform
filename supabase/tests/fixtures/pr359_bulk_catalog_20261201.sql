-- Captured read-only from Staging on 2026-12-01; disposable DB only.
DO $guard$ BEGIN IF current_database()<>'company_account_delta_sync_test' THEN RAISE EXCEPTION 'disposable bulk fixture only'; END IF; END $guard$;
CREATE OR REPLACE FUNCTION public.powerhub_bulk_upsert_subscribers(p_tenant_id bigint, p_site_id bigint, p_user_id bigint, p_rows jsonb, p_update_existing boolean, p_quota_limit integer, p_client_operation_id text, p_request_fingerprint text)
 RETURNS TABLE(created jsonb, updated jsonb, failed jsonb, replayed boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  r jsonb;
  n int;
  f text;
  ph text;
  wa text;
  ad text;
  st text;
  req text;
  sid bigint;
  mno text;
  role_name text;
  cnt int;
  made int := 0;
  idx int := 0;
  out_created jsonb := '[]';
  out_updated jsonb := '[]';
  out_failed jsonb := '[]';
  mid bigint;
  v_operation public.offline_sync_operations%rowtype;
  v_response jsonb;
  v_opening_reading numeric;
  v_opening_at timestamptz;
  v_opening_approved boolean;
  v_baseline_id bigint;
  v_feature_policy record;
  v_owner boolean := false;
begin
  if nullif(trim(p_client_operation_id),'') is null then raise exception 'INVALID_OPERATION_ID'; end if;
  if nullif(trim(p_request_fingerprint),'') is null then raise exception 'INVALID_REQUEST_FINGERPRINT'; end if;
  if jsonb_typeof(coalesce(p_rows,'[]')) <> 'array' or jsonb_array_length(p_rows) < 1 or jsonb_array_length(p_rows) > 300 then raise exception 'INVALID_BULK_ROWS'; end if;

  perform pg_advisory_xact_lock(hashtextextended('subscriber-bulk-operation:'||p_user_id||':'||trim(p_client_operation_id),0));

  select * into v_operation
  from public.offline_sync_operations
  where user_id=p_user_id and client_operation_id=trim(p_client_operation_id)
  for update;

  if found then
    if v_operation.operation_type <> 'subscriber_bulk_import'
       or v_operation.request_fingerprint is distinct from p_request_fingerprint
       or v_operation.tenant_id is distinct from p_tenant_id
       or v_operation.site_id is distinct from p_site_id then
      raise exception 'OPERATION_CONFLICT';
    end if;
    v_response := v_operation.response;
    return query select coalesce(v_response->'created','[]'::jsonb),coalesce(v_response->'updated','[]'::jsonb),coalesce(v_response->'failed','[]'::jsonb),true;
    return;
  end if;

  if not exists(select 1 from public.sites where id=p_site_id and tenant_id=p_tenant_id and status <> 'archived') then raise exception 'SITE_OUT_OF_SCOPE'; end if;

  select * into v_feature_policy
  from public.powerhub_resolve_tenant_feature_policy(p_tenant_id, 'subscriber_management');

  if not coalesce(v_feature_policy.eligible, false)
     or not coalesce(v_feature_policy.enabled, false) then
    raise exception 'SUBSCRIBER_FEATURE_DISABLED';
  end if;

  select count(*)::int into cnt from public.subscribers where tenant_id=p_tenant_id and archived_at is null;
  select platform_role into role_name from public.users where id=p_user_id;

  select exists (
    select 1 from public.tenant_members tm
    where tm.tenant_id=p_tenant_id and tm.user_id=p_user_id
      and tm.role='owner' and tm.is_active and tm.membership_status='active'
  ) or exists (
    select 1 from public.users u
    where u.id=p_user_id and u.role='admin' and u.account_status='active'
  ) into v_owner;

  for r in select value from jsonb_array_elements(p_rows) loop
    idx:=idx+1;
    n:=coalesce(nullif(r->>'sourceRow','')::int,idx+1);
    f:=trim(coalesce(r->>'fullName',''));
    ph:=trim(coalesce(r->>'phone',''));
    wa:=nullif(trim(coalesce(r->>'whatsappNumber','')),'');
    ad:=nullif(trim(coalesce(r->>'address','')),'');
    st:=lower(trim(coalesce(r->>'subscriptionType','residential')));
    req:=case when p_update_existing then nullif(upper(trim(coalesce(r->>'subscriberNo',''))),'') else null end;
    v_opening_reading:=nullif(trim(coalesce(r->>'openingReading','')),'')::numeric;
    v_opening_at:=coalesce(nullif(r->>'openingReadingAt','')::timestamptz,now());
    v_opening_approved:=coalesce((r->>'openingReadingApproved')::boolean,false);

    if v_opening_reading is not null and v_opening_reading < 0 then
      out_failed:=out_failed||jsonb_build_array(jsonb_build_object('sourceRow',n,'fullName',f,'reason','القراءة الافتتاحية لا يمكن أن تكون سالبة.'));
      continue;
    end if;
    if v_opening_reading is null and (v_opening_approved or nullif(r->>'openingReadingAt','') is not null) then
      out_failed:=out_failed||jsonb_build_array(jsonb_build_object('sourceRow',n,'fullName',f,'reason','أدخل القراءة الافتتاحية قبل اعتمادها أو تحديد تاريخها.'));
      continue;
    end if;
    -- Opening baselines are approved immediately for authorized bulk subscriber import.
    if length(f)<2 then out_failed:=out_failed||jsonb_build_array(jsonb_build_object('sourceRow',n,'fullName',f,'reason','الاسم الكامل قصير جداً.')); continue; end if;
    if length(ph)<5 then out_failed:=out_failed||jsonb_build_array(jsonb_build_object('sourceRow',n,'fullName',f,'reason','رقم الجوال غير صالح.')); continue; end if;
    if st not in ('residential','commercial','institution','mosque') then out_failed:=out_failed||jsonb_build_array(jsonb_build_object('sourceRow',n,'fullName',f,'reason','نوع الاشتراك غير صالح.')); continue; end if;

    if req is not null then
      select id,subscriber_no into mid,mno from public.subscribers where tenant_id=p_tenant_id and site_id=p_site_id and upper(subscriber_no)=req limit 1;
    else
      select id,subscriber_no into mid,mno from public.subscribers where tenant_id=p_tenant_id and site_id=p_site_id and lower(trim(full_name))=lower(f) and phone=ph limit 1;
    end if;

    if mid is not null then
      if v_opening_reading is not null then
        out_failed:=out_failed||jsonb_build_array(jsonb_build_object('sourceRow',n,'fullName',f,'reason','القراءة الافتتاحية مخصصة للمشترك الجديد فقط؛ لا تُستبدل بها قراءة تاريخية.'));
        continue;
      end if;
      if not p_update_existing then
        out_failed:=out_failed||jsonb_build_array(jsonb_build_object('sourceRow',n,'fullName',f,'reason','يوجد مشترك مطابق؛ فعّل خيار تحديث المشتركين الموجودين.'));
        continue;
      end if;
      update public.subscribers set full_name=f,phone=ph,whatsapp_number=wa,address=ad,subscription_type=st,updated_at=now() where id=mid and tenant_id=p_tenant_id and site_id=p_site_id;
      out_updated:=out_updated||jsonb_build_array(jsonb_build_object('id',mid,'sourceRow',n,'fullName',f,'subscriberNo',mno));
      continue;
    end if;

    if v_feature_policy.effective_limit is not null and cnt+made>=v_feature_policy.effective_limit then
      out_failed:=out_failed||jsonb_build_array(jsonb_build_object('sourceRow',n,'fullName',f,'reason','يتجاوز هذا الصف الحد المتاح للمشتركين في الباقة.'));
      continue;
    end if;

    mno:=format('SUB-%s',lpad(nextval('public.subscriber_global_number_seq')::text,6,'0'));
    insert into public.subscribers(tenant_id,site_id,subscriber_no,full_name,phone,whatsapp_number,address,subscription_type)
    values(p_tenant_id,p_site_id,mno,f,ph,wa,ad,st) returning id into sid;

    if v_opening_reading is not null then
      insert into public.meter_readings(
        tenant_id,subscriber_id,client_operation_id,reading_at,reading_value,previous_reading_value,
        consumption_kwh,capture_method,status,entered_by_user_id,reviewed_by_user_id,
        reviewed_at,notes,is_opening_baseline
      ) values(
        p_tenant_id,sid,format('%s:opening:%s',trim(p_client_operation_id),n),v_opening_at,v_opening_reading,null,0,'manual',
        case when v_opening_approved then 'approved' else 'pending_review' end,
        p_user_id,case when v_opening_approved then p_user_id else null end,
        case when v_opening_approved then now() else null end,
        'قراءة افتتاحية عند الاستيراد الجماعي',true
      ) returning id into v_baseline_id;
    else
      v_baseline_id := null;
    end if;

    insert into public.audit_logs(tenant_id,site_id,user_id,actor_platform_role,entity_type,entity_id,action,after_data)
    values(
      p_tenant_id,p_site_id,p_user_id,role_name,'subscriber',sid::text,'bulk_import_create',
      jsonb_build_object(
        'fullName',f,'phone',ph,'subscriberNo',mno,'sourceRow',n,
        'openingReading',v_opening_reading,'openingReadingId',v_baseline_id,
        'openingReadingApproved',v_opening_approved
      )
    );

    made:=made+1;
    out_created:=out_created||jsonb_build_array(jsonb_build_object(
      'id',sid,'sourceRow',n,'fullName',f,'subscriberNo',mno,
      'openingReadingId',v_baseline_id,
      'openingReadingStatus',case when v_opening_reading is null then null when v_opening_approved then 'approved' else 'pending_review' end
    ));
  end loop;

  insert into public.audit_logs(
    tenant_id,site_id,user_id,actor_platform_role,entity_type,entity_id,action,after_data
  ) values(
    p_tenant_id,p_site_id,p_user_id,role_name,'subscriber_import',
    'bulk-'||gen_random_uuid()::text,'bulk_import',
    jsonb_build_object(
      'requested',jsonb_array_length(p_rows),
      'created',jsonb_array_length(out_created),
      'updated',jsonb_array_length(out_updated),
      'failed',jsonb_array_length(out_failed),
      'updateExisting',p_update_existing,
      'openingReadings',true
    )
  );

  v_response:=jsonb_build_object('created',out_created,'updated',out_updated,'failed',out_failed);
  insert into public.offline_sync_operations(
    tenant_id,site_id,user_id,client_operation_id,operation_type,
    entity_type,entity_id,response,request_fingerprint
  ) values(
    p_tenant_id,p_site_id,p_user_id,trim(p_client_operation_id),
    'subscriber_bulk_import','subscriber_bulk_import',p_site_id,v_response,p_request_fingerprint
  );

  return query select out_created,out_updated,out_failed,false;
end;
$function$
;
REVOKE ALL ON FUNCTION public.powerhub_bulk_upsert_subscribers(bigint,bigint,bigint,jsonb,boolean,integer,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_bulk_upsert_subscribers(bigint,bigint,bigint,jsonb,boolean,integer,text,text) TO service_role;
