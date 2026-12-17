-- Read-only, environment-wide pre-V2 inventory; does not retire or send.
-- The V2 tenant-scoped preflight remains mandatory after schema installation.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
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
), messages AS (
 SELECT count(*)::int AS total,
   count(*) FILTER (WHERE event_type IS DISTINCT FROM 'invoice_issued'
     AND (automation_id IS NOT NULL OR operation_key LIKE 'automation:%'))::int AS automation_messages,
   count(*) FILTER (WHERE provider_request_started_at IS NOT NULL)::int AS provider_started
 FROM public.notification_messages
)
SELECT jsonb_build_object(
 'format','powerhub-cba-hosted-legacy-preflight-v1',
 'fencingColumnsPresent',fencing.columns_present,
 'automationRuns',runs.total,'processingRuns',runs.processing,'expiredProcessingRuns',runs.expired,'processingRunsMissingLease',runs.missing_lease,
 'notificationMessages',messages.total,'automationMessages',messages.automation_messages,'providerStartedMessages',messages.provider_started,
 'legacySmsRows',(SELECT count(*) FROM public.sms_dispatch_queue),
 'scheduleRunRows',(SELECT count(*) FROM public.messaging_schedule_runs),
 'automations',(SELECT count(*) FROM public.powerhub_message_automations),
 'enabledAutomations',(SELECT count(*) FROM public.powerhub_message_automations WHERE enabled AND archived_at IS NULL),
 'cutoverAuthorized',false
)::text FROM fencing CROSS JOIN runs CROSS JOIN messages;
COMMIT;
