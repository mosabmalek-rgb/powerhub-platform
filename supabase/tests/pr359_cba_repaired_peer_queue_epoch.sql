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
 state text NOT NULL CHECK(state IN ('prepared','queue_ready','clean'))
);
REVOKE ALL ON TABLE cba_repaired_queue_probe.seal FROM PUBLIC,anon,authenticated,service_role;
CREATE FUNCTION cba_repaired_queue_probe.is_bound_clean(expected_state text DEFAULT 'clean') RETURNS boolean
 LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp
AS $seal$
 SELECT EXISTS (
  SELECT FROM cba_repaired_queue_probe.seal s JOIN pg_database d ON d.oid=s.db_oid
  WHERE d.datname=current_database() AND s.singleton AND s.state=expected_state
  AND (s.project_ref,s.schema_epoch,s.revision,s.baseline_sha256)=(repeat('c',20),2,repeat('b',40),repeat('d',64))
 );
$seal$;
REVOKE ALL ON FUNCTION cba_repaired_queue_probe.is_bound_clean(text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION cba_repaired_queue_probe.is_bound_clean(text) TO service_role;
-- The stock provenance trigger is UPDATE OF a limited column list. It
-- cannot fence the claim RPC's status/attempt changes by itself.
CREATE FUNCTION cba_repaired_queue_probe.deny_unactivated_queue_update() RETURNS trigger
 LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $update_guard$
BEGIN
 IF cba_repaired_queue_probe.is_bound_clean() IS DISTINCT FROM true THEN
  RAISE EXCEPTION 'CB_A_REPAIRED_QUEUE_SEAL_NOT_CLEAN' USING ERRCODE='55000';
 END IF;
 RETURN NEW;
END
$update_guard$;
REVOKE ALL ON FUNCTION cba_repaired_queue_probe.deny_unactivated_queue_update() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER cba_queue_probe_dispatch_fence BEFORE UPDATE ON public.notification_messages
 FOR EACH ROW EXECUTE FUNCTION cba_repaired_queue_probe.deny_unactivated_queue_update();
INSERT INTO cba_repaired_queue_probe.seal
 SELECT true,d.oid,repeat('c',20),2,repeat('b',40),repeat('d',64),'prepared'
 FROM pg_database d WHERE d.datname=current_database();

DO $replace_exact$
DECLARE fn pg_proc; original_trigger jsonb;
 sig constant regprocedure:='public.powerhub_guard_unified_automation_insert_cba()'::regprocedure;
 old_check constant text:=$f$IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'CBA_DISPOSABLE_ONLY'; END IF;$f$;
 new_check constant text:=$f$IF cba_repaired_queue_probe.is_bound_clean() IS DISTINCT FROM true
  AND (TG_OP<>'INSERT' OR cba_repaired_queue_probe.is_bound_clean('queue_ready') IS DISTINCT FROM true
   OR NEW.status IS DISTINCT FROM 'pending' OR NEW.attempts IS DISTINCT FROM 0
   OR NEW.provider_message_id IS NOT NULL OR NEW.provider_request_started_at IS NOT NULL
   OR NEW.producer_attempt_id IS NOT NULL OR coalesce(NEW.operation_key,'') LIKE 'automation:%'
   OR ((NEW.event_type='manual' AND NEW.automation_id IS NULL) OR NEW.event_type='invoice_issued') IS DISTINCT FROM true)
 THEN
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
 has_function_privilege('authenticated','cba_repaired_queue_probe.is_bound_clean(text)','EXECUTE')
 OR has_function_privilege('anon','cba_repaired_queue_probe.is_bound_clean(text)','EXECUTE')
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
-- A separately authorized, bound queue-only phase is not activation.
-- Inserts still traverse the unchanged tenant-scope guard. Every update
-- (including worker reservation or callback) stays denied in this phase.
-- Give the real DB claim all positive prerequisites with synthetic records.
-- No dispatcher or provider callback is called.
DO $claim_fixture$
DECLARE company bigint; branch bigint; package text; actor bigint;
 uid constant uuid:='cba00000-0000-4000-8000-000000000207';
BEGIN
 SELECT t.id,s.id,t.package_code INTO STRICT company,branch,package
 FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-queue-peer-first';
 INSERT INTO public.tenant_subscriptions(tenant_id,package_code,status,billing_cycle,started_at,ends_at,
 auto_renew,renewal_count,trial_duration_days,trial_enabled,trial_ends_at)
 VALUES(company,package,'active','monthly',now()-interval '1 day',now()+interval '20 days',false,0,NULL,false,NULL);
 INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status,limit_mode,manual_limit)
 VALUES(company,'sms','enabled','manual',100);
 INSERT INTO auth.users(id,email,aud,role)
 VALUES(uid,'cba-queue-real-claim@example.invalid','authenticated','authenticated');
 INSERT INTO public.users(auth_user_id,name,email,role,account_status)
 VALUES(uid,'Synthetic SMS actor','cba-queue-real-claim@example.invalid','user','active') ON CONFLICT(auth_user_id) DO NOTHING;
 SELECT id INTO STRICT actor FROM public.users WHERE auth_user_id=uid AND account_status='active';
 INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status)
 VALUES(company,actor,'owner',true,'active');
 INSERT INTO public.staff_profiles(tenant_id,site_id,user_id,role,is_active)
 VALUES(company,branch,actor,'owner',true);
 INSERT INTO public.subscribers(tenant_id,site_id,full_name,subscriber_no,phone,service_status)
 VALUES(company,branch,'Synthetic SMS subscriber','CBA-QUEUE-CLAIM','+970599000015','active');
 INSERT INTO public.tenant_tweetsms_accounts(tenant_id,monthly_limit,is_active,api_endpoint,credential_ciphertext,credential_iv,sender_name)
 VALUES(company,100,true,'https://invalid.example.test/sms','fake-ciphertext','fake-iv','TEST');
 INSERT INTO public.tenant_sms_recharge_ledger(tenant_id,provider_mode,status,requested_messages,credited_messages,idempotency_key,
 requested_by_user_id,processed_by_user_id,confirmed_at,note)
 VALUES(company,'manual','manual_confirmed',20,20,'cba00000-0000-4000-8000-000000000208',actor,actor,now(),'Synthetic claim fixture');
