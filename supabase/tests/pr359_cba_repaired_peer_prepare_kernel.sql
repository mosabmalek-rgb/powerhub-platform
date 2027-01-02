-- Preparation-only kernel for the exact disposable peer. It begins a transaction.
-- The caller must use ON_ERROR_STOP and decide whether to roll back or commit.
-- No lane is approved here. The peer/role/worker guard rejects hosted use.
BEGIN;
SET LOCAL lock_timeout='5s';
SET LOCAL statement_timeout='12s';
DO $target$
BEGIN
 IF current_database()<>'pr359_cba_repaired_package_peer' OR current_user<>'postgres'
 OR session_user<>'postgres' OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR EXISTS(SELECT FROM public.tenants) OR EXISTS(SELECT FROM public.notification_messages)
 OR EXISTS(SELECT FROM powerhub_private.cba_offline_reading_device_fences)
 THEN RAISE EXCEPTION 'CB_A_COMBINED_ADMISSION_DISPOSABLE_ONLY'; END IF;
END $target$;
CREATE SCHEMA cba_combined_admission_probe;
REVOKE ALL ON SCHEMA cba_combined_admission_probe FROM PUBLIC,anon,authenticated,service_role;
GRANT USAGE ON SCHEMA cba_combined_admission_probe TO service_role;
CREATE TABLE cba_combined_admission_probe.target(
 singleton bool PRIMARY KEY CHECK(singleton), database_oid oid NOT NULL, epoch int NOT NULL CHECK(epoch=2),
 project_ref text NOT NULL CHECK(project_ref=repeat('c',20)),
 revision text NOT NULL CHECK(revision ~ '^[0-9a-f]{40}$'),
 repaired_sha text NOT NULL CHECK(repaired_sha ~ '^[0-9a-f]{64}$')
);
CREATE TABLE cba_combined_admission_probe.decision(
 lane text PRIMARY KEY CHECK(lane IN ('finance','offline','queue')),
 database_oid oid NOT NULL, epoch int NOT NULL, project_ref text NOT NULL, revision text NOT NULL,
 repaired_sha text NOT NULL, approved bool NOT NULL DEFAULT false
);
REVOKE ALL ON ALL TABLES IN SCHEMA cba_combined_admission_probe FROM PUBLIC,anon,authenticated,service_role;
INSERT INTO cba_combined_admission_probe.target
 SELECT true,oid,2,repeat('c',20),:'cba_observed_revision',:'cba_observed_repaired_sha'
 FROM pg_database WHERE datname=current_database();
INSERT INTO cba_combined_admission_probe.decision
 SELECT lane,t.database_oid,t.epoch,t.project_ref,t.revision,t.repaired_sha,false
 FROM cba_combined_admission_probe.target t CROSS JOIN unnest(ARRAY['finance','offline','queue']) AS lanes(lane);
CREATE FUNCTION cba_combined_admission_probe.admits(text) RETURNS bool
 LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $admission$
 SELECT EXISTS(
  SELECT FROM cba_combined_admission_probe.target t
  JOIN cba_combined_admission_probe.decision d
  ON (d.database_oid,d.epoch,d.project_ref,d.revision,d.repaired_sha) =
     (t.database_oid,t.epoch,t.project_ref,t.revision,t.repaired_sha)
  JOIN pg_catalog.pg_database p ON p.oid=t.database_oid
  WHERE t.singleton AND d.lane=$1 AND d.approved AND p.datname=current_database()
    -- Read these managed settings under the database-owned Boolean checker.
    -- The original invoker routines and their callers keep their existing ACLs.
    AND current_setting('cron.launch_active_jobs',true) IS NOT DISTINCT FROM 'off'
    AND current_setting('cron.database_name',true) IS NOT DISTINCT FROM 'pr359_cba_cron_idle'
    AND current_setting('pg_net.database_name',true) IS NOT DISTINCT FROM 'pr359_cba_cron_idle'
    AND NOT pg_is_in_recovery()
 );
