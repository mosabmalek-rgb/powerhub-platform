-- Exact disposable-only continuation of the previously verified claim repair.
DO $automation_provenance$
DECLARE
 fn constant oid:='public.powerhub_claim_sms_notification(bigint,bigint)'::regprocedure::oid;
 body text; ddl text; target text; expected text; metadata jsonb;
 anchor constant text:=$a$  select *
  into v_feature_policy
  from public.powerhub_resolve_tenant_feature_policy(v_message.tenant_id, 'sms');
$a$;
 guard constant text:=$g$  -- A retained pre-fence automation message is unresolved custody, even if
  -- a dispatcher or manual retry selects it. No account or quota is taken.
  -- Invoice-issued rows use their distinct database hook, not V2.
  if v_message.event_type='invoice_issued' then
    if v_message.producer_attempt_id is not null then
      raise exception 'SMS_AUTOMATION_PROVENANCE_UNVERIFIED' using errcode='P0001';
    end if;
  elsif v_message.automation_id is not null
     or v_message.producer_attempt_id is not null
     or coalesce(v_message.operation_key,'') like 'automation:%'
     or coalesce(v_message.payload->>'operationKey','') like 'automation:%'
     or v_message.send_type in ('automatic','scheduled') then
    if v_message.producer_attempt_id is null
       or not exists (
         select 1 from public.powerhub_message_automations a
         join public.powerhub_message_automation_runs r
           on (r.tenant_id,r.site_id,r.automation_id)=(a.tenant_id,a.site_id,a.id)
         where a.id=v_message.automation_id and a.tenant_id=v_message.tenant_id and a.site_id=v_site_id
           and (v_message.site_id is null or v_message.site_id=v_site_id)
           and v_message.event_type=(case when a.event_type='subscriber_created' then 'subscriber_reference' else a.event_type end)
           and v_message.send_type in ('automatic','scheduled')
           and r.producer_attempt_id is not null
           and jsonb_typeof(v_message.payload->'occurrenceKey')='string'
           and btrim(v_message.payload->>'occurrenceKey')<>''
           and r.occurrence_key=v_message.payload->>'occurrenceKey'
           and r.started_at is not null and r.started_at<=clock_timestamp()
           and ((r.status='processing' and r.finished_at is null)
                or (r.status in ('completed','failed','skipped') and r.finished_at>=r.started_at
                    and r.finished_at>=v_message.created_at and r.finished_at<=clock_timestamp()))
           and v_message.payload->>'operationKey'=v_message.operation_key
           and v_message.payload->>'automationId'=a.id::text
           and (
             (a.event_type='payment_received' and v_message.payment_id is not null
               and v_message.operation_key=format('automation:%s:payment:%s',a.id,v_message.payment_id)
               and exists (select 1 from public.powerhub_payment_completion_targets_v2 t
                           join public.powerhub_payment_completion_events_v2 e
                             on (e.tenant_id,e.site_id,e.payment_id)=(t.tenant_id,t.site_id,t.payment_id)
                           where (t.tenant_id,t.site_id,t.automation_id,t.payment_id)
                             =(a.tenant_id,a.site_id,a.id,v_message.payment_id)))
             or (a.event_type='invoice_overdue' and v_message.payment_id is null and v_message.invoice_id is not null
               and v_message.operation_key=format('automation:%s:invoice:%s:%s',a.id,v_message.invoice_id,
                 case when v_message.send_type='automatic' and v_message.schedule_type='none' then 'eligible'
                      else v_message.payload->>'occurrenceKey' end))
             or (a.event_type in ('subscriber_created','service_alert') and v_message.invoice_id is null
               and v_message.payment_id is null
               and v_message.operation_key=(case when a.event_type='service_alert'
                 then format('automation:%s:subscriber:%s:occurrence:%s',a.id,v_message.subscriber_id,v_message.payload->>'occurrenceKey')
                 else format('automation:%s:subscriber:%s',a.id,v_message.subscriber_id) end)
               and exists (select 1 from public.subscribers s where s.id=v_message.subscriber_id
                 and s.tenant_id=v_message.tenant_id and s.site_id=v_site_id and s.archived_at is null))
           )
       ) then
      raise exception 'SMS_AUTOMATION_PROVENANCE_UNVERIFIED' using errcode='P0001';
    end if;
  end if;

$g$;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres' OR session_user<>'postgres'
 OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 THEN RAISE EXCEPTION 'CB_A_SMS_AUTOMATION_PROVENANCE_DISPOSABLE_ONLY'; END IF;
 SELECT p.prosrc,pg_get_functiondef(p.oid),to_jsonb(p)-'prosrc' INTO STRICT body,ddl,metadata
 FROM pg_proc p WHERE p.oid=fn AND NOT p.prosecdef AND p.proowner='postgres'::regrole;
 IF encode(sha256(convert_to(body,'UTF8')),'hex')<>'9d8608c733f1a9d1d251ae7faf5f998aca26624d42b228a9fe6644382b5825c5'
 OR cardinality(string_to_array(body,anchor))<>2 OR strpos(body,'where account.tenant_id = v_message.tenant_id' || E'\n  for update;')<=strpos(body,anchor)
 OR NOT has_function_privilege('service_role',fn,'EXECUTE') OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_SMS_AUTOMATION_PROVENANCE_SOURCE_DRIFT'; END IF;
 target:=replace(body,anchor,guard||anchor);
 IF encode(sha256(convert_to(target,'UTF8')),'hex')<>'41fd2c7d80bc3d0c61d28ffafc7e594c1db29823ee19ce4fa13604976574c272' OR cardinality(string_to_array(ddl,body))<>2
 THEN RAISE EXCEPTION 'CB_A_SMS_AUTOMATION_PROVENANCE_TARGET_DRIFT'; END IF;
 expected:=replace(ddl,body,target); EXECUTE expected;
 IF NOT EXISTS(SELECT FROM pg_proc p WHERE p.oid=fn AND p.prosrc=target AND (to_jsonb(p)-'prosrc')=metadata) OR pg_get_functiondef(fn) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_SMS_AUTOMATION_PROVENANCE_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_SMS_AUTOMATION_PROVENANCE_CANDIDATE_APPLIED exact_source=true metadata_unchanged=true disposable_only=true';
END $automation_provenance$;
