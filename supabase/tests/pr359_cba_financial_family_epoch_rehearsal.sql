-- This changes and restores functions only inside the named disposable
-- runtime clone. No migration, manual grant elevation, or hosted install.
BEGIN;
SET LOCAL lock_timeout='5s';
SET LOCAL statement_timeout='15s';
DO $target$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR session_user<>'postgres' OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 THEN RAISE EXCEPTION 'CB_A_FINANCE_BOUND_EPOCH_DISPOSABLE_ONLY'; END IF;
END $target$;
SELECT set_config('powerhub.cba_finance_epoch_fixture_restore', :'cba_finance_restore',true);

\if :cba_finance_restore
\else
CREATE SCHEMA cba_finance_epoch_probe;
REVOKE ALL ON SCHEMA cba_finance_epoch_probe FROM PUBLIC,anon,authenticated,service_role;
GRANT USAGE ON SCHEMA cba_finance_epoch_probe TO service_role;
CREATE TABLE cba_finance_epoch_probe.seal(
 singleton bool PRIMARY KEY CHECK(singleton),db_oid oid NOT NULL,epoch int NOT NULL,
 project_ref text NOT NULL,app_revision text NOT NULL,baseline_sha256 text NOT NULL,is_clean bool NOT NULL);
REVOKE ALL ON TABLE cba_finance_epoch_probe.seal FROM PUBLIC,anon,authenticated,service_role;
INSERT INTO cba_finance_epoch_probe.seal
 SELECT true,oid,2,repeat('c',20),repeat('x',40),repeat('d',64),true
 FROM pg_database WHERE datname=current_database();
CREATE FUNCTION cba_finance_epoch_probe.is_bound_clean() RETURNS bool
 LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $seal$
 SELECT EXISTS(SELECT FROM cba_finance_epoch_probe.seal s JOIN pg_catalog.pg_database d ON d.oid=s.db_oid
  WHERE s.singleton AND s.is_clean AND d.datname=current_database()
  AND (s.epoch,s.project_ref,s.app_revision,s.baseline_sha256)=(2,repeat('c',20),repeat('b',40),repeat('d',64)))
$seal$;
REVOKE ALL ON FUNCTION cba_finance_epoch_probe.is_bound_clean() FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION cba_finance_epoch_probe.is_bound_clean() TO service_role;
\endif

DO $modify$
DECLARE x record; p pg_proc; expected_after text; orig_body text; routine_ddl text; applied integer:=0;
 restoring bool:=current_setting('powerhub.cba_finance_epoch_fixture_restore')::boolean;
 legacy_guard constant text:=$check$IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'CBA_DISPOSABLE_ONLY'; END IF;$check$;
 probe_guard constant text:=$check$IF cba_finance_epoch_probe.is_bound_clean() IS DISTINCT FROM true THEN
  RAISE EXCEPTION 'CB_A_FINANCE_BOUND_EPOCH_MISMATCH' USING ERRCODE='42501'; END IF;$check$;
