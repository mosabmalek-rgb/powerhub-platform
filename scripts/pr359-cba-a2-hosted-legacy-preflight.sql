-- Read-only, environment-wide pre-V2 inventory; does not retire or send.
-- The V2 tenant-scoped preflight remains mandatory after schema installation.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout = '30s';
SET LOCAL lock_timeout = '2s';
-- This is a whole-environment report, not a tenant-visible report.
-- Do not print a misleading zero when a legacy relation is absent or filtered.
DO $visibility$
DECLARE source_name text; source_table regclass;
BEGIN
 FOREACH source_name IN ARRAY ARRAY[
  'public.powerhub_message_automation_runs','public.notification_messages',
  'public.sms_dispatch_queue','public.messaging_schedule_runs','public.powerhub_message_automations'
 ] LOOP
  source_table:=to_regclass(source_name);
  IF source_table IS NULL THEN
   RAISE EXCEPTION 'CB_A_A2_LEGACY_REPORT_SOURCE_UNAVAILABLE: %',source_name USING ERRCODE='42P01';
  END IF;
  IF NOT has_table_privilege(source_table,'SELECT') OR row_security_active(source_table) THEN
   RAISE EXCEPTION 'CB_A_A2_LEGACY_REPORT_FULL_VISIBILITY_REQUIRED' USING ERRCODE='42501';
  END IF;
 END LOOP;
END $visibility$;
WITH fencing AS (
 SELECT count(*)::int AS columns_present FROM information_schema.columns
 WHERE table_schema='public' AND table_name IN ('powerhub_message_automation_runs','notification_messages')
   AND column_name='producer_attempt_id'
), runs AS (
 SELECT count(*)::int AS total,
   count(*) FILTER (WHERE status='processing')::int AS processing,
   count(*) FILTER (WHERE status='processing' AND lease_until<=statement_timestamp())::int AS expired,
   count(*) FILTER (WHERE status='processing' AND lease_until IS NULL)::int AS missing_lease
 FROM public.powerhub_message_automation_runs
), message_identities AS (
 SELECT event_type,automation_id,operation_key,provider_request_started_at,
   (event_type='payment_received' AND channel='sms'
     AND NOT coalesce(operation_key LIKE 'automation:%',false) AND automation_id IS NULL
     AND jsonb_typeof(payload->'operationKey')='string'
     AND payload->>'operationKey' ~ '^automation:[1-9][0-9]*:payment:[1-9][0-9]*$') AS json_only_payment_claim
 FROM public.notification_messages
), messages AS (
 SELECT count(*)::int AS total,
   count(*) FILTER (WHERE event_type IS DISTINCT FROM 'invoice_issued'
     AND (automation_id IS NOT NULL OR operation_key LIKE 'automation:%' OR json_only_payment_claim))::int AS automation_messages,
   count(*) FILTER (WHERE json_only_payment_claim)::int AS json_only_payment_claims,
   count(*) FILTER (WHERE provider_request_started_at IS NOT NULL)::int AS provider_started
 FROM message_identities
)
SELECT jsonb_build_object(
 'format','powerhub-cba-hosted-legacy-preflight-v2',
 'fencingColumnsPresent',fencing.columns_present,
 'automationRuns',runs.total,'processingRuns',runs.processing,'expiredProcessingRuns',runs.expired,'processingRunsMissingLease',runs.missing_lease,
 'notificationMessages',messages.total,'automationMessages',messages.automation_messages,
 'jsonOnlyPaymentReceiptClaims',messages.json_only_payment_claims,'providerStartedMessages',messages.provider_started,
 'legacySmsRows',(SELECT count(*) FROM public.sms_dispatch_queue),
 'scheduleRunRows',(SELECT count(*) FROM public.messaging_schedule_runs),
 'automations',(SELECT count(*) FROM public.powerhub_message_automations),
 'enabledAutomations',(SELECT count(*) FROM public.powerhub_message_automations WHERE enabled AND archived_at IS NULL),
 'cutoverAuthorized',false
)::text FROM fencing CROSS JOIN runs CROSS JOIN messages;
ROLLBACK;
