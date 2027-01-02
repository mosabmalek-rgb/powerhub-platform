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
 BEGIN
  IF public.powerhub_finalize_expired_subscriber_purge(target) IS DISTINCT FROM true THEN RAISE EXCEPTION 'RETENTION_FINALIZE_DID_NOT_RETURN_TRUE';END IF;
  IF EXISTS(SELECT FROM public.subscribers WHERE id=target) OR EXISTS(SELECT FROM public.meter_readings WHERE id=target_reading) OR NOT EXISTS(SELECT FROM public.meter_readings WHERE id=target AND subscriber_id=other_sub) OR EXISTS(SELECT FROM public.offline_sync_operations WHERE client_operation_id IN ('cba-retention-cross-entity-witness-sub','cba-retention-cross-entity-witness-target-reading')) OR (SELECT count(*) FROM public.offline_sync_operations WHERE client_operation_id IN ('cba-retention-cross-entity-witness-unrelated-reading','cba-retention-cross-entity-witness-other-scope'))<>2 THEN RAISE EXCEPTION 'RETENTION_CORRECTED_SCOPE_MISMATCH'; END IF;
  RAISE SQLSTATE 'P0004' USING MESSAGE='RETENTION_CORRECTED_WITNESS_ROLLBACK';
 EXCEPTION WHEN SQLSTATE 'P0004' THEN IF SQLERRM<>'RETENTION_CORRECTED_WITNESS_ROLLBACK' THEN RAISE; END IF;
 END;
 IF (SELECT count(*) FROM public.offline_sync_operations WHERE client_operation_id LIKE 'cba-retention-cross-entity-witness-%')<>4 OR NOT EXISTS(SELECT FROM public.subscribers WHERE id=target) OR NOT EXISTS(SELECT FROM public.meter_readings WHERE id=target_reading) THEN RAISE EXCEPTION 'RETENTION_CORRECTED_SAVEPOINT_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_RETENTION_CROSS_ENTITY_JOURNAL_ROLLBACK_PASS exact_source=true acl_owner_metadata_unchanged=true other_scope_preserved=true historical_site_custody_unproven=true activation_authorized=false';
END $witness$;
-- Candidate-only claim custody. Browser grants on public.subscribers are
-- unchanged; no opaque claim token is stored in an exposed table.
DO $pins$
DECLARE r record;
BEGIN
 FOR r IN SELECT * FROM (VALUES
 ('public.powerhub_claim_expired_subscribers(integer)'::regprocedure,'9b5debfd9a43361c3104cc29c200d32099332f5735d121e3e6c062c0e1577834'),
 ('public.powerhub_reset_subscriber_purge_claim(bigint)'::regprocedure,'5768742e33a0d272d6bbdd55a0d771ede916db72ea806d612d91528e13f1edc4'),
 ('public.powerhub_finalize_expired_subscriber_purge(bigint)'::regprocedure,'7294da06c33065191496d4fc8202ca45c2f2d0a38eb5e86d456f19081e937612')
 ) x(sig,body_sha) LOOP
  IF NOT EXISTS(SELECT FROM pg_proc p WHERE p.oid=r.sig AND p.prosecdef AND p.proowner='postgres'::regrole AND encode(sha256(convert_to(p.prosrc,'UTF8')),'hex')=r.body_sha)
  OR NOT has_function_privilege('service_role',r.sig,'EXECUTE') OR has_function_privilege('anon',r.sig,'EXECUTE') OR has_function_privilege('authenticated',r.sig,'EXECUTE') THEN RAISE EXCEPTION 'RETENTION_CLAIM_SOURCE_OR_ACL_DRIFT';END IF;
 END LOOP;
 IF to_regclass('private.cba_subscriber_purge_claims') IS NOT NULL OR EXISTS(SELECT FROM public.subscribers WHERE id<>9000000000001 AND archived_at IS NOT NULL AND purge_after_at<=now() AND purge_started_at IS NULL) THEN RAISE EXCEPTION 'RETENTION_CLAIM_FIXTURE_COLLISION';END IF;