END $claim_fixture$;
UPDATE cba_repaired_queue_probe.seal SET state='queue_ready';
SET LOCAL ROLE service_role;
DO $queue_only$
DECLARE company bigint; foreign_auto bigint; invoice_auto bigint; queued bigint; v text;
 subscriber bigint; branch bigint; actor bigint; m_before jsonb; a_before jsonb; w_before jsonb;
BEGIN
 SELECT a.tenant_id,a.id INTO STRICT company,invoice_auto
 FROM public.powerhub_message_automations a JOIN public.tenants t ON t.id=a.tenant_id
 WHERE t.slug='cba-queue-peer-first';
 SELECT a.id INTO STRICT foreign_auto
 FROM public.powerhub_message_automations a JOIN public.tenants t ON t.id=a.tenant_id
 WHERE t.slug='cba-queue-peer-other';
 SELECT id,site_id INTO STRICT subscriber,branch FROM public.subscribers WHERE tenant_id=company AND subscriber_no='CBA-QUEUE-CLAIM';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-queue-real-claim@example.invalid';
 INSERT INTO public.notification_messages(tenant_id,site_id,subscriber_id,channel,event_type,recipient,status,attempts,payload)
  VALUES(company,branch,subscriber,'sms','manual','+970599000015','pending',0,jsonb_build_object('renderedText','Synthetic claim'))
  RETURNING id INTO queued;
 SELECT to_jsonb(m) INTO STRICT m_before FROM public.notification_messages m WHERE m.id=queued;
 SELECT to_jsonb(a) INTO STRICT a_before FROM public.tenant_tweetsms_accounts a WHERE a.tenant_id=company;
 SELECT to_jsonb(w) INTO w_before FROM public.tenant_sms_wallets w WHERE w.tenant_id=company;
 BEGIN
  PERFORM 1 FROM public.powerhub_claim_sms_notification(actor,queued);
  RAISE EXCEPTION 'CBA_QUEUE_ACTUAL_CLAIM_NOT_DENIED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM<>'CB_A_REPAIRED_QUEUE_SEAL_NOT_CLEAN' THEN RAISE; END IF;
 END;
 IF (SELECT to_jsonb(m) FROM public.notification_messages m WHERE m.id=queued) IS DISTINCT FROM m_before
 OR (SELECT to_jsonb(a) FROM public.tenant_tweetsms_accounts a WHERE a.tenant_id=company) IS DISTINCT FROM a_before
 OR (SELECT to_jsonb(w) FROM public.tenant_sms_wallets w WHERE w.tenant_id=company) IS DISTINCT FROM w_before
 THEN RAISE EXCEPTION 'CBA_QUEUE_REAL_CLAIM_MUTATED_STATE'; END IF;
 INSERT INTO public.notification_messages(tenant_id,channel,event_type,recipient,status,attempts,automation_id)
  VALUES(company,'sms','invoice_issued','0000000000','pending',0,invoice_auto);
 FOREACH v IN ARRAY ARRAY['legacy','forged','terminal','foreign','attempt_update','status_update','source_update'] LOOP
  BEGIN
   IF v='attempt_update' THEN
    UPDATE public.notification_messages SET attempts=1,status='processing' WHERE id=queued;
   ELSIF v='status_update' THEN
    UPDATE public.notification_messages SET status='delivered' WHERE id=queued;
   ELSIF v='source_update' THEN
    UPDATE public.notification_messages SET operation_key='manual:changed' WHERE id=queued;
   ELSE
    INSERT INTO public.notification_messages(tenant_id,channel,event_type,recipient,status,attempts,automation_id,operation_key)
    VALUES(company,'sms',CASE WHEN v='legacy' THEN 'payment_received' WHEN v='foreign' THEN 'invoice_issued' ELSE 'manual' END,
     '0000000000',CASE WHEN v='terminal' THEN 'delivered' ELSE 'pending' END,0,
     CASE WHEN v='legacy' THEN invoice_auto WHEN v='foreign' THEN foreign_auto END,
     CASE WHEN v='forged' THEN 'automation:999:forged' END);
   END IF;
   RAISE EXCEPTION 'CB_A_QUEUE_ONLY_INVALID_ADMISSION: %',v;
  EXCEPTION WHEN SQLSTATE '55000' THEN
   IF SQLERRM IS DISTINCT FROM (CASE WHEN v='foreign' THEN 'AUTOMATION_INVOICE_PRODUCER_SCOPE_MISMATCH'
      ELSE 'CB_A_REPAIRED_QUEUE_SEAL_NOT_CLEAN' END) THEN RAISE; END IF;
  END;
 END LOOP;
 IF (SELECT count(*) FROM public.notification_messages)<>4
 OR (SELECT attempts FROM public.notification_messages WHERE id=queued)<>0
 OR EXISTS(SELECT FROM public.notification_messages WHERE provider_message_id IS NOT NULL OR provider_request_started_at IS NOT NULL)
 THEN RAISE EXCEPTION 'CB_A_QUEUE_ONLY_STATE_DRIFT'; END IF;
