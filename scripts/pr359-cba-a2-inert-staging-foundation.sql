-- Forward-only schema candidate for isolated rehearsal, not a cutover or hosted migration.
-- The caller must hold the release lock and own the transaction, with the managed policy
-- snapshots on both sides. No active writer, trigger, queue, grants or legacy adoption.
-- Fence concurrent trigger DDL before testing the payment parent. NOWAIT
-- preserves the legacy path if a writer is already active.
LOCK TABLE public.payments IN SHARE ROW EXCLUSIVE MODE NOWAIT;
DO $inert_a2_preflight$
DECLARE missing jsonb;
BEGIN
 SELECT jsonb_agg(jsonb_build_array(r.table_name,r.column_name,r.column_type) ORDER BY r.table_name,r.column_name)
 INTO missing
 FROM (VALUES
   ('payments','id','bigint'),('payments','tenant_id','bigint'),('payments','site_id','bigint'),
   ('payments','status','text'),('payments','payment_purpose','text'),
   ('notification_messages','id','bigint'),('notification_messages','tenant_id','bigint'),
   ('notification_messages','site_id','bigint'),('notification_messages','status','text'),
   ('powerhub_message_automations','id','bigint'),('powerhub_message_automations','tenant_id','bigint'),
   ('powerhub_message_automations','site_id','bigint'),('powerhub_message_automations','archived_at','timestamp with time zone'),
   ('powerhub_message_automations','event_type','text'),('powerhub_message_automations','send_type','text'),
   ('powerhub_message_automations','enabled','boolean'),
   ('powerhub_message_automation_runs','id','bigint'),('powerhub_message_automation_runs','tenant_id','bigint'),
   ('powerhub_message_automation_runs','site_id','bigint'),('powerhub_message_automation_runs','status','text')
 ) AS r(table_name,column_name,column_type)
 WHERE NOT EXISTS (
   SELECT 1 FROM pg_catalog.pg_class c JOIN pg_catalog.pg_attribute a ON a.attrelid=c.oid
   WHERE c.oid=pg_catalog.to_regclass('public.'||r.table_name) AND c.relkind='r' AND c.relrowsecurity
     AND a.attname=r.column_name AND a.attnum>0 AND NOT a.attisdropped
     AND pg_catalog.format_type(a.atttypid,a.atttypmod)=r.column_type
 );
 IF missing IS NOT NULL THEN RAISE EXCEPTION 'POWERHUB_A2_FOUNDATION_LEGACY_SHAPE_CHANGED'; END IF;
 -- Direct attachment check, not a claim about indirect or dynamic callers.
 IF EXISTS (
   SELECT 1 FROM pg_catalog.pg_trigger t JOIN pg_catalog.pg_proc p ON p.oid=t.tgfoid
   WHERE t.tgrelid='public.payments'::regclass AND NOT t.tgisinternal
     AND (t.tgname='powerhub_capture_payment_completion_v2'
       OR p.proname='powerhub_capture_payment_completion_v2'
       OR p.prosrc ~* '\m(powerhub_payment_completion_(events|targets)_v2|powerhub_capture_payment_completion_v2)\M')
 ) THEN RAISE EXCEPTION 'POWERHUB_A2_FOUNDATION_V2_PAYMENT_ATTACHMENT_PRESENT'; END IF;
 IF pg_catalog.to_regclass('public.powerhub_payment_completion_events_v2') IS NOT NULL
 OR pg_catalog.to_regclass('public.powerhub_payment_completion_targets_v2') IS NOT NULL
 OR EXISTS (SELECT 1 FROM pg_catalog.pg_attribute a
   WHERE a.attnum>0 AND NOT a.attisdropped AND
    ((a.attrelid='public.notification_messages'::regclass AND a.attname IN ('payment_id','producer_attempt_id'))
      OR (a.attrelid='public.powerhub_message_automation_runs'::regclass AND a.attname='producer_attempt_id')))
 OR pg_catalog.to_regprocedure('public.powerhub_capture_payment_completion_v2()') IS NOT NULL
 THEN RAISE EXCEPTION 'POWERHUB_A2_FOUNDATION_ALREADY_OR_PARTIALLY_INSTALLED'; END IF;
END
$inert_a2_preflight$;

ALTER TABLE public.notification_messages ADD COLUMN payment_id bigint, ADD COLUMN producer_attempt_id uuid;
ALTER TABLE public.powerhub_message_automation_runs ADD COLUMN producer_attempt_id uuid;

CREATE TABLE public.powerhub_payment_completion_events_v2(
 payment_id bigint PRIMARY KEY,
 tenant_id bigint NOT NULL,
 site_id bigint NOT NULL,
 observed_at timestamptz NOT NULL DEFAULT pg_catalog.clock_timestamp()
);
CREATE TABLE public.powerhub_payment_completion_targets_v2(
 payment_id bigint NOT NULL REFERENCES public.powerhub_payment_completion_events_v2(payment_id),
 tenant_id bigint NOT NULL,
 site_id bigint NOT NULL,
 automation_id bigint NOT NULL,
 PRIMARY KEY(payment_id,automation_id)
);
CREATE INDEX powerhub_payment_completion_targets_v2_page_idx
 ON public.powerhub_payment_completion_targets_v2(tenant_id,site_id,automation_id,payment_id);
ALTER TABLE public.powerhub_payment_completion_events_v2 ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.powerhub_payment_completion_targets_v2 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.powerhub_payment_completion_events_v2,public.powerhub_payment_completion_targets_v2
 FROM PUBLIC,anon,authenticated,service_role;

DO $inert_a2_postflight$
BEGIN
 IF EXISTS (
   SELECT 1 FROM pg_catalog.pg_class c
   CROSS JOIN LATERAL pg_catalog.aclexplode(coalesce(c.relacl,pg_catalog.acldefault('r',c.relowner))) a
   WHERE c.oid IN ('public.powerhub_payment_completion_events_v2'::regclass,'public.powerhub_payment_completion_targets_v2'::regclass)
     AND a.grantee<>c.relowner
 ) THEN RAISE EXCEPTION 'POWERHUB_A2_FOUNDATION_UNEXPECTED_GRANT'; END IF;
 IF NOT (SELECT pg_catalog.count(*)=2 FROM pg_catalog.pg_class c WHERE c.relrowsecurity
   AND c.oid IN ('public.powerhub_payment_completion_events_v2'::regclass,'public.powerhub_payment_completion_targets_v2'::regclass))
 THEN RAISE EXCEPTION 'POWERHUB_A2_FOUNDATION_RLS_MISSING'; END IF;
END
$inert_a2_postflight$;
