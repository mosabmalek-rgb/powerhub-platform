-- Disposable test-only Staging catalog capture, 2026-11-30. NOT a migration.
-- Exact pg_get_functiondef bodies; historical source reconstruction is still open.
-- prosrc MD5: 19d5fe10951323e9a59c4dcc27fed5b4
CREATE OR REPLACE FUNCTION public.powerhub_approve_and_issue_mobile_reading(p_tenant_id bigint, p_site_id bigint, p_user_id bigint, p_reading_id bigint, p_base_version integer, p_due_date timestamp with time zone, p_billing_period text, p_discount_amount numeric DEFAULT 0)
 RETURNS TABLE(invoice_id bigint, invoice_no text, total_amount numeric, notification_ids bigint[], already_processed boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_reading public.meter_readings%rowtype;
  v_subscriber public.subscribers%rowtype;
  v_site public.sites%rowtype;
  v_existing public.invoices%rowtype;
  v_tariff public.tariffs%rowtype;
  v_platform_role text;
  v_version integer;
  v_sequence integer;
  v_invoice_id bigint;
  v_notification_id bigint;
  v_invoice_no text;
  v_energy_amount numeric(14,2);
  v_tax_amount numeric(14,2);
  v_total_amount numeric(14,2);
  v_notification_ids bigint[] := array[]::bigint[];
  v_channel text;
  v_template text;
  v_recipient text;
  v_rendered text;
  v_policy jsonb := '{}'::jsonb;
  v_whatsapp_enabled boolean := true;
  v_sms_enabled boolean := true;
  v_policy_enabled boolean := true;
  v_has_channel boolean := false;
begin
  if p_billing_period !~ '^[0-9]{4}-[0-9]{2}$' then raise exception 'INVALID_BILLING_PERIOD' using errcode='P0001'; end if;
  if p_discount_amount < 0 then raise exception 'INVALID_DISCOUNT' using errcode='P0001'; end if;
  perform pg_advisory_xact_lock(p_reading_id);
  select r.* into v_reading from public.meter_readings r where r.id=p_reading_id and r.tenant_id=p_tenant_id for update;
  if not found then raise exception 'READING_OUT_OF_SCOPE' using errcode='P0001'; end if;
  select s.* into v_subscriber from public.subscribers s where s.id=v_reading.subscriber_id and s.tenant_id=p_tenant_id and s.site_id=p_site_id;
  if not found then raise exception 'READING_OUT_OF_SCOPE' using errcode='P0001'; end if;
  select s.* into v_site from public.sites s where s.id=p_site_id and s.tenant_id=p_tenant_id;
  if not found then raise exception 'SITE_OUT_OF_SCOPE' using errcode='P0001'; end if;
  select i.* into v_existing from public.invoices i where i.reading_id=p_reading_id limit 1;
  if found and v_reading.status='approved' then return query select v_existing.id,v_existing.invoice_no,v_existing.total_amount,array[]::bigint[],true; return; end if;
  if v_reading.status <> 'pending_review' then raise exception 'READING_NOT_PENDING' using errcode='P0001'; end if;
  if v_reading.version_no <> p_base_version then raise exception 'READING_VERSION_CONFLICT' using errcode='P0001'; end if;
  update public.meter_readings set status='approved',reviewed_by_user_id=p_user_id,reviewed_at=now(),version_no=version_no+1 where id=p_reading_id and status='pending_review' and version_no=p_base_version returning version_no into v_version;
  if v_version is null then raise exception 'READING_VERSION_CONFLICT' using errcode='P0001'; end if;
  if exists(select 1 from public.financial_settlements where tenant_id=p_tenant_id and site_id=p_site_id and status='locked' and period_start <= now() and period_end >= now()) then raise exception 'FINANCIAL_PERIOD_LOCKED' using errcode='P0001'; end if;
  select t.* into v_tariff from public.tariffs t where t.tenant_id=p_tenant_id and t.site_id=p_site_id and t.is_active=true order by t.effective_from desc limit 1;
  if not found then raise exception 'TARIFF_NOT_FOUND' using errcode='P0001'; end if;
  perform pg_advisory_xact_lock(p_site_id::integer,hashtext(p_billing_period));
  select count(*)::integer+1 into v_sequence from public.invoices where site_id=p_site_id;
  v_invoice_no:=format('PH-%s-%s-%s',upper(regexp_replace(v_site.code,'[^A-Za-z0-9]','','g')),replace(p_billing_period,'-',''),lpad(v_sequence::text,5,'0'));
  v_energy_amount:=round(coalesce(v_reading.consumption_kwh,0)*v_tariff.price_per_kwh,2);
  v_tax_amount:=round((v_energy_amount+v_tariff.fixed_fee)*(v_tariff.tax_rate/100),2);
  v_total_amount:=greatest(0,round(v_energy_amount+v_tariff.fixed_fee+v_tax_amount-p_discount_amount,2));
  perform set_config('powerhub.invoice_notification_handled_by_rpc', 'true', true);

perform set_config('powerhub.invoice_notification_handled_by_rpc', 'true', true);
select issued.invoice_id, issued.invoice_no, issued.total_amount
into v_invoice_id, v_invoice_no, v_total_amount
from public.powerhub_issue_invoice_from_reading(
  p_tenant_id,
  p_site_id,
  p_user_id,
  p_reading_id,
  v_tariff.id,
  p_billing_period,
  p_due_date,
  p_discount_amount,
  null
) as issued;
perform set_config('powerhub.invoice_notification_handled_by_rpc', 'false', true);
v_notification_id := public.powerhub_enqueue_invoice_sms(p_tenant_id, p_site_id, v_invoice_id);
if v_notification_id is not null then
  v_notification_ids := array_append(v_notification_ids, v_notification_id);
  v_has_channel := true;
end if;
select platform_role into v_platform_role from public.users where id=p_user_id;
  insert into public.audit_logs(tenant_id,site_id,user_id,actor_platform_role,entity_type,entity_id,action,after_data) values(p_tenant_id,p_site_id,p_user_id,v_platform_role,'meter_reading',p_reading_id::text,'approve',jsonb_build_object('status','approved','versionNo',v_version));
  
  select coalesce(ps.value,'{}'::jsonb),coalesce(ps.is_enabled,true) into v_policy,v_policy_enabled from public.platform_settings ps where ps.setting_key='invoice_delivery_channels' limit 1;
  v_whatsapp_enabled:=coalesce((v_policy->>'whatsappEnabled')::boolean,true);
  v_sms_enabled:=coalesce((v_policy->>'smsEnabled')::boolean,true);
  for v_channel in select distinct c.channel from public.tenant_messaging_configurations c where c.tenant_id=p_tenant_id and c.is_active=true and v_policy_enabled and ((c.channel='whatsapp' and v_whatsapp_enabled) or (c.channel='sms' and v_sms_enabled)) loop
    v_has_channel:=true;
    v_recipient:=case when v_channel='whatsapp' then coalesce(v_subscriber.whatsapp_number,v_subscriber.phone) else v_subscriber.phone end;
    if v_channel = 'sms' then continue; end if;
    select t.body into v_template from public.tenant_invoice_message_templates t where t.tenant_id=p_tenant_id and t.channel=v_channel and t.event_type='invoice_issued' and t.is_active=true order by t.updated_at desc limit 1;
    if v_template is null then v_template:=case when v_channel='whatsapp' then 'مرحباً {{subscriber_name}}، صدرت فاتورتك رقم {{invoice_no}} عن فترة {{billing_period}} بإجمالي {{total_amount}}. تاريخ الاستحقاق: {{due_date}}.' else 'PowerHub: {{subscriber_name}}، فاتورتك {{invoice_no}} للفترة {{billing_period}} بقيمة {{total_amount}}. الاستحقاق: {{due_date}}.' end; end if;
    v_rendered:=replace(replace(replace(replace(replace(v_template,'{{subscriber_name}}',coalesce(v_subscriber.full_name,'')),'{{invoice_no}}',v_invoice_no),'{{billing_period}}',p_billing_period),'{{total_amount}}',public.powerhub_format_message_amount(p_tenant_id, p_site_id, v_total_amount)),'{{due_date}}',to_char(p_due_date at time zone 'Asia/Gaza','DD/MM/YYYY'));
v_rendered:=replace(v_rendered,'{{previous_reading}}',coalesce(v_reading.previous_reading_value::text,''));
v_rendered:=replace(v_rendered,'{{current_reading}}',coalesce(v_reading.reading_value::text,''));
v_rendered:=replace(v_rendered,'{{consumption_kwh}}',coalesce(v_reading.consumption_kwh::text,''));
    v_rendered := replace(v_rendered, '{{total_balance}}', coalesce((select public.powerhub_format_message_amount(p_tenant_id, p_site_id, sum(i.balance_due)) from public.invoices i where i.tenant_id=p_tenant_id and i.site_id=p_site_id and i.subscriber_id=v_subscriber.id and i.status in ('issued','partially_paid','overdue') and i.balance_due>0), '0.0'));
    v_rendered := replace(v_rendered, '{{balance_due}}', public.powerhub_format_message_amount(p_tenant_id, p_site_id, v_total_amount));


    insert into public.notification_messages(tenant_id,invoice_id,subscriber_id,channel,event_type,recipient,status,payload) values(p_tenant_id,v_invoice_id,v_subscriber.id,v_channel,'invoice_issued',v_recipient,'pending',jsonb_build_object('invoiceNo',v_invoice_no,'billingPeriod',p_billing_period,'totalAmount',v_total_amount,'renderedText',v_rendered)) returning id into v_notification_id;
    v_notification_ids:=array_append(v_notification_ids,v_notification_id);
  end loop;
  if not v_has_channel and v_policy_enabled and v_whatsapp_enabled then
    v_rendered:=format('مرحباً %s، صدرت فاتورتك رقم %s عن فترة %s بإجمالي %s. تاريخ الاستحقاق: %s.',coalesce(v_subscriber.full_name,''),v_invoice_no,p_billing_period,v_total_amount,to_char(p_due_date at time zone 'Asia/Gaza','DD/MM/YYYY'));
    insert into public.notification_messages(tenant_id,invoice_id,subscriber_id,channel,event_type,recipient,status,payload) values(p_tenant_id,v_invoice_id,v_subscriber.id,'whatsapp','invoice_issued',coalesce(v_subscriber.whatsapp_number,v_subscriber.phone),'pending',jsonb_build_object('invoiceNo',v_invoice_no,'billingPeriod',p_billing_period,'totalAmount',v_total_amount,'renderedText',v_rendered)) returning id into v_notification_id;
    v_notification_ids:=array_append(v_notification_ids,v_notification_id);
  end if;
  return query select v_invoice_id,v_invoice_no,v_total_amount,v_notification_ids,false;
end;$function$;
REVOKE ALL ON FUNCTION public.powerhub_approve_and_issue_mobile_reading(bigint,bigint,bigint,bigint,integer,timestamp with time zone,text,numeric) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_approve_and_issue_mobile_reading(bigint,bigint,bigint,bigint,integer,timestamp with time zone,text,numeric) TO service_role;

-- prosrc MD5: e0e579202ebf09edafb307105d734314
CREATE OR REPLACE FUNCTION public.powerhub_enqueue_invoice_sms(p_tenant_id bigint, p_site_id bigint, p_invoice_id bigint)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_invoice public.invoices%rowtype;
  v_subscriber public.subscribers%rowtype;
  v_automation public.powerhub_message_automations%rowtype;
  v_template public.powerhub_message_templates%rowtype;
  v_legacy_template text;
  v_sms_enabled boolean := false;
  v_auto_enabled boolean := false;
  v_invoice_style text := 'details';
  v_rendered_text text;
  v_schedule_mode text := 'immediate';
  v_anchor_at timestamptz;
  v_scheduled_at timestamptz;
  v_send_type text := 'automatic';
  v_share_token text;
  v_invoice_link text;
  v_portal_link text;
  v_portal_code text;
  v_actor_user_id bigint;
  v_base_url text;
  v_notification_id bigint;
  v_has_automation boolean := false;
  v_automation_id bigint;
begin
  perform pg_advisory_xact_lock(hashtextextended(format('powerhub:invoice-sms:%s:%s', p_tenant_id, p_invoice_id), 0));

  select * into v_invoice
  from public.invoices
  where id = p_invoice_id and tenant_id = p_tenant_id and site_id = p_site_id;
  if not found then return null; end if;

  select n.id into v_notification_id
  from public.notification_messages n
  where n.tenant_id = p_tenant_id and n.invoice_id = p_invoice_id
    and n.channel = 'sms' and n.event_type = 'invoice_issued'
  order by n.id limit 1;
  if v_notification_id is not null then return v_notification_id; end if;

  select * into v_subscriber
  from public.subscribers
  where id = v_invoice.subscriber_id and tenant_id = p_tenant_id and site_id = p_site_id;
  if not found then return null; end if;

  select is_enabled and coalesce((value->>'smsEnabled')::boolean, true)
  into v_sms_enabled
  from public.platform_settings where setting_key = 'invoice_delivery_channels';
  if coalesce(v_sms_enabled, false) is not true then return null; end if;

  select coalesce(c.invoice_message_style, 'details')
  into v_invoice_style
  from public.tenant_messaging_configurations c
  where c.tenant_id = p_tenant_id and c.channel = 'sms' limit 1;
  v_invoice_style := coalesce(v_invoice_style, 'details');

  select * into v_automation
  from public.powerhub_message_automations a
  where a.tenant_id = p_tenant_id and a.site_id = p_site_id and a.event_type = 'invoice_issued'
  order by (a.archived_at is null) desc, a.updated_at desc, a.id desc
  limit 1;
  v_has_automation := found;

  if v_has_automation then
    if v_automation.archived_at is not null or v_automation.enabled is not true then return null; end if;
    v_automation_id := v_automation.id;
    select * into v_template
    from public.powerhub_message_templates t
    where t.id = v_automation.template_id and t.tenant_id = p_tenant_id
      and t.channel = 'sms' and t.event_type = 'invoice_issued';
    if not found or v_template.is_active is not true then return null; end if;
    v_rendered_text := v_template.body;
    if v_automation.send_type = 'scheduled'
       and v_automation.schedule_type in ('weekly','every_10_days','every_15_days','monthly')
       and v_automation.schedule_anchor_at is not null then
      v_schedule_mode := v_automation.schedule_type;
      v_anchor_at := v_automation.schedule_anchor_at;
      v_send_type := 'scheduled';
    else
      v_schedule_mode := 'immediate';
      v_anchor_at := null;
      v_send_type := 'automatic';
    end if;
  else
    select coalesce(c.auto_send_after_approval, false),
           coalesce(c.invoice_sms_schedule_mode, 'immediate'),
           c.invoice_sms_schedule_anchor_at,
           coalesce(c.invoice_message_style, 'details')
    into v_auto_enabled, v_schedule_mode, v_anchor_at, v_invoice_style
    from public.tenant_messaging_configurations c
    where c.tenant_id = p_tenant_id and c.channel = 'sms' limit 1;
    if coalesce(v_auto_enabled, false) is not true then return null; end if;
    select * into v_template
    from public.powerhub_message_templates t
    where t.tenant_id = p_tenant_id and t.channel = 'sms' and t.event_type = 'invoice_issued'
    order by t.updated_at desc, t.id desc limit 1;
    if v_template.id is null then
      select t.body into v_legacy_template
      from public.tenant_invoice_message_templates t
      where t.tenant_id = p_tenant_id and t.channel = 'sms'
        and t.event_type = 'invoice_issued' and t.is_active
      order by t.updated_at desc, t.id desc limit 1;
      v_rendered_text := coalesce(v_legacy_template, 'PowerHub: {{subscriber_name}}، فاتورتك {{invoice_no}} للفترة {{billing_period}} بقيمة {{total_amount}}. الاستحقاق: {{due_date}}.');
    elsif v_template.is_active is not true then
      return null;
    else
      v_rendered_text := v_template.body;
    end if;
    v_send_type := 'automatic';
  end if;

  v_invoice_style := coalesce(v_invoice_style, 'details');
  v_scheduled_at := public.powerhub_invoice_sms_next_schedule(v_invoice.created_at, v_schedule_mode, v_anchor_at);

  if position('{{invoice_link}}' in v_rendered_text) > 0 or v_invoice_style = 'portal_link' then
    v_base_url := public.powerhub_public_base_url();
    select u.id into v_actor_user_id
    from public.users u
    where u.account_status = 'active' and u.platform_role in ('platform_owner','platform_admin')
    order by u.id limit 1;
    if v_actor_user_id is null then raise exception 'NO_PLATFORM_AUTOMATION_ACTOR' using errcode = 'P0001'; end if;
    v_share_token := translate(encode(gen_random_bytes(24), 'base64'), '+/', '-_');
    perform 1 from public.powerhub_create_invoice_share_link(
      p_tenant_id, p_site_id, v_actor_user_id, v_invoice.id,
      encode(digest(v_share_token, 'sha256'), 'hex'), left(v_share_token, 8), null
    );
    v_invoice_link := v_base_url || '/invoice/' || v_share_token;
  end if;

  select p.portal_code into v_portal_code
  from public.site_portal_settings p
  where p.tenant_id = p_tenant_id and p.site_id = p_site_id limit 1;
  if v_portal_code is not null then
    v_base_url := coalesce(v_base_url, public.powerhub_public_base_url());
    v_portal_link := v_base_url || '/portal?g=' || v_portal_code;
  else
    v_portal_link := '';
  end if;

  if v_invoice_style = 'portal_link' and position('{{invoice_link}}' in v_rendered_text) = 0 then
    v_rendered_text := rtrim(v_rendered_text) || ' رابط الفاتورة: {{invoice_link}}';
  end if;

  v_rendered_text := replace(v_rendered_text, '{{subscriber_name}}', coalesce(v_subscriber.full_name, ''));
  v_rendered_text := replace(v_rendered_text, '{{subscriber_no}}', coalesce(v_subscriber.subscriber_no, ''));
  v_rendered_text := replace(v_rendered_text, '{{invoice_no}}', coalesce(v_invoice.invoice_no, ''));
  v_rendered_text := replace(v_rendered_text, '{{billing_period}}', coalesce(v_invoice.billing_period, ''));
  v_rendered_text := replace(v_rendered_text, '{{total_amount}}', public.powerhub_format_message_amount(p_tenant_id, p_site_id, v_invoice.total_amount));
  v_rendered_text := replace(v_rendered_text, '{{balance_due}}', public.powerhub_format_message_amount(p_tenant_id, p_site_id, v_invoice.balance_due));
  v_rendered_text := replace(v_rendered_text, '{{previous_reading}}', coalesce(v_invoice.previous_reading::text, ''));
  v_rendered_text := replace(v_rendered_text, '{{current_reading}}', coalesce(v_invoice.current_reading::text, ''));
  v_rendered_text := replace(v_rendered_text, '{{consumption_kwh}}', coalesce(v_invoice.consumption_kwh::text, ''));
  v_rendered_text := replace(v_rendered_text, '{{total_balance}}', public.powerhub_format_message_amount(
    p_tenant_id,
    p_site_id,
    coalesce((
      select sum(i.balance_due)
      from public.invoices i
      where i.tenant_id = p_tenant_id
        and i.site_id = p_site_id
        and i.subscriber_id = v_invoice.subscriber_id
        and i.status in ('issued','partially_paid','overdue')
        and i.balance_due > 0
    ), 0)
  ));
  v_rendered_text := replace(v_rendered_text, '{{due_date}}', to_char(v_invoice.due_date at time zone 'Asia/Gaza', 'YYYY-MM-DD'));
  v_rendered_text := replace(v_rendered_text, '{{invoice_link}}', coalesce(v_invoice_link, ''));
  v_rendered_text := replace(v_rendered_text, '{{portal_link}}', coalesce(v_portal_link, ''));

  insert into public.notification_messages(
    tenant_id, invoice_id, subscriber_id, channel, event_type, recipient, status,
    scheduled_at, send_type, schedule_type, template_id, automation_id, payload, operation_key
  ) values (
    p_tenant_id, v_invoice.id, v_invoice.subscriber_id, 'sms', 'invoice_issued',
    coalesce(v_subscriber.phone, ''), 'pending', v_scheduled_at, v_send_type,
    case when v_schedule_mode = 'immediate' then 'none' else v_schedule_mode end,
    nullif(v_template.id, 0), v_automation_id,
    jsonb_build_object('invoiceNo', v_invoice.invoice_no, 'billingPeriod', v_invoice.billing_period,
      'totalAmount', v_invoice.total_amount, 'renderedText', v_rendered_text, 'invoiceLink', v_invoice_link,
      'portalLink', v_portal_link, 'queuedBy', 'invoice_issue', 'scheduleMode', v_schedule_mode,
      'scheduledAt', v_scheduled_at, 'automationId', v_automation_id,
      'operationKey', format('invoice:%s:invoice_issued', v_invoice.id)),
    format('invoice:%s:invoice_issued', v_invoice.id)
  )
  on conflict (tenant_id, operation_key) do nothing
  returning id into v_notification_id;

  if v_notification_id is null then
    select n.id into v_notification_id from public.notification_messages n
    where n.tenant_id = p_tenant_id and n.invoice_id = p_invoice_id
      and n.channel = 'sms' and n.event_type = 'invoice_issued'
    order by n.id limit 1;
  end if;
  return v_notification_id;
end;
$function$;
REVOKE ALL ON FUNCTION public.powerhub_enqueue_invoice_sms(bigint,bigint,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_enqueue_invoice_sms(bigint,bigint,bigint) TO service_role;

-- prosrc MD5: 1e2ea13b803b0c8fe9ca3d7f63cb753b
CREATE OR REPLACE FUNCTION public.powerhub_format_message_amount(p_tenant_id bigint, p_site_id bigint, p_amount numeric)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select case
    when p_amount is null then ''
    when exists (
      select 1
      from public.site_billing_policies p
      where p.tenant_id = p_tenant_id
        and p.site_id = p_site_id
        and (
          coalesce(p.automatic_fraction_discount_enabled, false)
          or coalesce(p.fraction_carry_enabled, false)
        )
    ) then trunc(p_amount, 0)::text
    else round(p_amount, 1)::text
  end;
$function$;
REVOKE ALL ON FUNCTION public.powerhub_format_message_amount(bigint,bigint,numeric) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_format_message_amount(bigint,bigint,numeric) TO service_role;

-- prosrc MD5: 77568dbde135045051665cdba9c9f8ec
CREATE OR REPLACE FUNCTION public.powerhub_invoice_sms_next_schedule(p_created_at timestamp with time zone, p_mode text, p_anchor_at timestamp with time zone)
 RETURNS timestamp with time zone
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  v_anchor timestamptz := coalesce(p_anchor_at, p_created_at);
  v_created_local timestamp;
  v_anchor_local timestamp;
  v_candidate_local timestamp;
  v_anchor_time interval;
  v_steps bigint;
  v_cycle_days integer;
  v_anchor_day integer;
  v_anchor_dow integer;
  v_month_start_local timestamp;
  v_next_month_start_local timestamp;
  v_last_day integer;
begin
  if p_mode = 'immediate' or p_anchor_at is null then return p_created_at; end if;

  v_created_local := p_created_at at time zone 'Asia/Gaza';
  v_anchor_local := p_anchor_at at time zone 'Asia/Gaza';
  v_anchor_time := v_anchor_local - date_trunc('day', v_anchor_local);

  if p_mode = 'monthly' then
    v_anchor_day := extract(day from v_anchor_local)::integer;
    v_month_start_local := date_trunc('month', v_anchor_local);
    loop
      v_next_month_start_local := v_month_start_local + interval '1 month';
      v_last_day := extract(day from (v_next_month_start_local - interval '1 day'))::integer;
      v_candidate_local := v_month_start_local
        + make_interval(days => least(v_anchor_day, v_last_day) - 1)
        + v_anchor_time;
      exit when v_candidate_local >= v_created_local;
      v_month_start_local := v_next_month_start_local;
    end loop;
    return v_candidate_local at time zone 'Asia/Gaza';
  end if;

  if p_mode = 'weekly' then
    v_anchor_dow := extract(dow from v_anchor_local)::integer;
    v_candidate_local := date_trunc('day', v_created_local)
      + make_interval(days => mod(v_anchor_dow - extract(dow from v_created_local)::integer + 7, 7))
      + v_anchor_time;
    if v_candidate_local < v_created_local then
      v_candidate_local := v_candidate_local + interval '7 days';
    end if;
    return v_candidate_local at time zone 'Asia/Gaza';
  end if;

  if p_mode = 'every_10_days' then v_cycle_days := 10;
  elsif p_mode = 'every_15_days' then v_cycle_days := 15;
  else return p_created_at;
  end if;

  v_steps := greatest(0, ceil(extract(epoch from (v_created_local - v_anchor_local)) / 86400 / v_cycle_days)::bigint);
  v_candidate_local := v_anchor_local + make_interval(days => (v_steps * v_cycle_days)::integer);
  return v_candidate_local at time zone 'Asia/Gaza';
end;
$function$;
REVOKE ALL ON FUNCTION public.powerhub_invoice_sms_next_schedule(timestamp with time zone,text,timestamp with time zone) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_invoice_sms_next_schedule(timestamp with time zone,text,timestamp with time zone) TO service_role;