END $pins$;
-- Original worker can reset a later claim using only the subscriber id.
DO $legacy_stale$
DECLARE r record;target constant bigint:=9000000000001;
BEGIN
 BEGIN
  IF public.powerhub_reset_subscriber_purge_claim(target) IS DISTINCT FROM true THEN RAISE EXCEPTION 'RETENTION_LEGACY_RESET_FAILED';END IF;
  SELECT * INTO STRICT r FROM public.powerhub_claim_expired_subscribers(1);
  IF r.subscriber_id<>target THEN RAISE EXCEPTION 'RETENTION_LEGACY_WRONG_CLAIM';END IF;
  IF public.powerhub_reset_subscriber_purge_claim(target) IS DISTINCT FROM true THEN RAISE EXCEPTION 'RETENTION_LEGACY_STALE_RESET_NOT_REPRODUCED';END IF;
  IF EXISTS(SELECT FROM public.subscribers WHERE id=target AND purge_started_at IS NOT NULL) THEN RAISE EXCEPTION 'RETENTION_LEGACY_STALE_RESET_NOT_REPRODUCED';END IF;
  SELECT * INTO STRICT r FROM public.powerhub_claim_expired_subscribers(1);
  IF r.subscriber_id<>target THEN RAISE EXCEPTION 'RETENTION_LEGACY_WRONG_RECLAIM';END IF;
  IF public.powerhub_finalize_expired_subscriber_purge(target) IS DISTINCT FROM true THEN RAISE EXCEPTION 'RETENTION_LEGACY_STALE_FINALIZE_NOT_REPRODUCED';END IF;
  IF EXISTS(SELECT FROM public.subscribers WHERE id=target) THEN RAISE EXCEPTION 'RETENTION_LEGACY_STALE_FINALIZE_NOT_REPRODUCED';END IF;
  RAISE SQLSTATE 'P0004' USING MESSAGE='RETENTION_LEGACY_STALE_ROLLBACK';
 EXCEPTION WHEN SQLSTATE 'P0004' THEN IF SQLERRM<>'RETENTION_LEGACY_STALE_ROLLBACK' THEN RAISE;END IF;
 END;
 IF NOT EXISTS(SELECT FROM public.subscribers WHERE id=target AND purge_started_at IS NOT NULL) OR (SELECT count(*) FROM public.offline_sync_operations WHERE client_operation_id LIKE 'cba-retention-cross-entity-witness-%')<>4 THEN RAISE EXCEPTION 'RETENTION_STALE_LEGACY_ROLLBACK_DRIFT';END IF;
