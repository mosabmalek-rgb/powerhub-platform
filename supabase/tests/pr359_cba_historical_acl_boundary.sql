-- Read-only effective privilege assertions. RLS does not guard TRUNCATE.
DO $boundary$
DECLARE rel text; sig text; role_name text; privilege_name text; oid_value oid;
BEGIN
 FOREACH rel IN ARRAY ARRAY['public.invoice_share_links',
 'public.messaging_schedule_runs',
 'public.notification_messages',
 'public.platform_settings',
 'public.platform_sms_fallback_providers',
 'public.platform_tweetsms_accounts',
 'public.platform_tweetsms_balance_alerts',
 'public.tenant_invoice_message_templates',
 'public.tenant_payment_receipt_message_templates',
 'public.tenant_tweetsms_accounts'] LOOP
  oid_value:=to_regclass(rel);
  IF oid_value IS NULL OR NOT EXISTS (SELECT 1 FROM pg_class WHERE oid=oid_value AND relkind='r' AND relrowsecurity AND pg_get_userbyid(relowner)='postgres') THEN
   RAISE EXCEPTION 'CB-A ACL missing or changed RLS/owner: %',rel;
  END IF;
  FOREACH role_name IN ARRAY ARRAY['anon','authenticated'] LOOP
   FOREACH privilege_name IN ARRAY ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN'] LOOP
    IF has_table_privilege(role_name,oid_value,privilege_name) THEN
     RAISE EXCEPTION 'CB-A ACL unexpected effective privilege: % % %',rel,role_name,privilege_name;
    END IF;
   END LOOP;
   FOREACH privilege_name IN ARRAY ARRAY['SELECT','INSERT','UPDATE','REFERENCES'] LOOP
    IF has_any_column_privilege(role_name,oid_value,privilege_name) THEN
     RAISE EXCEPTION 'CB-A ACL unexpected effective column privilege: % % %',rel,role_name,privilege_name;
    END IF;
   END LOOP;
  END LOOP;
  FOREACH privilege_name IN ARRAY ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN'] LOOP
   IF NOT has_table_privilege('service_role',oid_value,privilege_name) THEN
    RAISE EXCEPTION 'CB-A ACL service privilege lost: % %',rel,privilege_name;
   END IF;
  END LOOP;
 END LOOP;
 FOREACH sig IN ARRAY ARRAY['public.powerhub_create_generator(bigint,bigint,bigint,text,text,text,numeric,text,text)',
 'public.powerhub_update_generator(bigint,bigint,bigint,bigint,text,numeric,numeric,numeric,text,timestamp with time zone,text)'] LOOP
  oid_value:=to_regprocedure(sig);
  IF oid_value IS NULL OR NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid=oid_value AND NOT prosecdef AND pg_get_userbyid(proowner)='postgres') THEN
   RAISE EXCEPTION 'CB-A ACL missing or changed generator writer: %',sig;
  END IF;
  IF has_function_privilege('anon',oid_value,'EXECUTE') OR has_function_privilege('authenticated',oid_value,'EXECUTE') OR NOT has_function_privilege('service_role',oid_value,'EXECUTE') THEN
   RAISE EXCEPTION 'CB-A ACL generator writer boundary changed: %',sig;
  END IF;
 END LOOP;
 -- Preserve the deliberately more restrictive sequence from the October hardening.
 oid_value:=to_regclass('public.tenant_sms_recharge_ledger_id_seq');
 IF oid_value IS NULL OR NOT EXISTS(SELECT 1 FROM pg_class WHERE oid=oid_value AND relkind='S' AND pg_get_userbyid(relowner)='postgres') THEN
  RAISE EXCEPTION 'CB-A recharge sequence missing or changed owner';
 END IF;
 FOREACH privilege_name IN ARRAY ARRAY['SELECT','UPDATE','USAGE'] LOOP
  IF has_sequence_privilege('anon',oid_value,privilege_name) OR has_sequence_privilege('authenticated',oid_value,privilege_name)
     OR NOT has_sequence_privilege('service_role',oid_value,privilege_name) THEN
   RAISE EXCEPTION 'CB-A recharge sequence privilege boundary changed: %',privilege_name;
  END IF;
 END LOOP;
 oid_value:=to_regprocedure('public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamp with time zone,timestamp with time zone,boolean)');
 IF oid_value IS NULL OR NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=oid_value AND NOT prosecdef AND pg_get_userbyid(proowner)='postgres'
  AND proallargtypes IS NOT NULL AND proargnames @> ARRAY['archived_at','replayed']::text[]) OR
  has_function_privilege('anon',oid_value,'EXECUTE') OR has_function_privilege('authenticated',oid_value,'EXECUTE') OR
  NOT has_function_privilege('service_role',oid_value,'EXECUTE') THEN
  RAISE EXCEPTION 'CB-A staff status invoker or adopted contract boundary changed';
 END IF;
 -- New-candidate functions: assert no browser EXECUTE, including inherited rights.
 FOREACH sig IN ARRAY ARRAY['public.powerhub_create_generator_owner(integer,character varying,character varying,character varying,character varying,text,character varying,character varying,character varying,character varying,character varying,integer,character varying,character varying,character varying,character varying,character varying,numeric,character varying,character varying,character varying,character varying,timestamp without time zone,boolean,text)',
 'public.powerhub_publish_due_platform_announcements()',
 'private.powerhub_create_profile_for_auth_user()'] LOOP
  oid_value:=to_regprocedure(sig);
  IF oid_value IS NULL OR NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid=oid_value AND prosecdef AND pg_get_userbyid(proowner)='postgres')
   OR has_function_privilege('anon',oid_value,'EXECUTE') OR has_function_privilege('authenticated',oid_value,'EXECUTE') THEN
   RAISE EXCEPTION 'CB-A new candidate function boundary changed: %',sig;
  END IF;
  IF sig NOT LIKE 'private.%' AND NOT has_function_privilege('service_role',oid_value,'EXECUTE') THEN
   RAISE EXCEPTION 'CB-A service execution lost: %',sig;
  END IF;
 END LOOP;
 IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid=to_regprocedure('private.powerhub_create_profile_for_auth_user()') AND prorettype='pg_catalog.trigger'::regtype) THEN
  RAISE EXCEPTION 'CB-A auth profile trigger contract changed';
 END IF;
 -- Verify the whole exposed application-table boundary; RLS cannot constrain TRUNCATE/TRIGGER.
 FOR rel IN SELECT format('%I.%I',n.nspname,c.relname) FROM pg_class c
  JOIN pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname='public' AND c.relkind IN ('r','p') ORDER BY c.relname
 LOOP
  oid_value:=to_regclass(rel);
  IF NOT EXISTS (SELECT 1 FROM pg_class WHERE oid=oid_value AND relrowsecurity) THEN
   RAISE EXCEPTION 'CB_A_PUBLIC_TABLE_RLS_MISSING: %',rel;
  END IF;
  FOREACH role_name IN ARRAY ARRAY['anon','authenticated'] LOOP
   FOREACH privilege_name IN ARRAY ARRAY['TRUNCATE','TRIGGER','REFERENCES','MAINTAIN'] LOOP
    IF has_table_privilege(role_name,oid_value,privilege_name) THEN
     RAISE EXCEPTION 'CB_A_PUBLIC_TABLE_DANGEROUS_PRIVILEGE: % % %',rel,role_name,privilege_name;
    END IF;
   END LOOP;
  END LOOP;
 END LOOP;
 FOREACH sig IN ARRAY ARRAY['public.powerhub_reconcile_field_reader_selection_at(bigint,bigint,bigint,timestamp with time zone)','public.powerhub_reconcile_field_reader_selection(bigint,bigint,bigint)'] LOOP
  oid_value:=to_regprocedure(sig);
  IF oid_value IS NULL OR position(E'order by settings.tenant_id, settings.site_id\n     for update' IN pg_get_functiondef(oid_value))=0 THEN
   RAISE EXCEPTION 'CB_A_RESTORED_FIELD_ORDER_MISSING: %',sig;
  END IF;
  IF has_function_privilege('anon',oid_value,'EXECUTE') OR has_function_privilege('authenticated',oid_value,'EXECUTE') THEN
   RAISE EXCEPTION 'CB_A_RESTORED_FIELD_ORDER_ACL: %',sig;
  END IF;
 END LOOP;
 FOREACH sig IN ARRAY ARRAY['public.powerhub_reconcile_field_reader_after_membership_change()','public.powerhub_reconcile_field_reader_after_profile_change()','public.powerhub_reconcile_field_reader_after_user_change()'] LOOP
  oid_value:=to_regprocedure(sig);
  IF oid_value IS NULL OR position('public.powerhub_reconcile_field_reader_selection(' IN pg_get_functiondef(oid_value))=0 THEN
   RAISE EXCEPTION 'CB_A_FIELD_ORDER_TRIGGER_CALLER_CHANGED: %',sig;
  END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_PUBLIC_RELATION_RLS_AND_DANGEROUS_ACL_BOUNDARY_PASS';
 RAISE NOTICE 'PR359_CBA_RESTORED_FIELD_ORDER_BOTH_SIGNATURES_THREE_CALLERS_PASS';
 RAISE NOTICE 'PR359_CBA_NEW_CANDIDATE_FUNCTION_ACL_BOUNDARY_PASS functions=3';
 RAISE NOTICE 'PR359_CBA_STAFF_STATUS_INVOKER_AND_RECHARGE_SEQUENCE_BOUNDARY_PASS';
 RAISE NOTICE 'PR359_CBA_HISTORICAL_RESTRICTIVE_ACL_BOUNDARY_PASS tables=10 writers=2; service privileges preserved';
END $boundary$;