$admission$;
REVOKE ALL ON FUNCTION cba_combined_admission_probe.admits(text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION cba_combined_admission_probe.admits(text) TO service_role;
-- Mutating offline and queue admissions share one target/decision lock
-- rank. Finance maintains its existing STABLE, read-only admission contract.
CREATE FUNCTION cba_combined_admission_probe.admits_locked(p_lane text) RETURNS bool
 LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $locked$
DECLARE bound cba_combined_admission_probe.target%ROWTYPE;
BEGIN
 IF p_lane IS NULL OR p_lane NOT IN ('finance','offline','queue') THEN RETURN false; END IF;
 SELECT t.* INTO bound FROM cba_combined_admission_probe.target t
 JOIN pg_catalog.pg_database p ON p.oid=t.database_oid
 WHERE t.singleton AND p.datname=current_database()
 AND current_setting('cron.launch_active_jobs',true) IS NOT DISTINCT FROM 'off'
 AND current_setting('cron.database_name',true) IS NOT DISTINCT FROM 'pr359_cba_cron_idle'
 AND current_setting('pg_net.database_name',true) IS NOT DISTINCT FROM 'pr359_cba_cron_idle'
 AND NOT pg_is_in_recovery() FOR SHARE OF t;
 IF NOT FOUND THEN RETURN false; END IF;
 PERFORM 1 FROM cba_combined_admission_probe.decision d
 WHERE d.lane=p_lane AND d.approved AND
 (d.database_oid,d.epoch,d.project_ref,d.revision,d.repaired_sha)=
 (bound.database_oid,bound.epoch,bound.project_ref,bound.revision,bound.repaired_sha)
 FOR SHARE OF d;
 RETURN FOUND;
END;
$locked$;
REVOKE ALL ON FUNCTION cba_combined_admission_probe.admits_locked(text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION cba_combined_admission_probe.admits_locked(text) TO service_role;
-- Status-only/provider-attempt UPDATEs are not all watched by the archived
-- INSERT and producer-column fence. Keep every UPDATE closed until approved.
CREATE FUNCTION cba_combined_admission_probe.guard_queue_update() RETURNS trigger
 LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $guard$
BEGIN
 IF cba_combined_admission_probe.admits_locked('queue') IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_COMBINED_LANE_NOT_APPROVED' USING ERRCODE='42501'; END IF;
 RETURN NEW;
END;
$guard$;
REVOKE ALL ON FUNCTION cba_combined_admission_probe.guard_queue_update() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER cba_combined_queue_dispatch_fence BEFORE UPDATE ON public.notification_messages
 FOR EACH ROW EXECUTE FUNCTION cba_combined_admission_probe.guard_queue_update();

DO $overlay$
DECLARE x record; p pg_proc; old_check text; next_check text; changed int:=0;
 single_line constant text:=$body$IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'CBA_DISPOSABLE_ONLY'; END IF;$body$;
 offline_line constant text:=$body$IF current_database()<>'pr359_runtime_integration_test'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CBA_OFFLINE_FENCE_DISPOSABLE_ONLY' USING ERRCODE='42501'; END IF;$body$;
BEGIN
 FOR x IN SELECT * FROM (VALUES
  ('public.powerhub_cba_deposit_application_correction_approve(bigint,bigint,uuid,bigint)'::regprocedure,'a29a0fff2ea12b66f469ea808999611c61d5423add5d4ef960ffd125dd7b0b31','finance'),
  ('public.powerhub_cba_deposit_application_correction_preview(bigint,bigint,uuid,bigint)'::regprocedure,'cfc4f19bc15ee9f2df1f1cc67cd5fcfb176d6a79612212f34cc0590ef1322dc1','finance'),
  ('public.powerhub_cba_deposit_application_correction_request(bigint,bigint,bigint,bigint,uuid,text)'::regprocedure,'4c2e31051b6261074467b6911ecbae00880e6b842e081c7acb99006fbab8e0b3','finance'),
  ('public.powerhub_cba_deposit_application_reversal_payload(bigint,bigint,bigint)'::regprocedure,'24d8a5006ea4fd7b6f0aace60bf65d59ce34885185ea4511ab640bb0048b6f1e','finance'),
  ('public.powerhub_cba_deposit_receipt_correction_approve(bigint,bigint,uuid,bigint)'::regprocedure,'6fc33f434d4a820a37d965422871081c81df1c7af098fd9aa2af3e483fa9eb37','finance'),
  ('public.powerhub_cba_deposit_receipt_correction_request(bigint,bigint,bigint,bigint,uuid,text,text)'::regprocedure,'ed57b624199cc7822492e0bcc760e8d3c9e142d686fc383c2c4333240a28dfdd','finance'),
  ('public.powerhub_cba_deposit_receipt_lot_balance(bigint,bigint,bigint,bigint,timestamp with time zone)'::regprocedure,'b7b56db212214a54b3021e109ab1dbcaf10d77cc6d71b3d0360b1ecf0da3cd08','finance'),
  ('public.powerhub_cba_deposit_refund_recovery_approve(bigint,bigint,uuid,bigint)'::regprocedure,'d58d8b879dbdc6dc7df4c32aa576261b4bc30dc2994b94c315b739c177d10ac5','finance'),
  ('public.powerhub_cba_deposit_refund_recovery_request(bigint,bigint,bigint,bigint,uuid,text,text)'::regprocedure,'7beec289677a64a842e4b1b741e94bf5c13d03edf0c7e462903e5efb3f280cee','finance'),
  ('public.powerhub_cba_deposit_unused_receipt_source(bigint,bigint,bigint)'::regprocedure,'b44da6077d842892993b9f7b0ad496a84f7e3301c2723c053ba7aa07d00aecc2','finance'),
  ('public.powerhub_cba_reserve_offline_reading_device(uuid,uuid,timestamp with time zone,timestamp with time zone)'::regprocedure,'27aeaf99870d2e81f51b696085d3c3d8b862c4aa05639f26191d05757fd6745a','offline'),
  ('public.powerhub_guard_unified_automation_insert_cba()'::regprocedure,'f6340059272ce360acdc35c2bccea1e1c29eb910a6f2e1a930bafcd5d900fac1','queue')
 ) AS expected(sig,archived_sha256,lane) LOOP
  SELECT f.* INTO STRICT p FROM pg_proc f WHERE f.oid=x.sig AND pg_get_userbyid(f.proowner)='postgres';
  old_check:=CASE WHEN x.lane='offline' THEN offline_line ELSE single_line END;
  next_check:=format($guard$IF cba_combined_admission_probe.%I(%L) IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'CB_A_COMBINED_LANE_NOT_APPROVED' USING ERRCODE='42501'; END IF;$guard$,CASE WHEN x.lane='finance' AND p.proname NOT IN ('powerhub_cba_deposit_application_correction_request','powerhub_cba_deposit_application_correction_approve','powerhub_cba_deposit_receipt_correction_request','powerhub_cba_deposit_receipt_correction_approve','powerhub_cba_deposit_refund_recovery_request','powerhub_cba_deposit_refund_recovery_approve') THEN 'admits' ELSE 'admits_locked' END,x.lane);
  IF encode(sha256(convert_to(p.prosrc,'UTF8')),'hex')<>x.archived_sha256
  OR cardinality(string_to_array(p.prosrc,old_check))<>2
  OR has_function_privilege('anon',p.oid,'EXECUTE') OR has_function_privilege('authenticated',p.oid,'EXECUTE')
  OR has_function_privilege('service_role',p.oid,'EXECUTE') IS DISTINCT FROM (x.lane<>'queue')
  THEN RAISE EXCEPTION 'CB_A_COMBINED_ARCHIVED_DEFINITION_DRIFT: %',x.sig; END IF;
  IF x.lane='queue' AND NOT EXISTS(SELECT FROM pg_trigger g WHERE g.tgfoid=x.sig
   AND g.tgrelid='public.notification_messages'::regclass AND g.tgtype=23 AND NOT g.tgisinternal AND g.tgenabled='O')
  THEN RAISE EXCEPTION 'CB_A_COMBINED_QUEUE_TRIGGER_DRIFT'; END IF;
  EXECUTE replace(pg_get_functiondef(p.oid),old_check,next_check);
  IF NOT EXISTS(SELECT FROM pg_proc f WHERE f.oid=p.oid AND to_jsonb(f)-'prosrc'=to_jsonb(p)-'prosrc'
   AND f.prosrc=replace(p.prosrc,old_check,next_check))
  THEN RAISE EXCEPTION 'CB_A_COMBINED_METADATA_DRIFT'; END IF;
  changed:=changed+1;
 END LOOP;
 IF changed<>12 THEN RAISE EXCEPTION 'CB_A_COMBINED_SCOPE_DRIFT'; END IF;
END $overlay$;
-- Keep three STABLE finance helpers and preview read semantics unchanged.
-- The finite real mutation callers also acquire target/decision custody
-- before the business mutation; original 12 guarded functions remain pinned.
DO $finance_writers$
DECLARE x record; p pg_proc; changed int:=0;
 guard constant text := $g$IF cba_combined_admission_probe.admits_locked('finance') IS DISTINCT FROM true THEN RAISE EXCEPTION 'CB_A_COMBINED_LANE_NOT_APPROVED' USING ERRCODE='42501'; END IF;$g$;
BEGIN
 FOR x IN SELECT * FROM (VALUES
 ('public.powerhub_refund_subscriber_security_deposit(bigint,bigint,bigint,bigint,numeric,text,bigint,text,text,uuid,boolean)'::regprocedure,'3b91661ac04adcdaacdcb17b5b441b0453b73174b446244417176cb7fbaaa9c8',E'begin\n  if p_client_operation_id',E'begin\n  '||guard||E'\n  if p_client_operation_id',true),
 ('public.powerhub_financial_gl_post_source(bigint,bigint,text,bigint,bigint)'::regprocedure,'447262d13f0f7371661c22a2a07ff7b1a62df3f93478e3b0b67c22e6436287e0',' v_plan:=public.powerhub_financial_gl_source_plan(',E' IF p_source_type IN (''invoice'',''payment'',''deposit_application'',''deposit_application_reversal'') THEN\n  '||guard||E'\n END IF;\n v_plan:=public.powerhub_financial_gl_source_plan(',false),
 ('public.powerhub_financial_gl_recognize_billed_service(bigint,bigint,bigint,text,bigint)'::regprocedure,'a565b50050dd5752c5626c7bf7b1b54365797ceb008561e70e0c4200da70dc3e',$a$ v_month:=(p_period||'-01')::date;$a$,' '||guard||E'\n'||$a$ v_month:=(p_period||'-01')::date;$a$,false)
 ) AS expected(sig,sha,anchor,replacement,security_definer) LOOP
  SELECT f.* INTO STRICT p FROM pg_proc f WHERE f.oid=x.sig AND pg_get_userbyid(f.proowner)='postgres';
  IF encode(sha256(convert_to(p.prosrc,'UTF8')),'hex')<>x.sha OR cardinality(string_to_array(p.prosrc,x.anchor))<>2 OR p.provolatile<>'v' OR p.prosecdef IS DISTINCT FROM x.security_definer OR has_function_privilege('anon',p.oid,'EXECUTE') OR has_function_privilege('authenticated',p.oid,'EXECUTE') OR NOT has_function_privilege('service_role',p.oid,'EXECUTE')
  THEN RAISE EXCEPTION 'CB_A_FINANCE_WRITER_DEFINITION_DRIFT: %',x.sig; END IF;
  EXECUTE replace(pg_get_functiondef(p.oid),x.anchor,x.replacement);
  IF NOT EXISTS(SELECT FROM pg_proc f WHERE f.oid=p.oid AND to_jsonb(f)-'prosrc'=to_jsonb(p)-'prosrc' AND f.prosrc=replace(p.prosrc,x.anchor,x.replacement))
  THEN RAISE EXCEPTION 'CB_A_FINANCE_WRITER_METADATA_DRIFT: %',x.sig; END IF;
  changed:=changed+1;
 END LOOP;
 IF changed<>3 THEN RAISE EXCEPTION 'CB_A_FINANCE_WRITER_SCOPE_DRIFT'; END IF;
END $finance_writers$;


SET LOCAL ROLE service_role;
DO $all_closed$
DECLARE stmt text; n int:=0;
BEGIN
 IF EXISTS (SELECT FROM unnest(ARRAY['finance','offline','queue','unexpected',NULL]) AS lanes(lane)
           WHERE cba_combined_admission_probe.admits(lane))
 OR EXISTS(SELECT FROM unnest(ARRAY['finance','offline','queue','unexpected',NULL]) AS lanes(lane) WHERE cba_combined_admission_probe.admits_locked(lane))
 OR NOT has_function_privilege('service_role','cba_combined_admission_probe.admits_locked(text)','EXECUTE')
 OR has_function_privilege('anon','cba_combined_admission_probe.admits_locked(text)','EXECUTE')
 OR has_function_privilege('authenticated','cba_combined_admission_probe.admits_locked(text)','EXECUTE')
 OR pg_has_role('service_role','pg_read_all_settings','USAGE')
 OR has_schema_privilege('service_role','cba_combined_admission_probe','CREATE')
 OR has_schema_privilege('authenticated','cba_combined_admission_probe','USAGE')
 OR has_schema_privilege('anon','cba_combined_admission_probe','USAGE')
 OR EXISTS(SELECT FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) AS p(priv)
   WHERE has_table_privilege('service_role','cba_combined_admission_probe.target',p.priv)
      OR has_table_privilege('service_role','cba_combined_admission_probe.decision',p.priv))
 THEN RAISE EXCEPTION 'CB_A_COMBINED_ACL_OR_DEFAULT_STATE'; END IF;
 FOREACH stmt IN ARRAY ARRAY[
  'SELECT public.powerhub_cba_deposit_application_correction_approve(NULL::bigint,NULL::bigint,NULL::uuid,NULL::bigint)',
  'SELECT public.powerhub_cba_deposit_application_correction_preview(NULL::bigint,NULL::bigint,NULL::uuid,NULL::bigint)',
  'SELECT public.powerhub_cba_deposit_application_correction_request(NULL::bigint,NULL::bigint,NULL::bigint,NULL::bigint,NULL::uuid,NULL::text)',
  'SELECT public.powerhub_cba_deposit_application_reversal_payload(NULL::bigint,NULL::bigint,NULL::bigint)',
  'SELECT public.powerhub_cba_deposit_receipt_correction_approve(NULL::bigint,NULL::bigint,NULL::uuid,NULL::bigint)',
  'SELECT public.powerhub_cba_deposit_receipt_correction_request(NULL::bigint,NULL::bigint,NULL::bigint,NULL::bigint,NULL::uuid,NULL::text,NULL::text)',
  'SELECT public.powerhub_cba_deposit_receipt_lot_balance(NULL::bigint,NULL::bigint,NULL::bigint,NULL::bigint,NULL::timestamp with time zone)',
  'SELECT public.powerhub_cba_deposit_refund_recovery_approve(NULL::bigint,NULL::bigint,NULL::uuid,NULL::bigint)',
  'SELECT public.powerhub_cba_deposit_refund_recovery_request(NULL::bigint,NULL::bigint,NULL::bigint,NULL::bigint,NULL::uuid,NULL::text,NULL::text)',
  'SELECT public.powerhub_cba_deposit_unused_receipt_source(NULL::bigint,NULL::bigint,NULL::bigint)',
  'SELECT public.powerhub_cba_reserve_offline_reading_device(NULL::uuid,NULL::uuid,NULL::timestamp with time zone,NULL::timestamp with time zone)'
 ] LOOP
  BEGIN
   EXECUTE stmt;
   RAISE EXCEPTION 'CB_A_COMBINED_UNAPPROVED_ROUTINE_ENTERED';
  EXCEPTION WHEN insufficient_privilege THEN
   IF SQLERRM<>'CB_A_COMBINED_LANE_NOT_APPROVED' THEN RAISE; END IF;
  END;
  n:=n+1;
 END LOOP;
 IF n<>11 THEN RAISE EXCEPTION 'CB_A_COMBINED_NEGATIVE_COVERAGE'; END IF;
 BEGIN
  PERFORM public.powerhub_refund_subscriber_security_deposit(NULL::bigint,NULL::bigint,NULL::bigint,NULL::bigint,NULL::numeric,NULL::text,NULL::bigint,NULL::text,NULL::text,NULL::uuid,false);
  RAISE EXCEPTION 'CB_A_COMBINED_UNAPPROVED_REFUND_ENTERED';
 EXCEPTION WHEN insufficient_privilege THEN
  IF SQLERRM<>'CB_A_COMBINED_LANE_NOT_APPROVED' THEN RAISE;END IF;
 END;

 BEGIN
  INSERT INTO public.notification_messages(tenant_id,channel,event_type,recipient)
   VALUES(0,'sms','manual','0000000000');
  RAISE EXCEPTION 'CB_A_COMBINED_UNAPPROVED_TRIGGER_ENTERED';
 EXCEPTION WHEN insufficient_privilege THEN
  IF SQLERRM<>'CB_A_COMBINED_LANE_NOT_APPROVED' THEN RAISE; END IF;
 END;
END $all_closed$;
RESET ROLE;
