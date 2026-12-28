-- Runtime proof on the exact newly restored package, not a migration.
-- No provider credentials, no worker activation, and no persistent changes.
BEGIN;
SET LOCAL lock_timeout='3s';
SET LOCAL statement_timeout='10s';
DO $target$
BEGIN
 IF current_database()<>'pr359_cba_repaired_package_peer' OR current_user<>'postgres'
 OR session_user<>'postgres' OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR EXISTS(SELECT FROM public.tenants) OR EXISTS(SELECT FROM public.notification_messages)
 THEN RAISE EXCEPTION 'CB_A_REPAIRED_QUEUE_PEER_REQUIRED'; END IF;
END $target$;

CREATE SCHEMA cba_repaired_queue_probe;
REVOKE ALL ON SCHEMA cba_repaired_queue_probe FROM PUBLIC,anon,authenticated,service_role;
GRANT USAGE ON SCHEMA cba_repaired_queue_probe TO service_role;
CREATE TABLE cba_repaired_queue_probe.seal(
 singleton boolean PRIMARY KEY CHECK(singleton),
 db_oid oid NOT NULL, project_ref text NOT NULL, schema_epoch int NOT NULL,
 revision text NOT NULL, baseline_sha256 text NOT NULL,
 state text NOT NULL CHECK(state IN ('prepared','clean'))
);
REVOKE ALL ON TABLE cba_repaired_queue_probe.seal FROM PUBLIC,anon,authenticated,service_role;
CREATE FUNCTION cba_repaired_queue_probe.is_bound_clean() RETURNS boolean
 LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp
AS $seal$
 SELECT EXISTS (
  SELECT FROM cba_repaired_queue_probe.seal s JOIN pg_database d ON d.oid=s.db_oid
  WHERE d.datname=current_database() AND s.singleton AND s.state='clean'
  AND (s.project_ref,s.schema_epoch,s.revision,s.baseline_sha256)=(repeat('c',20),2,repeat('b',40),repeat('d',64))
 );
$seal$;
REVOKE ALL ON FUNCTION cba_repaired_queue_probe.is_bound_clean() FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION cba_repaired_queue_probe.is_bound_clean() TO service_role;
INSERT INTO cba_repaired_queue_probe.seal
 SELECT true,d.oid,repeat('c',20),2,repeat('b',40),repeat('d',64),'prepared'
 FROM pg_database d WHERE d.datname=current_database();

DO $replace_exact$
DECLARE fn pg_proc; original_trigger jsonb;
 sig constant regprocedure:='public.powerhub_guard_unified_automation_insert_cba()'::regprocedure;
 old_check constant text:=$f$IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'CBA_DISPOSABLE_ONLY'; END IF;$f$;
 new_check constant text:=$f$IF cba_repaired_queue_probe.is_bound_clean() IS DISTINCT FROM true THEN
   RAISE EXCEPTION 'CB_A_REPAIRED_QUEUE_SEAL_NOT_CLEAN' USING ERRCODE='55000'; END IF;$f$;
 ddl text;
