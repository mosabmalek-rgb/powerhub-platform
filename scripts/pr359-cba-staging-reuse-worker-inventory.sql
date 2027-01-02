-- Read-only same-snapshot inventory: no HTTP execution, provider query,
-- payload, recipient, URL, credential, or operator identity is returned.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path=pg_catalog;
SET LOCAL statement_timeout='10s';
SET LOCAL lock_timeout='2s';
DO $reuse_visibility$
DECLARE r regclass;
BEGIN
 FOREACH r IN ARRAY ARRAY['cron.job'::regclass,'cron.job_run_details'::regclass,
  'net.http_request_queue'::regclass,'net._http_response'::regclass,'public.notification_messages'::regclass,
  'public.powerhub_message_automation_runs'::regclass,'public.sms_dispatch_queue'::regclass] LOOP
  IF NOT has_table_privilege(r,'SELECT') OR row_security_active(r) THEN
   RAISE EXCEPTION 'POWERHUB_REUSE_WORKER_VISIBILITY_UNVERIFIED' USING ERRCODE='42501';
  END IF;
 END LOOP;
END
$reuse_visibility$;
WITH registered_launcher AS (
 SELECT setting,pending_restart
 FROM pg_catalog.pg_settings
 WHERE name='cron.launch_active_jobs' AND context='sighup'
   AND EXISTS (SELECT FROM pg_catalog.pg_extension WHERE extname='pg_cron')
), whatsapp_collisions AS (
 -- The status-only receiver correlates by tenant, channel and exact provider ID.
 -- Count conflicts even if an older duplicate has no local request timestamp.
 SELECT tenant_id,provider_message_id,count(*) AS affected_rows
 FROM public.notification_messages
 WHERE channel='whatsapp' AND tenant_id IS NOT NULL
   AND provider_message_id IS NOT NULL AND btrim(provider_message_id::text)<>''
 GROUP BY tenant_id,provider_message_id HAVING count(*)>1
)
SELECT jsonb_build_object(
 'format','powerhub-staging-reuse-worker-inventory-v6',
 'snapshot_at',transaction_timestamp(),
 'read_only',current_setting('transaction_read_only')::boolean,
 -- Only the registered pg_cron server setting counts; not a placeholder
 -- from a synthetic database, a local setting, or an unapplied change.
 'cron_launcher_setting_verified',EXISTS(SELECT FROM registered_launcher WHERE setting IN ('on','off')),
 'cron_launcher_disabled',EXISTS(SELECT FROM registered_launcher WHERE setting='off' AND pending_restart IS FALSE),
 'local_scheduler_quiescence_proved',false,
 'cron_active_or_unknown',(SELECT count(*) FROM cron.job WHERE active IS DISTINCT FROM false),
 'cron_inflight_or_open',(SELECT count(*) FROM cron.job_run_details WHERE end_time IS NULL OR status IN ('starting','connecting','sending','running')),
 'net_requests_still_queued',(SELECT count(*) FROM net.http_request_queue),
 -- Responses are retained metadata, unlinked to workers and not delivery evidence.
 'net_responses_retained',(SELECT count(*) FROM net._http_response),
 'net_responses_last_hour',(SELECT count(*) FROM net._http_response
   WHERE created BETWEEN transaction_timestamp()-interval '1 hour' AND transaction_timestamp()),
 'net_responses_transport_unconfirmed',(SELECT count(*) FROM net._http_response
   WHERE (status_code BETWEEN 200 AND 299 AND timed_out IS FALSE) IS DISTINCT FROM true),
 'net_responses_linked_to_worker',false,
 'legacy_automation_status_counts',(SELECT coalesce(jsonb_object_agg(status,rows),'{}'::jsonb)
   FROM (SELECT CASE WHEN status::text IN ('pending','processing','queued','running','completed','skipped','needs_review','submitted','sent','delivered','read','failed','cancelled') THEN status::text ELSE '(other)' END AS status,count(*) AS rows FROM public.powerhub_message_automation_runs GROUP BY 1)s),
 'notification_status_counts',(SELECT coalesce(jsonb_object_agg(status,rows),'{}'::jsonb)
   FROM (SELECT CASE WHEN status::text IN ('pending','processing','queued','running','completed','skipped','needs_review','submitted','sent','delivered','read','failed','cancelled') THEN status::text ELSE '(other)' END AS status,count(*) AS rows FROM public.notification_messages GROUP BY 1)s),
 'sms_legacy_status_counts',(SELECT coalesce(jsonb_object_agg(status,rows),'{}'::jsonb)
   FROM (SELECT CASE WHEN status::text IN ('pending','processing','queued','running','completed','skipped','needs_review','submitted','sent','delivered','read','failed','cancelled') THEN status::text ELSE '(other)' END AS status,count(*) AS rows FROM public.sms_dispatch_queue GROUP BY 1)s),
 'whatsapp_ambiguous_provider_keys',(SELECT count(*) FROM whatsapp_collisions),
 'whatsapp_rows_with_ambiguous_provider_keys',(SELECT coalesce(sum(affected_rows),0) FROM whatsapp_collisions),
 'provider_requests_with_future_start',(SELECT count(*) FROM public.notification_messages
   WHERE provider_request_started_at>transaction_timestamp()),
 'open_or_unclear_provider_requests',(SELECT count(*) FROM public.notification_messages n WHERE n.provider_request_started_at IS NOT NULL
   -- A local failure/cancellation cannot by itself settle a started request.
   -- A positive status without a correlation ID is also not a resolved local record.
   AND (status IS NULL OR status::text NOT IN ('submitted','sent','delivered','read')
     OR provider_message_id IS NULL OR btrim(provider_message_id::text)=''
     OR provider_request_started_at>transaction_timestamp()
     OR (n.channel='whatsapp' AND (n.tenant_id IS NULL OR EXISTS (
       SELECT FROM whatsapp_collisions c
       WHERE c.tenant_id=n.tenant_id AND c.provider_message_id=n.provider_message_id))))),
 'external_receivers_verified',false,'external_workers_drained',false,
 'message_dispatch_authorized',false,'release_authorized',false);
ROLLBACK;
