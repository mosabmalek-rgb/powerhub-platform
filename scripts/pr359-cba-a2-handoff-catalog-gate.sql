-- Run before reporting any V2 counts in the same read-only snapshot.
-- The pinned queue body is disposable-only. No hosted target accepts this
-- proof until a reviewed hosted body exists; producer custody remains separate.
DO $a2_handoff_catalog$
BEGIN
 IF pg_catalog.current_database() NOT IN ('ph_a2_handoff_gate_test','pr359_runtime_integration_test')
 THEN RAISE EXCEPTION 'CB_A_A2_SNAPSHOT_HOSTED_GUARD_UNREVIEWED' USING ERRCODE='55000';
 END IF;
 IF EXISTS (
   SELECT 1 FROM (VALUES
    ('public.payments','powerhub_capture_payment_completion_v2',21,ARRAY['status'],
     'e494dc62a7da25b93ed09a4ae8df3ab51f29a49d083c78fcf781586ef3f84fd4',ARRAY['search_path=public, pg_temp']),
    ('public.notification_messages','powerhub_guard_unified_automation_insert_cba',23,
     ARRAY['automation_id','channel','event_type','invoice_id','operation_key','payload','payment_id',
           'producer_attempt_id','recipient','schedule_type','send_type','subscriber_id','template_id','tenant_id'],
     'f6340059272ce360acdc35c2bccea1e1c29eb910a6f2e1a930bafcd5d900fac1',ARRAY['search_path=pg_catalog, public, pg_temp'])
   ) AS expected(table_name,routine,kind,columns,body_sha,routine_config)
   WHERE NOT EXISTS (
    SELECT FROM pg_catalog.pg_trigger t
    JOIN pg_catalog.pg_proc p ON p.oid=t.tgfoid
    JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace
    WHERE t.tgrelid=pg_catalog.to_regclass(expected.table_name)
      AND t.tgname=expected.routine AND p.proname=expected.routine AND n.nspname='public'
      AND p.pronargs=0 AND p.prorettype='pg_catalog.trigger'::regtype AND NOT p.prosecdef
      AND p.proconfig=expected.routine_config
      AND pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(p.prosrc,'UTF8')),'hex')=expected.body_sha
      AND t.tgenabled='O' AND t.tgtype=expected.kind
      AND NOT t.tgisinternal AND t.tgqual IS NULL AND t.tgnargs=0 AND t.tgconstraint=0
      AND t.tgoldtable IS NULL AND t.tgnewtable IS NULL
      AND (SELECT count(*) FROM pg_catalog.pg_trigger sibling WHERE sibling.tgfoid=p.oid)=1
      AND ARRAY(SELECT a.attname::text FROM pg_catalog.pg_attribute a WHERE a.attrelid=t.tgrelid
                AND a.attnum=ANY(t.tgattr::smallint[]) AND NOT a.attisdropped ORDER BY a.attname COLLATE "C")=expected.columns
   )
 ) THEN RAISE EXCEPTION 'CB_A_A2_SNAPSHOT_RUNTIME_ATTACHMENTS_UNVERIFIED' USING ERRCODE='55000';
 END IF;
END
$a2_handoff_catalog$;