BEGIN
 IF to_regprocedure('cba_finance_epoch_probe.is_bound_clean()') IS NULL
 OR NOT has_function_privilege('service_role','cba_finance_epoch_probe.is_bound_clean()','EXECUTE')
 OR has_function_privilege('authenticated','cba_finance_epoch_probe.is_bound_clean()','EXECUTE')
 OR has_function_privilege('anon','cba_finance_epoch_probe.is_bound_clean()','EXECUTE')
 OR has_schema_privilege('service_role','cba_finance_epoch_probe','CREATE')
 OR EXISTS(SELECT FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) AS v(priv)
  WHERE has_table_privilege('service_role','cba_finance_epoch_probe.seal',v.priv))
 THEN RAISE EXCEPTION 'CB_A_FINANCIAL_FAMILY_SEAL_ACL_DRIFT'; END IF;
 FOR x IN SELECT * FROM (VALUES
  ('public.powerhub_cba_deposit_application_correction_approve(bigint,bigint,uuid,bigint)'::regprocedure,'a29a0fff2ea12b66f469ea808999611c61d5423add5d4ef960ffd125dd7b0b31'),
  ('public.powerhub_cba_deposit_application_correction_preview(bigint,bigint,uuid,bigint)'::regprocedure,'cfc4f19bc15ee9f2df1f1cc67cd5fcfb176d6a79612212f34cc0590ef1322dc1'),
  ('public.powerhub_cba_deposit_application_correction_request(bigint,bigint,bigint,bigint,uuid,text)'::regprocedure,'4c2e31051b6261074467b6911ecbae00880e6b842e081c7acb99006fbab8e0b3'),
  ('public.powerhub_cba_deposit_application_reversal_payload(bigint,bigint,bigint)'::regprocedure,'24d8a5006ea4fd7b6f0aace60bf65d59ce34885185ea4511ab640bb0048b6f1e'),
  ('public.powerhub_cba_deposit_receipt_correction_approve(bigint,bigint,uuid,bigint)'::regprocedure,'6fc33f434d4a820a37d965422871081c81df1c7af098fd9aa2af3e483fa9eb37'),
  ('public.powerhub_cba_deposit_receipt_correction_request(bigint,bigint,bigint,bigint,uuid,text,text)'::regprocedure,'ed57b624199cc7822492e0bcc760e8d3c9e142d686fc383c2c4333240a28dfdd'),
  ('public.powerhub_cba_deposit_receipt_lot_balance(bigint,bigint,bigint,bigint,timestamp with time zone)'::regprocedure,'b7b56db212214a54b3021e109ab1dbcaf10d77cc6d71b3d0360b1ecf0da3cd08'),
  ('public.powerhub_cba_deposit_refund_recovery_approve(bigint,bigint,uuid,bigint)'::regprocedure,'d58d8b879dbdc6dc7df4c32aa576261b4bc30dc2994b94c315b739c177d10ac5'),
  ('public.powerhub_cba_deposit_refund_recovery_request(bigint,bigint,bigint,bigint,uuid,text,text)'::regprocedure,'7beec289677a64a842e4b1b741e94bf5c13d03edf0c7e462903e5efb3f280cee'),
  ('public.powerhub_cba_deposit_unused_receipt_source(bigint,bigint,bigint)'::regprocedure,'b44da6077d842892993b9f7b0ad496a84f7e3301c2723c053ba7aa07d00aecc2')
 ) expected(signature,archived_sha256) LOOP
  SELECT fn.* INTO STRICT p FROM pg_proc fn WHERE fn.oid=x.signature AND pg_get_userbyid(fn.proowner)='postgres';
  IF NOT has_function_privilege('service_role',p.oid,'EXECUTE')
  OR has_function_privilege('authenticated',p.oid,'EXECUTE') OR has_function_privilege('anon',p.oid,'EXECUTE')
  THEN RAISE EXCEPTION 'CB_A_FINANCE_BOUND_ROUTINE_ACL_DRIFT'; END IF;
  orig_body:=CASE WHEN restoring THEN replace(p.prosrc,probe_guard,legacy_guard) ELSE p.prosrc END;
  IF encode(sha256(convert_to(orig_body,'UTF8')),'hex')<>x.archived_sha256
  OR cardinality(string_to_array(orig_body,legacy_guard))<>2
  OR (restoring AND cardinality(string_to_array(p.prosrc,probe_guard))<>2)
  THEN RAISE EXCEPTION 'CB_A_FINANCE_BOUND_ARCHIVE_DRIFT: %',x.signature; END IF;
  expected_after:=CASE WHEN restoring THEN orig_body ELSE replace(orig_body,legacy_guard,probe_guard) END;
  routine_ddl:=pg_get_functiondef(p.oid);
  EXECUTE CASE WHEN restoring THEN replace(routine_ddl,probe_guard,legacy_guard)
    ELSE replace(routine_ddl,legacy_guard,probe_guard) END;
  IF NOT EXISTS (SELECT FROM pg_proc changed WHERE changed.oid=p.oid
   AND to_jsonb(changed)-'prosrc'=to_jsonb(p)-'prosrc' AND changed.prosrc=expected_after)
  THEN RAISE EXCEPTION 'CB_A_FINANCE_BOUND_ROUTINE_METADATA_DRIFT'; END IF;
  applied:=applied+1;
 END LOOP;
 IF applied<>10 THEN RAISE EXCEPTION 'CB_A_FINANCE_BOUND_ROUTINE_COUNT_DRIFT'; END IF;
