-- Exact legacy defect and correction on synthetic data, rollback only.
-- Current tenant/site custody is conservative: historic transferred-site
-- journals, other purge scope, stale-claim fencing and activation remain open.
BEGIN;
SET LOCAL search_path=pg_catalog,public;
DO $guard$ BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR session_user<>'postgres' OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 THEN RAISE EXCEPTION 'RETENTION_DISPOSABLE_ONLY'; END IF;
END $guard$;
DO $witness$
DECLARE
 t bigint; s bigint; actor bigint; t2 bigint; s2 bigint; actor2 bigint;
 target constant bigint:=9000000000001; target_reading constant bigint:=9000000000002; other_sub constant bigint:=9000000000003;
 proc_oid oid:='public.powerhub_finalize_expired_subscriber_purge(bigint)'::regprocedure;
 def text; original_body text; target_body text; metadata jsonb;
 old_decl constant text:='declare v_rids bigint[];';
 new_decl constant text:='declare v_rids bigint[]; v_tenant_id bigint; v_site_id bigint;';
 old_scope constant text:=' perform 1 from public.subscribers where id=p_subscriber_id';
 new_scope constant text:=' select s.tenant_id,s.site_id into v_tenant_id,v_site_id from public.subscribers s where s.id=p_subscriber_id';
 old_delete constant text:=$old$ delete from public.offline_sync_operations where entity_type in('subscriber','meter_reading') and entity_id=p_subscriber_id;$old$;
 new_delete constant text:=$new$ delete from public.offline_sync_operations o
  where o.tenant_id=v_tenant_id and o.site_id=v_site_id
    and ((o.entity_type='subscriber' and o.entity_id=p_subscriber_id)
      or (o.entity_type='meter_reading' and o.entity_id=any(v_rids)));$new$;