BEGIN
 SELECT p.* INTO STRICT fn FROM pg_proc p WHERE p.oid=sig AND p.prorettype='trigger'::regtype
  AND NOT p.prosecdef AND pg_get_userbyid(p.proowner)='postgres';
 SELECT to_jsonb(t) INTO STRICT original_trigger FROM pg_trigger t WHERE t.tgfoid=sig
  AND t.tgrelid='public.notification_messages'::regclass AND t.tgname='powerhub_guard_unified_automation_insert_cba'
  AND t.tgenabled='O' AND t.tgtype=23 AND NOT t.tgisinternal;
 IF (SELECT count(*) FROM pg_trigger t WHERE t.tgfoid=sig)<>1
 OR encode(sha256(convert_to(fn.prosrc,'UTF8')),'hex')<>'f6340059272ce360acdc35c2bccea1e1c29eb910a6f2e1a930bafcd5d900fac1'
 OR cardinality(string_to_array(fn.prosrc,old_check))<>2
 OR has_function_privilege('service_role',fn.oid,'EXECUTE')
 OR has_function_privilege('authenticated',fn.oid,'EXECUTE')
 OR has_function_privilege('anon',fn.oid,'EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_REPAIRED_QUEUE_GUARD_DRIFT'; END IF;
 ddl:=pg_get_functiondef(fn.oid);
 EXECUTE replace(ddl,old_check,new_check);
 IF NOT EXISTS(SELECT FROM pg_proc p WHERE p.oid=fn.oid AND to_jsonb(p)-'prosrc'=to_jsonb(fn)-'prosrc'
   AND p.prosrc=replace(fn.prosrc,old_check,new_check))
 OR (SELECT to_jsonb(t) FROM pg_trigger t WHERE t.tgfoid=sig) IS DISTINCT FROM original_trigger
 THEN RAISE EXCEPTION 'CB_A_REPAIRED_QUEUE_GUARD_METADATA_DRIFT'; END IF;
END $replace_exact$;

-- The catalog trigger inserts policy rows synchronously; create their
-- feature parents from the same checked reference artifact first.
INSERT INTO public.feature_catalog(feature_key,name,description,category,feature_type,limit_type,enforcement_mode,is_active,sort_order)
 SELECT f.feature_key,f.name,f.description,f.category,f.feature_type,f.limit_type,f.enforcement_mode,f.is_active,f.sort_order
 FROM jsonb_to_recordset((:'cba_reference_seed_json'::jsonb)->'features')
 AS f(feature_key text,name text,description text,category text,feature_type text,
      limit_type text,enforcement_mode text,is_active boolean,sort_order integer);
INSERT INTO public.platform_settings(setting_key,is_enabled,value,message)
 SELECT x.setting_key,x.is_enabled,x.value,x.message
 FROM jsonb_to_record((:'cba_reference_seed_json'::jsonb)->'catalog')
 AS x(setting_key text,is_enabled boolean,value jsonb,message text);
DO $sample$
DECLARE package text; tenant bigint; site bigint; template bigint; variant text;
BEGIN
 SELECT p->>'code' INTO STRICT package FROM public.platform_settings s
 CROSS JOIN LATERAL jsonb_array_elements(s.value->'packages') p
 WHERE s.setting_key='subscription_package_catalog'
 AND s.is_enabled AND coalesce((p->>'active')::boolean,true)
 AND public.powerhub_catalog_package(p->>'code') IS NOT NULL
 ORDER BY 1 LIMIT 1;
 FOREACH variant IN ARRAY ARRAY['first','other'] LOOP
  INSERT INTO public.tenants(name,slug,status,package_code)
  VALUES('Synthetic queue peer '||variant,'cba-queue-peer-'||variant,'active',package) RETURNING id INTO tenant;
  INSERT INTO public.sites(tenant_id,name,code,status)
  VALUES(tenant,'Synthetic queue peer','CBA-EPOCH-'||upper(variant),'active') RETURNING id INTO site;
  INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body)
  VALUES(tenant,'Synthetic template','sms','invoice_issued','No live delivery') RETURNING id INTO template;
  INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type)
  VALUES(tenant,site,template,'Synthetic invoice automation','invoice_issued','automatic');
 END LOOP;
END $sample$;

SET LOCAL ROLE service_role;
DO $prepared$
DECLARE company bigint;
BEGIN
 IF cba_repaired_queue_probe.is_bound_clean() OR
 has_function_privilege('authenticated','cba_repaired_queue_probe.is_bound_clean()','EXECUTE')
 OR has_function_privilege('anon','cba_repaired_queue_probe.is_bound_clean()','EXECUTE')
 OR has_schema_privilege('service_role','cba_repaired_queue_probe','CREATE')
 OR EXISTS(SELECT FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) AS p(priv)
    WHERE has_table_privilege('service_role','cba_repaired_queue_probe.seal',p.priv))
 THEN RAISE EXCEPTION 'CB_A_REPAIRED_QUEUE_SEAL_PERMISSION_DRIFT'; END IF;
 BEGIN
  UPDATE cba_repaired_queue_probe.seal SET state='clean';
  RAISE EXCEPTION 'CB_A_REPAIRED_QUEUE_WRITER_PROMOTED_SEAL';
 EXCEPTION WHEN insufficient_privilege THEN NULL;
 END;
 SELECT id INTO STRICT company FROM public.tenants WHERE slug='cba-queue-peer-first';
 BEGIN
  INSERT INTO public.notification_messages(tenant_id,channel,event_type,recipient)
   VALUES(company,'sms','manual','0000000000');
  RAISE EXCEPTION 'CB_A_REPAIRED_QUEUE_PREPARED_ADMITTED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM<>'CB_A_REPAIRED_QUEUE_SEAL_NOT_CLEAN' THEN RAISE; END IF;
 END;
END $prepared$;
RESET ROLE;

UPDATE cba_repaired_queue_probe.seal SET state='clean',project_ref=repeat('x',20);
SET LOCAL ROLE service_role;
DO $wrong_project$
DECLARE company bigint;
BEGIN
 SELECT id INTO STRICT company FROM public.tenants WHERE slug='cba-queue-peer-first';
 BEGIN
  INSERT INTO public.notification_messages(tenant_id,channel,event_type,recipient)
   VALUES(company,'sms','manual','0000000000');
  RAISE EXCEPTION 'CB_A_REPAIRED_QUEUE_WRONG_PROJECT_ADMITTED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM<>'CB_A_REPAIRED_QUEUE_SEAL_NOT_CLEAN' THEN RAISE; END IF;
 END;