END $modify$;

\if :cba_finance_restore
DROP FUNCTION cba_finance_epoch_probe.is_bound_clean();
DROP TABLE cba_finance_epoch_probe.seal;
DROP SCHEMA cba_finance_epoch_probe;
COMMIT;
\echo PR359_CBA_FINANCIAL_FAMILY_ARCHIVED_GUARDS_RESTORED count=10 hosted=false
\else
SET LOCAL ROLE service_role;
DO $deny$
DECLARE call_sql text; n int:=0;
BEGIN
 IF cba_finance_epoch_probe.is_bound_clean() THEN RAISE EXCEPTION 'CB_A_FINANCE_WRONG_REVISION_TRUSTED'; END IF;
 FOREACH call_sql IN ARRAY ARRAY[
  'SELECT public.powerhub_cba_deposit_application_correction_approve(NULL::bigint,NULL::bigint,NULL::uuid,NULL::bigint)',
  'SELECT public.powerhub_cba_deposit_application_correction_preview(NULL::bigint,NULL::bigint,NULL::uuid,NULL::bigint)',
  'SELECT public.powerhub_cba_deposit_application_correction_request(NULL::bigint,NULL::bigint,NULL::bigint,NULL::bigint,NULL::uuid,NULL::text)',
  'SELECT public.powerhub_cba_deposit_application_reversal_payload(NULL::bigint,NULL::bigint,NULL::bigint)',
  'SELECT public.powerhub_cba_deposit_receipt_correction_approve(NULL::bigint,NULL::bigint,NULL::uuid,NULL::bigint)',
  'SELECT public.powerhub_cba_deposit_receipt_correction_request(NULL::bigint,NULL::bigint,NULL::bigint,NULL::bigint,NULL::uuid,NULL::text,NULL::text)',
  'SELECT public.powerhub_cba_deposit_receipt_lot_balance(NULL::bigint,NULL::bigint,NULL::bigint,NULL::bigint,NULL::timestamp with time zone)',
  'SELECT public.powerhub_cba_deposit_refund_recovery_approve(NULL::bigint,NULL::bigint,NULL::uuid,NULL::bigint)',
  'SELECT public.powerhub_cba_deposit_refund_recovery_request(NULL::bigint,NULL::bigint,NULL::bigint,NULL::bigint,NULL::uuid,NULL::text,NULL::text)',
  'SELECT public.powerhub_cba_deposit_unused_receipt_source(NULL::bigint,NULL::bigint,NULL::bigint)'
 ] LOOP
  BEGIN
   EXECUTE call_sql;
   RAISE EXCEPTION 'CB_A_FINANCE_MISMATCH_DID_NOT_DENY';
  EXCEPTION WHEN insufficient_privilege THEN
   IF SQLERRM<>'CB_A_FINANCE_BOUND_EPOCH_MISMATCH' THEN RAISE; END IF;
  END;
  n:=n+1;
 END LOOP;
 IF n<>10 THEN RAISE EXCEPTION 'CB_A_FINANCE_NEGATIVE_COVERAGE_DRIFT'; END IF;
END $deny$;
RESET ROLE;
UPDATE cba_finance_epoch_probe.seal SET app_revision=repeat('b',40);
SET LOCAL ROLE service_role;
DO $admitted$
BEGIN
 IF NOT cba_finance_epoch_probe.is_bound_clean() THEN RAISE EXCEPTION 'CB_A_FINANCE_MATCHING_SEAL_DENIED'; END IF;
END $admitted$;
RESET ROLE;
COMMIT;
\echo PR359_CBA_FINANCIAL_FAMILY_BOUND_EPOCH_ADMISSION_PASS wrong_revision_denied=10 runtime_seal_read_only=true archived_acl_preserved=true hosted=false
\endif
