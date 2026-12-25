-- Run before reporting any V2 counts in the same read-only snapshot.
-- This only verifies the expected trigger attachment shape, not its body,
-- producer inventory, credential isolation or operational authorization.
DO $a2_handoff_catalog$
BEGIN
 IF EXISTS (
   SELECT 1 FROM (VALUES
    ('public.payments','powerhub_capture_payment_completion_v2',21,ARRAY['status']),
    ('public.notification_messages','powerhub_guard_unified_automation_insert_cba',23,
     ARRAY['automation_id','channel','event_type','invoice_id','operation_key','payload','payment_id',
           'producer_attempt_id','recipient','schedule_type','send_type','subscriber_id','template_id','tenant_id'])
   ) AS expected(table_name,routine,kind,columns)
   WHERE NOT EXISTS (
    SELECT FROM pg_catalog.pg_trigger t
    JOIN pg_catalog.pg_proc p ON p.oid=t.tgfoid
    JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace
    WHERE t.tgrelid=pg_catalog.to_regclass(expected.table_name)
      AND t.tgname=expected.routine AND p.proname=expected.routine AND n.nspname='public'
      AND p.pronargs=0 AND p.prorettype='pg_catalog.trigger'::regtype AND NOT p.prosecdef
      AND t.tgenabled IN ('O','A') AND t.tgtype=expected.kind
      AND NOT t.tgisinternal AND t.tgqual IS NULL AND t.tgnargs=0 AND t.tgconstraint=0
      AND ARRAY(SELECT a.attname::text FROM pg_catalog.pg_attribute a WHERE a.attrelid=t.tgrelid
                AND a.attnum=ANY(t.tgattr::smallint[]) AND NOT a.attisdropped ORDER BY a.attname COLLATE "C")=expected.columns
   )
 ) THEN RAISE EXCEPTION 'CB_A_A2_SNAPSHOT_RUNTIME_ATTACHMENTS_UNVERIFIED' USING ERRCODE='55000';
 END IF;
END
$a2_handoff_catalog$;
