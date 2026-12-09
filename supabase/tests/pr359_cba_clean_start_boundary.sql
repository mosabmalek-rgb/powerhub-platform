-- Read-only clean-start boundary for the disposable historical candidate.
-- No deletion, historical backfill, deployment or authorization.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
DO $clean_start$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN
  RAISE EXCEPTION 'disposable clean-start boundary only';
 END IF;
 IF EXISTS(SELECT 1 FROM public.subscribers)
 OR EXISTS(SELECT 1 FROM public.meter_readings)
 OR EXISTS(SELECT 1 FROM public.invoices)
 OR EXISTS(SELECT 1 FROM public.payments)
 OR EXISTS(SELECT 1 FROM public.account_transactions)
 OR EXISTS(SELECT 1 FROM public.offline_sync_operations)
 OR EXISTS(SELECT 1 FROM public.notification_messages)
 OR EXISTS(SELECT 1 FROM public.powerhub_message_automation_runs)
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_events_v2)
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_targets_v2)
 THEN RAISE EXCEPTION 'CB_A_CLEAN_START_BUSINESS_OR_QUEUE_ROWS_PRESENT'; END IF;
 RAISE NOTICE 'PR359_CBA_CLEAN_START_BOUNDARY_PASS; ten empty business and queue relations; disposable only';
END $clean_start$;
ROLLBACK;