END $queue_only$;
RESET ROLE;
SELECT 'PR359_CBA_QUEUE_REAL_CLAIM_DENIED_PASS actual_rpc=true queue_unchanged=true hosted=false';
SELECT 'PR359_CBA_REPAIRED_PEER_QUEUE_READY_PASS manual_and_invoice=true provider_state_denied=true hosted=false';
ROLLBACK;

DO $rollback$
BEGIN
 IF to_regnamespace('cba_repaired_queue_probe') IS NOT NULL
 OR EXISTS(SELECT FROM pg_trigger WHERE tgrelid='public.notification_messages'::regclass AND tgname='cba_queue_probe_dispatch_fence')
 OR EXISTS(SELECT FROM public.tenants)
 OR EXISTS(SELECT FROM public.notification_messages)
 OR encode(sha256(convert_to((SELECT prosrc FROM pg_proc WHERE oid='public.powerhub_guard_unified_automation_insert_cba()'::regprocedure),'UTF8')),'hex')
 IS DISTINCT FROM 'f6340059272ce360acdc35c2bccea1e1c29eb910a6f2e1a930bafcd5d900fac1'
 THEN RAISE EXCEPTION 'CB_A_REPAIRED_QUEUE_ROLLBACK_DRIFT'; END IF;
END $rollback$;
\echo PR359_CBA_REPAIRED_PEER_QUEUE_EPOCH_PASS prepared_denied=true runtime_seal_read_only=true wrong_project_denied=true manual_and_invoice=true old_writer_denied=true no_provider_attempt=true hosted=false
