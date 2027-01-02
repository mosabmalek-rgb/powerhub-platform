-- Second rollback-only candidate overlay. Must run after first lease fence.
DO $custody_patch$
DECLARE
 fn oid; source text; ddl text; expected text; target text; metadata jsonb;
 pin text; next_pin text; previous text; replacement text;
 isolation_guard constant text := $rc$  if current_setting('transaction_isolation') is distinct from 'read committed' then
    raise exception 'TWEETSMS_CUSTODY_READ_COMMITTED_REQUIRED' using errcode='25001';
  end if;
$rc$;
 old_guard constant text := $g$  if v_account.sms_dispatch_lease_until > now() then
    raise exception 'TWEETSMS_DISPATCH_LEASE_ACTIVE' using errcode = 'P0001';
  end if;
$g$;
 new_guard constant text := $g$  if v_account.sms_dispatch_lease_until > clock_timestamp() or exists (
    select 1 from public.notification_messages m
    where m.tenant_id=p_tenant_id and m.channel='sms' and m.status in ('processing','needs_review')
      and m.provider_request_started_at is not null
  ) then
    raise exception 'TWEETSMS_DISPATCH_LEASE_ACTIVE' using errcode = 'P0001';
  end if;
$g$;
 old_mark constant text := $m$  if not exists (
    select 1 from public.tenant_tweetsms_accounts a
    where a.tenant_id=v_message.tenant_id
      and a.sms_dispatch_lease_notification_id=v_message.id
      and a.sms_dispatch_lease_until>now()
  ) then raise exception 'SMS_DISPATCH_LEASE_LOST' using errcode='P0001'; end if;$m$;
 new_mark constant text := $m$  select a.* into v_account from public.tenant_tweetsms_accounts a
  where a.tenant_id=v_message.tenant_id for update;
  if not found or v_account.sms_dispatch_lease_notification_id is distinct from v_message.id
     or v_account.sms_dispatch_lease_until is null or v_account.sms_dispatch_lease_until<=clock_timestamp()
  then raise exception 'SMS_DISPATCH_LEASE_LOST' using errcode='P0001'; end if;$m$;
 old_decl constant text := E'  v_message public.notification_messages%rowtype;\n';
 new_decl constant text := E'  v_message public.notification_messages%rowtype;\n  v_account public.tenant_tweetsms_accounts%rowtype;\n';
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_DISPOSABLE_ONLY'; END IF;
 FOR fn,pin,next_pin IN
  SELECT 'public.powerhub_save_tenant_tweetsms_account(bigint,bigint,text,text,text,text,integer,boolean)'::regprocedure::oid,
    '18900b2ee4314268a3957e95ad74622de1458f389ca4cbb3e61341653693097f',
    '5d5a087d351c4b0b4ed18b249c234dff210edfcde7c41e7d1574bda53cbd2b57'
  UNION ALL
  SELECT 'public.powerhub_record_tenant_tweetsms_test(bigint,bigint,timestamptz,boolean,integer,text)'::regprocedure::oid,
    'c9de9e4e8f6b9d15f214a43544056e0336a8fba9a4e0a20aa8111da51cfaee01',
    'dec180378bdc59d24634ed4a7e2802f3d549c70f455ce2b8444eacd713ce59a0'
  UNION ALL
  SELECT 'public.powerhub_mark_sms_provider_request_started(bigint,bigint,integer)'::regprocedure::oid,
    '8ef50815d354878d3b14b9d0bb7eb407e210b643c2bd3aae21293fa1e332d43b',
    'd5cc5d4c4351812c13919875e4f1bff61cf7c9394b4e7a1cc647746207d677f3'
  UNION ALL
  SELECT 'public.powerhub_resolve_sms_needs_review(bigint,bigint,text,text)'::regprocedure::oid,
    'c18e9c0dce396e605ce56c9d2ceed2e58aa4705a38156ca1f403d0ee54bed293',
    'bc478bae6500cc2107b4a75ec4088c920df788b6aceb6fc470142777b1febdb5'
 LOOP
  SELECT p.prosrc,pg_get_functiondef(p.oid),to_jsonb(p)-'prosrc'
    INTO STRICT source,ddl,metadata FROM pg_proc p
    WHERE p.oid=fn AND NOT p.prosecdef AND p.proowner='postgres'::regrole;
  IF encode(sha256(convert_to(source,'UTF8')),'hex')<>pin
      OR NOT has_function_privilege('service_role',fn,'EXECUTE')
      OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
  THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_SOURCE_DRIFT: %',fn::regprocedure; END IF;
  IF fn='public.powerhub_resolve_sms_needs_review(bigint,bigint,text,text)'::regprocedure::oid THEN
   -- The real restored RPC raised 42702 from OUT parameter/column ambiguity
   -- at RETURNING. Qualify only the existing update/return columns; retain
   -- status, authorization, audit and lock semantics unchanged.
   IF cardinality(string_to_array(source,E'  update public.notification_messages\n'))<>2
    OR cardinality(string_to_array(source,E'  where id = v_message.id\n  returning id,status,provider_message_id,attempts'))<>2
   THEN RAISE EXCEPTION 'CB_A_SMS_REVIEW_RESOLUTION_SOURCE_DRIFT'; END IF;
   target:=replace(replace(source,E'  update public.notification_messages\n',E'  update public.notification_messages as msg\n'),
     E'  where id = v_message.id\n  returning id,status,provider_message_id,attempts',
     E'  where msg.id = v_message.id\n  returning msg.id,msg.status,msg.provider_message_id,msg.attempts');
  ELSIF fn='public.powerhub_mark_sms_provider_request_started(bigint,bigint,integer)'::regprocedure::oid THEN
   IF cardinality(string_to_array(source,old_mark))<>2 OR cardinality(string_to_array(source,old_decl))<>2
      OR cardinality(string_to_array(source,E'begin\n'))<>2
   THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_MARK_DRIFT'; END IF;
   target:=replace(replace(replace(source,old_decl,new_decl),E'begin\n',E'begin\n'||isolation_guard),old_mark,new_mark);
  ELSE
   IF cardinality(string_to_array(source,old_guard))<>2 OR strpos(source,'for update;')>=strpos(source,old_guard)
     OR strpos(source,'for update;')=0
   THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_CONFIG_DRIFT'; END IF;
   IF fn='public.powerhub_save_tenant_tweetsms_account(bigint,bigint,text,text,text,text,integer,boolean)'::regprocedure::oid THEN
    previous:=E'  v_exists := found;\n  if v_exists then\n'||old_guard;
    replacement:=E'  v_exists := found;\n'||isolation_guard||new_guard||E'  if v_exists then\n';
    IF cardinality(string_to_array(source,previous))<>2 THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_SAVE_DRIFT'; END IF;
    target:=replace(source,previous,replacement);
   ELSE
    target:=replace(source,old_guard,isolation_guard||new_guard);
   END IF;
  END IF;
  IF encode(sha256(convert_to(target,'UTF8')),'hex')<>next_pin
   OR cardinality(string_to_array(ddl,source))<>2
  THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_TARGET_DRIFT'; END IF;
  expected:=replace(ddl,source,target);
  EXECUTE expected;
  IF NOT EXISTS(SELECT 1 FROM pg_proc p WHERE p.oid=fn AND p.prosrc=target AND (to_jsonb(p)-'prosrc')=metadata)
   OR pg_get_functiondef(fn) IS DISTINCT FROM expected
  THEN RAISE EXCEPTION 'CB_A_SMS_STARTED_CUSTODY_METADATA_DRIFT'; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_SMS_STARTED_CONFIG_CUSTODY_CANDIDATE_APPLIED exact_source=true metadata_unchanged=true read_committed_required=true disposable_only=true';
END $custody_patch$;
