-- Read-only diagnostic. Run only on an authorized snapshot with the V2
-- schema, with psql -v cba_preflight_tenant_id=<id>. This does not retire,
-- drain, acknowledge, retry, or send anything and is not a cutover decision.
-- No message bodies, recipients, operation keys or provider identifiers.
WITH scope AS (
 SELECT requested.tenant_id,EXISTS(SELECT 1 FROM public.tenants t WHERE t.id=requested.tenant_id) AS tenant_exists
 FROM (SELECT :'cba_preflight_tenant_id'::bigint AS tenant_id) requested
), runs AS (
 SELECT r.automation_id,
   count(*) FILTER (WHERE r.status='processing' AND r.producer_attempt_id IS NULL) AS legacy_processing,
   count(*) FILTER (WHERE r.status='processing' AND r.producer_attempt_id IS NULL
     AND r.lease_until<=statement_timestamp()) AS legacy_processing_expired,
   count(*) FILTER (WHERE r.status<>'processing' AND r.producer_attempt_id IS NULL) AS legacy_terminal,
   count(*) FILTER (WHERE r.status='processing' AND r.producer_attempt_id IS NOT NULL) AS v2_processing,
   count(*) FILTER (WHERE r.status='processing' AND r.producer_attempt_id IS NOT NULL
     AND r.lease_until<=statement_timestamp()) AS v2_processing_expired,
   count(*) FILTER (WHERE r.status='processing' AND r.producer_attempt_id IS NOT NULL
     AND r.lease_until IS NULL) AS v2_processing_missing_lease
 FROM public.powerhub_message_automation_runs r JOIN scope s ON r.tenant_id=s.tenant_id
 GROUP BY r.automation_id
), messages AS (
 SELECT m.automation_id,
   count(*) FILTER (WHERE m.producer_attempt_id IS NULL) AS unfenced_messages,
   count(*) FILTER (WHERE m.producer_attempt_id IS NULL AND m.provider_request_started_at IS NOT NULL) AS unfenced_provider_started,
   count(*) FILTER (WHERE m.producer_attempt_id IS NOT NULL) AS fenced_messages,
   -- A producer fence proves queue ownership, not a resolved provider outcome.
   count(*) FILTER (WHERE m.producer_attempt_id IS NOT NULL AND
     (m.status='needs_review' OR (m.provider_request_started_at IS NOT NULL
       AND m.status IN ('pending','processing')))) AS fenced_provider_unresolved
 FROM public.notification_messages m JOIN scope s ON m.tenant_id=s.tenant_id
 WHERE m.event_type IS DISTINCT FROM 'invoice_issued'
   AND (m.automation_id IS NOT NULL OR m.producer_attempt_id IS NOT NULL OR m.operation_key LIKE 'automation:%')
 GROUP BY m.automation_id
), automation_keys AS (
 SELECT a.id AS automation_id FROM public.powerhub_message_automations a JOIN scope s ON a.tenant_id=s.tenant_id
 UNION SELECT automation_id FROM runs
 UNION SELECT automation_id FROM messages
), observed_keys AS (
 SELECT automation_id FROM automation_keys
 UNION ALL SELECT NULL::bigint WHERE NOT EXISTS(SELECT 1 FROM automation_keys)
)
SELECT s.tenant_id,k.automation_id,
 coalesce(r.legacy_processing,0) AS legacy_processing,
 coalesce(r.legacy_processing_expired,0) AS legacy_processing_expired,
 coalesce(r.legacy_terminal,0) AS legacy_terminal,
 coalesce(r.v2_processing,0) AS v2_processing,
 coalesce(r.v2_processing_expired,0) AS v2_processing_expired,
 coalesce(r.v2_processing_missing_lease,0) AS v2_processing_missing_lease,
 coalesce(m.unfenced_messages,0) AS unfenced_messages,
 coalesce(m.unfenced_provider_started,0) AS unfenced_provider_started,
 coalesce(m.fenced_messages,0) AS fenced_messages,
 CASE WHEN NOT s.tenant_exists THEN 'TENANT_NOT_FOUND'
      WHEN k.automation_id IS NULL AND (coalesce(r.legacy_processing,0)+coalesce(r.legacy_terminal,0)+coalesce(r.v2_processing,0)+coalesce(m.unfenced_messages,0)+coalesce(m.fenced_messages,0))>0 THEN 'AUTOMATION_SCOPE_REQUIRES_RECONCILIATION'
      WHEN k.automation_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.powerhub_message_automations a WHERE a.id=k.automation_id AND a.tenant_id=s.tenant_id) THEN 'AUTOMATION_SCOPE_REQUIRES_RECONCILIATION'
      WHEN r.legacy_processing>0 THEN 'LEGACY_RUN_REQUIRES_RECONCILIATION'
      WHEN m.unfenced_provider_started>0 THEN 'UNFENCED_PROVIDER_ATTEMPT_REQUIRES_RECONCILIATION'
      WHEN m.unfenced_messages>0 THEN 'UNFENCED_MESSAGE_REQUIRES_DISPOSITION'
      WHEN m.fenced_provider_unresolved>0 THEN 'FENCED_PROVIDER_ATTEMPT_REQUIRES_RECONCILIATION'
      WHEN r.v2_processing_missing_lease>0 THEN 'V2_RUN_LEASE_MISSING_REQUIRES_REVIEW'
      WHEN r.v2_processing_expired>0 THEN 'V2_RUN_LEASE_EXPIRED_REQUIRES_REVIEW'
      WHEN r.v2_processing>0 THEN 'V2_RUN_IN_PROGRESS'
      ELSE 'NO_BLOCKER_OBSERVED_IN_SNAPSHOT' END AS disposition,
 false AS cutover_authorized
FROM scope s CROSS JOIN observed_keys k
LEFT JOIN runs r ON r.automation_id IS NOT DISTINCT FROM k.automation_id
LEFT JOIN messages m ON m.automation_id IS NOT DISTINCT FROM k.automation_id
ORDER BY k.automation_id NULLS LAST;