BEGIN
 SELECT x.id,y.id INTO STRICT t,s FROM public.tenants x JOIN public.sites y ON y.tenant_id=x.id WHERE x.slug='cba-correction-race-fixture' AND y.code='CBA-CR-'||x.id::text;
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-correction-race-maker@example.invalid';
 SELECT x.id,y.id,u.id INTO STRICT t2,s2,actor2 FROM public.tenants x JOIN public.sites y ON y.tenant_id=x.id JOIN public.tenant_members m ON m.tenant_id=x.id JOIN public.users u ON u.id=m.user_id WHERE x.slug='cba-a2-vis-fixture' AND y.code='CBA-A2-'||x.id::text AND u.email='cba-a2-vis@example.invalid' AND m.is_active AND m.membership_status='active';
 IF t=t2 OR EXISTS(SELECT FROM public.subscribers WHERE id IN(target,target_reading,other_sub) OR (tenant_id=t AND (subscriber_no IN ('SUB-999997','SUB-999998') OR phone IN ('0599999997','0599999998')))) OR EXISTS(SELECT FROM public.meter_readings WHERE id IN(target,target_reading,other_sub)) OR EXISTS(SELECT FROM public.offline_sync_operations WHERE entity_id IN(target,target_reading,other_sub) OR client_operation_id LIKE 'cba-retention-cross-entity-witness-%') OR EXISTS(SELECT FROM public.audit_logs WHERE entity_id IN(target::text,target_reading::text,other_sub::text))
 THEN RAISE EXCEPTION 'RETENTION_SYNTHETIC_ID_COLLISION'; END IF;
 SELECT p.prosrc,to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid) INTO STRICT original_body,metadata,def FROM pg_proc p WHERE p.oid=proc_oid AND p.prosecdef AND p.proowner='postgres'::regrole;
 IF encode(sha256(convert_to(original_body,'UTF8')),'hex')<>'afe0edde30d3df3c426587a831988bb07daf7169704a65b864ed2458414664e6'
 OR NOT has_function_privilege('service_role',proc_oid,'EXECUTE') OR has_function_privilege('anon',proc_oid,'EXECUTE') OR has_function_privilege('authenticated',proc_oid,'EXECUTE')
 OR cardinality(string_to_array(original_body,old_decl))<>2 OR cardinality(string_to_array(original_body,old_scope))<>2 OR cardinality(string_to_array(original_body,old_delete))<>2 OR cardinality(string_to_array(def,original_body))<>2
 THEN RAISE EXCEPTION 'RETENTION_LEGACY_SOURCE_DRIFT'; END IF;
 INSERT INTO public.subscribers(id,tenant_id,site_id,subscriber_no,full_name,phone,service_status,archived_at,purge_after_at,purge_started_at) VALUES
 (target,t,s,'SUB-999997','Retention disposable target','0599999997','disconnected',now()-interval '70 days',now()-interval '1 day',now()),
 (other_sub,t,s,'SUB-999998','Retention disposable unrelated','0599999998','disconnected',now()-interval '1 day',now()+interval '60 days',NULL);
 INSERT INTO public.meter_readings(id,tenant_id,subscriber_id,reading_value,status) VALUES(target_reading,t,target,1,'rejected'),(target,t,other_sub,1,'rejected');
 INSERT INTO public.offline_sync_operations(tenant_id,site_id,user_id,client_operation_id,operation_type,entity_type,entity_id,response) VALUES
 (t,s,actor,'cba-retention-cross-entity-witness-sub','subscriber_lifecycle','subscriber',target,'{}'),
 (t,s,actor,'cba-retention-cross-entity-witness-target-reading','reading_update','meter_reading',target_reading,'{}'),
 (t,s,actor,'cba-retention-cross-entity-witness-unrelated-reading','reading_update','meter_reading',target,'{}'),
 (t2,s2,actor2,'cba-retention-cross-entity-witness-other-scope','reading_update','meter_reading',target_reading,'{}');
 BEGIN
  IF public.powerhub_finalize_expired_subscriber_purge(target) IS DISTINCT FROM true THEN RAISE EXCEPTION 'RETENTION_FINALIZE_DID_NOT_RETURN_TRUE';END IF;
  IF EXISTS(SELECT FROM public.subscribers WHERE id=target) OR EXISTS(SELECT FROM public.meter_readings WHERE id=target_reading) OR NOT EXISTS(SELECT FROM public.meter_readings WHERE id=target) OR EXISTS(SELECT FROM public.offline_sync_operations WHERE client_operation_id IN ('cba-retention-cross-entity-witness-sub','cba-retention-cross-entity-witness-unrelated-reading')) OR (SELECT count(*) FROM public.offline_sync_operations WHERE client_operation_id IN ('cba-retention-cross-entity-witness-target-reading','cba-retention-cross-entity-witness-other-scope'))<>2 THEN RAISE EXCEPTION 'RETENTION_LEGACY_DEFECT_NOT_REPRODUCED'; END IF;
  RAISE SQLSTATE 'P0004' USING MESSAGE='RETENTION_LEGACY_WITNESS_ROLLBACK';
 EXCEPTION WHEN SQLSTATE 'P0004' THEN IF SQLERRM<>'RETENTION_LEGACY_WITNESS_ROLLBACK' THEN RAISE; END IF;
 END;
 IF (SELECT count(*) FROM public.offline_sync_operations WHERE client_operation_id LIKE 'cba-retention-cross-entity-witness-%')<>4 OR NOT EXISTS(SELECT FROM public.subscribers WHERE id=target) THEN RAISE EXCEPTION 'RETENTION_SAVEPOINT_DID_NOT_RESTORE'; END IF;
 target_body:=replace(replace(replace(original_body,old_decl,new_decl),old_scope,new_scope),old_delete,new_delete);
 IF encode(sha256(convert_to(target_body,'UTF8')),'hex')<>'7294da06c33065191496d4fc8202ca45c2f2d0a38eb5e86d456f19081e937612' THEN RAISE EXCEPTION 'RETENTION_PATCH_TARGET_DRIFT';END IF;
 def:=replace(def,original_body,target_body);
 EXECUTE def;
 IF NOT EXISTS(SELECT FROM pg_proc p WHERE p.oid=proc_oid AND p.prosrc=target_body AND (to_jsonb(p)-'prosrc')=metadata) OR pg_get_functiondef(proc_oid) IS DISTINCT FROM def THEN RAISE EXCEPTION 'RETENTION_PATCH_METADATA_OR_SOURCE_MISMATCH'; END IF;
 IF public.powerhub_finalize_expired_subscriber_purge(target) IS DISTINCT FROM true THEN RAISE EXCEPTION 'RETENTION_FINALIZE_DID_NOT_RETURN_TRUE';END IF;
 IF EXISTS(SELECT FROM public.subscribers WHERE id=target) OR EXISTS(SELECT FROM public.meter_readings WHERE id=target_reading) OR NOT EXISTS(SELECT FROM public.meter_readings WHERE id=target AND subscriber_id=other_sub) OR EXISTS(SELECT FROM public.offline_sync_operations WHERE client_operation_id IN ('cba-retention-cross-entity-witness-sub','cba-retention-cross-entity-witness-target-reading')) OR (SELECT count(*) FROM public.offline_sync_operations WHERE client_operation_id IN ('cba-retention-cross-entity-witness-unrelated-reading','cba-retention-cross-entity-witness-other-scope'))<>2 THEN RAISE EXCEPTION 'RETENTION_CORRECTED_SCOPE_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_RETENTION_CROSS_ENTITY_JOURNAL_ROLLBACK_PASS exact_source=true acl_owner_metadata_unchanged=true other_scope_preserved=true historical_site_custody_unproven=true activation_authorized=false';
END $witness$;
ROLLBACK;