END $wrong_project$;
RESET ROLE;

UPDATE cba_repaired_queue_probe.seal SET project_ref=repeat('c',20);
SET LOCAL ROLE service_role;
DO $clean$
DECLARE company bigint; invoice_auto bigint; foreign_auto bigint; manual bigint; invoice_msg bigint;
BEGIN
 IF NOT cba_repaired_queue_probe.is_bound_clean() THEN RAISE EXCEPTION 'CB_A_REPAIRED_QUEUE_CLEAN_NOT_ADMITTED'; END IF;
 SELECT a.tenant_id,a.id INTO STRICT company,invoice_auto FROM public.powerhub_message_automations a
 JOIN public.tenants t ON t.id=a.tenant_id WHERE t.slug='cba-queue-peer-first';
 SELECT a.id INTO STRICT foreign_auto FROM public.powerhub_message_automations a
 JOIN public.tenants t ON t.id=a.tenant_id WHERE t.slug='cba-queue-peer-other';
 INSERT INTO public.notification_messages(tenant_id,channel,event_type,recipient)
  VALUES(company,'sms','manual','0000000000') RETURNING id INTO manual;
 INSERT INTO public.notification_messages(tenant_id,channel,event_type,recipient,automation_id)
  VALUES(company,'sms','invoice_issued','0000000000',invoice_auto) RETURNING id INTO invoice_msg;
 -- The old writer and cross-tenant invoice automation stay denied.
 BEGIN
  INSERT INTO public.notification_messages(tenant_id,channel,event_type,recipient,automation_id)
   VALUES(company,'sms','invoice_issued','0000000000',foreign_auto);
  RAISE EXCEPTION 'CB_A_REPAIRED_QUEUE_FOREIGN_AUTOMATION_ADMITTED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM<>'AUTOMATION_INVOICE_PRODUCER_SCOPE_MISMATCH' THEN RAISE; END IF;
 END;
 BEGIN
  INSERT INTO public.notification_messages(tenant_id,channel,event_type,recipient,automation_id)
   VALUES(company,'sms','payment_received','0000000000',invoice_auto);
  RAISE EXCEPTION 'CB_A_REPAIRED_QUEUE_LEGACY_PAYMENT_ADMITTED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM<>'AUTOMATION_LEGACY_DIRECT_INSERT_RETIRED' THEN RAISE; END IF;
 END;
 BEGIN
  UPDATE public.notification_messages SET operation_key='automation:999:forged' WHERE id=manual;
  RAISE EXCEPTION 'CB_A_REPAIRED_QUEUE_FORGED_PROVENANCE';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM<>'AUTOMATION_PRODUCER_IDENTITY_IMMUTABLE' THEN RAISE; END IF;
 END;
 -- Status-only mutation represents a synthetic callback, not a real send.
 UPDATE public.notification_messages SET status='delivered' WHERE id=invoice_msg;
 IF (SELECT count(*) FROM public.notification_messages)<>2
 OR (SELECT status FROM public.notification_messages WHERE id=invoice_msg) IS DISTINCT FROM 'delivered'
 OR EXISTS(SELECT FROM public.notification_messages WHERE provider_message_id IS NOT NULL OR provider_request_started_at IS NOT NULL)
 THEN RAISE EXCEPTION 'CB_A_REPAIRED_QUEUE_MISMATCH_OR_PROVIDER_ATTEMPT'; END IF;
END $clean$;
RESET ROLE;
ROLLBACK;

DO $rollback$
BEGIN
 IF to_regnamespace('cba_repaired_queue_probe') IS NOT NULL
 OR EXISTS(SELECT FROM public.tenants)
 OR EXISTS(SELECT FROM public.notification_messages)
 OR encode(sha256(convert_to((SELECT prosrc FROM pg_proc WHERE oid='public.powerhub_guard_unified_automation_insert_cba()'::regprocedure),'UTF8')),'hex')
 IS DISTINCT FROM 'f6340059272ce360acdc35c2bccea1e1c29eb910a6f2e1a930bafcd5d900fac1'
 THEN RAISE EXCEPTION 'CB_A_REPAIRED_QUEUE_ROLLBACK_DRIFT'; END IF;
END $rollback$;
\echo PR359_CBA_REPAIRED_PEER_QUEUE_EPOCH_PASS prepared_denied=true runtime_seal_read_only=true wrong_project_denied=true manual_and_invoice=true old_writer_denied=true no_provider_attempt=true hosted=false