END $legacy_stale$;
CREATE TABLE private.cba_subscriber_purge_claims(
 subscriber_id bigint PRIMARY KEY REFERENCES public.subscribers(id) ON DELETE CASCADE,
 claim_token uuid NOT NULL UNIQUE
);
ALTER TABLE private.cba_subscriber_purge_claims ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.cba_subscriber_purge_claims FROM PUBLIC,anon,authenticated,service_role;
-- Existing uncorrelated claims remain unresolved; never adopt them.
CREATE FUNCTION public.powerhub_cba_claim_expired_subscribers(p_limit integer DEFAULT 50)
RETURNS TABLE(subscriber_id bigint,tenant_id bigint,site_id bigint,claim_token uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $claim$
BEGIN
 RETURN QUERY WITH c AS (
  SELECT s.id FROM public.subscribers s WHERE s.archived_at IS NOT NULL AND s.purge_after_at<=now() AND s.purge_started_at IS NULL
   AND NOT EXISTS(SELECT FROM private.cba_subscriber_purge_claims q WHERE q.subscriber_id=s.id)
  ORDER BY s.purge_after_at,s.id FOR UPDATE OF s SKIP LOCKED LIMIT greatest(1,least(coalesce(p_limit,50),100))
 ), marked AS (
  UPDATE public.subscribers s SET purge_started_at=now(),updated_at=now() FROM c WHERE s.id=c.id RETURNING s.id,s.tenant_id,s.site_id
 ), tokens AS (
  INSERT INTO private.cba_subscriber_purge_claims AS q(subscriber_id,claim_token)
   SELECT m.id,gen_random_uuid() FROM marked m RETURNING q.subscriber_id,q.claim_token
 ) SELECT m.id,m.tenant_id,m.site_id,q.claim_token FROM marked m JOIN tokens q ON q.subscriber_id=m.id;
END $claim$;
CREATE FUNCTION public.powerhub_cba_reset_subscriber_purge_claim(p_subscriber_id bigint,p_claim_token uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $reset$
BEGIN
 PERFORM 1 FROM public.subscribers s WHERE s.id=p_subscriber_id AND s.archived_at IS NOT NULL AND s.purge_started_at IS NOT NULL FOR NO KEY UPDATE;
 IF NOT FOUND THEN RETURN false;END IF;
 DELETE FROM private.cba_subscriber_purge_claims q WHERE q.subscriber_id=p_subscriber_id AND q.claim_token=p_claim_token;
 IF NOT FOUND THEN RETURN false;END IF;
 UPDATE public.subscribers s SET purge_started_at=NULL,updated_at=now() WHERE s.id=p_subscriber_id;
 RETURN true;
END $reset$;
CREATE FUNCTION public.powerhub_cba_finalize_expired_subscriber_purge(p_subscriber_id bigint,p_claim_token uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $finalize$
BEGIN
 PERFORM 1 FROM public.subscribers s WHERE s.id=p_subscriber_id AND s.archived_at IS NOT NULL AND s.purge_started_at IS NOT NULL AND s.purge_after_at<=now() FOR NO KEY UPDATE;
 IF NOT FOUND OR NOT EXISTS(SELECT FROM private.cba_subscriber_purge_claims q WHERE q.subscriber_id=p_subscriber_id AND q.claim_token=p_claim_token) THEN RETURN false;END IF;
 RETURN public.powerhub_finalize_expired_subscriber_purge(p_subscriber_id);
END $finalize$;
REVOKE ALL ON FUNCTION public.powerhub_cba_claim_expired_subscribers(integer),public.powerhub_cba_reset_subscriber_purge_claim(bigint,uuid),public.powerhub_cba_finalize_expired_subscriber_purge(bigint,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.powerhub_cba_claim_expired_subscribers(integer),public.powerhub_cba_reset_subscriber_purge_claim(bigint,uuid),public.powerhub_cba_finalize_expired_subscriber_purge(bigint,uuid) TO service_role;
-- Candidate-only legacy fence: no authority to retire deployed signatures.
REVOKE EXECUTE ON FUNCTION public.powerhub_claim_expired_subscribers(integer),public.powerhub_reset_subscriber_purge_claim(bigint),public.powerhub_finalize_expired_subscriber_purge(bigint) FROM service_role;
DO $acl$
DECLARE f regprocedure;
BEGIN
 FOREACH f IN ARRAY ARRAY['public.powerhub_claim_expired_subscribers(integer)'::regprocedure,'public.powerhub_reset_subscriber_purge_claim(bigint)'::regprocedure,'public.powerhub_finalize_expired_subscriber_purge(bigint)'::regprocedure] LOOP
  IF has_function_privilege('service_role',f,'EXECUTE') OR has_function_privilege('anon',f,'EXECUTE') OR has_function_privilege('authenticated',f,'EXECUTE') THEN RAISE EXCEPTION 'RETENTION_LEGACY_FENCE_FAILED';END IF;
 END LOOP;
 FOREACH f IN ARRAY ARRAY['public.powerhub_cba_claim_expired_subscribers(integer)'::regprocedure,'public.powerhub_cba_reset_subscriber_purge_claim(bigint,uuid)'::regprocedure,'public.powerhub_cba_finalize_expired_subscriber_purge(bigint,uuid)'::regprocedure] LOOP
  IF NOT has_function_privilege('service_role',f,'EXECUTE') OR has_function_privilege('anon',f,'EXECUTE') OR has_function_privilege('authenticated',f,'EXECUTE') THEN RAISE EXCEPTION 'RETENTION_TOKEN_RPC_ACL_FAILED';END IF;
 END LOOP;
 IF EXISTS(SELECT FROM unnest(ARRAY['anon','authenticated','service_role']) AS x(role_name) WHERE has_table_privilege(x.role_name,'private.cba_subscriber_purge_claims','SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')) THEN RAISE EXCEPTION 'RETENTION_TOKEN_TABLE_ACL_FAILED';END IF;
END $acl$;
UPDATE public.subscribers SET purge_started_at=NULL WHERE id=9000000000001;
-- Synthetic old-generation claim: expired but not linked to any new token.
UPDATE public.subscribers SET purge_after_at=now()-interval '1 day',purge_started_at=timestamptz '2000-01-01 00:00:00+00' WHERE id=9000000000003;
SET LOCAL ROLE service_role;
DO $tokens$
DECLARE a record; b record; target constant bigint:=9000000000001; other_sub constant bigint:=9000000000003;
BEGIN
 SELECT * INTO STRICT a FROM public.powerhub_cba_claim_expired_subscribers(1);
 IF a.subscriber_id<>target OR a.claim_token IS NULL THEN RAISE EXCEPTION 'RETENTION_WRONG_TOKEN_CLAIM_A';END IF;
 IF public.powerhub_cba_reset_subscriber_purge_claim(target,a.claim_token) IS DISTINCT FROM true THEN RAISE EXCEPTION 'RETENTION_TOKEN_RESET_A';END IF;
 IF public.powerhub_cba_reset_subscriber_purge_claim(target,a.claim_token) IS DISTINCT FROM false THEN RAISE EXCEPTION 'RETENTION_TOKEN_RESET_A_REPLAY';END IF;
 SELECT * INTO STRICT b FROM public.powerhub_cba_claim_expired_subscribers(1);
 IF b.subscriber_id<>target OR b.claim_token IS NULL OR b.claim_token=a.claim_token OR b.tenant_id<>a.tenant_id OR b.site_id<>a.site_id THEN RAISE EXCEPTION 'RETENTION_WRONG_TOKEN_CLAIM_B';END IF;
 IF public.powerhub_cba_reset_subscriber_purge_claim(target,a.claim_token) IS DISTINCT FROM false OR public.powerhub_cba_finalize_expired_subscriber_purge(target,a.claim_token) IS DISTINCT FROM false OR public.powerhub_cba_finalize_expired_subscriber_purge(other_sub,b.claim_token) IS DISTINCT FROM false OR public.powerhub_cba_reset_subscriber_purge_claim(other_sub,b.claim_token) IS DISTINCT FROM false OR public.powerhub_cba_finalize_expired_subscriber_purge(target,NULL) IS DISTINCT FROM false THEN RAISE EXCEPTION 'RETENTION_STALE_OR_WRONG_CLAIM_ADMITTED';END IF;
 IF NOT EXISTS(SELECT FROM public.subscribers WHERE id=target AND purge_started_at IS NOT NULL) OR NOT EXISTS(SELECT FROM public.subscribers WHERE id=other_sub AND purge_started_at=timestamptz '2000-01-01 00:00:00+00') OR (SELECT count(*) FROM public.offline_sync_operations WHERE client_operation_id LIKE 'cba-retention-cross-entity-witness-%')<>4 THEN RAISE EXCEPTION 'RETENTION_STALE_CLAIM_CHANGED_STATE';END IF;
 -- Current token delegates the exact corrected finalizer.
 IF public.powerhub_cba_finalize_expired_subscriber_purge(target,b.claim_token) IS DISTINCT FROM true THEN RAISE EXCEPTION 'RETENTION_TOKEN_FINALIZE_B';END IF;
 IF public.powerhub_cba_finalize_expired_subscriber_purge(target,b.claim_token) IS DISTINCT FROM false OR public.powerhub_cba_reset_subscriber_purge_claim(target,b.claim_token) IS DISTINCT FROM false THEN RAISE EXCEPTION 'RETENTION_TOKEN_FINALIZE_REPLAY_MUTATED';END IF;
 IF EXISTS(SELECT FROM public.powerhub_cba_claim_expired_subscribers(1)) THEN RAISE EXCEPTION 'RETENTION_LEGACY_CLAIM_ADOPTED';END IF;
END $tokens$;
RESET ROLE;
DO $final_state$
BEGIN
 IF EXISTS(SELECT FROM private.cba_subscriber_purge_claims) OR EXISTS(SELECT FROM public.subscribers WHERE id=9000000000001) OR EXISTS(SELECT FROM public.meter_readings WHERE id=9000000000002) OR NOT EXISTS(SELECT FROM public.meter_readings WHERE id=9000000000001 AND subscriber_id=9000000000003) OR NOT EXISTS(SELECT FROM public.subscribers WHERE id=9000000000003 AND purge_started_at=timestamptz '2000-01-01 00:00:00+00') OR EXISTS(SELECT FROM public.offline_sync_operations WHERE client_operation_id IN ('cba-retention-cross-entity-witness-sub','cba-retention-cross-entity-witness-target-reading')) OR (SELECT count(*) FROM public.offline_sync_operations WHERE client_operation_id IN ('cba-retention-cross-entity-witness-unrelated-reading','cba-retention-cross-entity-witness-other-scope'))<>2 THEN RAISE EXCEPTION 'RETENTION_TOKEN_FINAL_CUSTODY_MISMATCH';END IF;
 RAISE NOTICE 'PR359_CBA_RETENTION_TOKEN_CUSTODY_ROLLBACK_PASS stale_reset_denied=true stale_finalize_denied=true exact_claim_finalized=true other_scope_preserved=true legacy_claim_not_adopted=true owner_only_token=true no_activation=true';
END $final_state$;
ROLLBACK;
