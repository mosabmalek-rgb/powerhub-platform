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
 RAISE NOTICE 'PR359_CBA_HISTORICAL_RESTRICTIVE_ACL_BOUNDARY_PASS tables=10 writers=2; service privileges preserved';
END $boundary$;
