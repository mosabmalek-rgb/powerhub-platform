-- Read-only diagnostic. Run only on an authorized snapshot with the V2
-- schema, with psql -v cba_preflight_tenant_id=<id>. This does not retire,
-- drain, acknowledge, retry, or send anything and is not a cutover decision.
-- No message bodies, recipients, operation keys or provider identifiers.
WITH visibility AS (
 SELECT NOT EXISTS (
   SELECT 1 FROM unnest(ARRAY[
     'public.tenants'::regclass,
     'public.powerhub_message_automations'::regclass,
     'public.powerhub_message_automation_runs'::regclass,
     'public.powerhub_payment_completion_targets_v2'::regclass,
     'public.powerhub_payment_completion_events_v2'::regclass,
     'public.payments'::regclass,
     'public.subscribers'::regclass,
     'public.invoices'::regclass,
     'public.notification_messages'::regclass
   ]) AS source(relation_oid) WHERE row_security_active(source.relation_oid)
 ) AS full_visibility
), observed_clock AS MATERIALIZED (
 -- Use one observation time even when this report is called inside a
 -- disposable fixture transaction that just finalized a run.
 SELECT clock_timestamp() AS observed_at
), scope AS (
 SELECT requested.tenant_id,EXISTS(SELECT 1 FROM public.tenants t WHERE t.id=requested.tenant_id) AS tenant_exists
 FROM (SELECT :'cba_preflight_tenant_id'::bigint AS tenant_id) requested
 CROSS JOIN visibility v WHERE v.full_visibility
), runs AS (
 SELECT r.automation_id,
   count(*) FILTER (WHERE r.status='processing' AND r.producer_attempt_id IS NULL) AS legacy_processing,
   count(*) FILTER (WHERE r.status='processing' AND r.producer_attempt_id IS NULL
     AND r.lease_until<=statement_timestamp()) AS legacy_processing_expired,
   count(*) FILTER (WHERE r.status<>'processing' AND r.producer_attempt_id IS NULL) AS legacy_terminal,
   -- The pinned worker requires a finished run to anchor its resume floor.
   count(*) FILTER (WHERE r.producer_attempt_id IS NULL AND r.status<>'processing'
     AND (r.started_at IS NULL OR r.finished_at IS NULL OR r.finished_at<r.started_at
       OR r.finished_at>statement_timestamp())) AS legacy_terminal_time_unresolved,
   -- A historical run can lack a branch; that leaves scope unknown rather
   -- than proving delivery or confirming the retained automation's branch.
   count(*) FILTER (WHERE r.producer_attempt_id IS NULL AND NOT EXISTS (
     SELECT 1 FROM public.powerhub_message_automations a
     WHERE a.id=r.automation_id AND a.tenant_id=r.tenant_id AND a.site_id=r.site_id
   )) AS legacy_scope_unresolved,
   count(*) FILTER (WHERE r.status='processing' AND r.producer_attempt_id IS NOT NULL) AS v2_processing,
   count(*) FILTER (WHERE r.status='processing' AND r.producer_attempt_id IS NOT NULL
     AND r.lease_until<=statement_timestamp()) AS v2_processing_expired,
   count(*) FILTER (WHERE r.status='processing' AND r.producer_attempt_id IS NOT NULL
     AND r.lease_until IS NULL) AS v2_processing_missing_lease,
   count(*) FILTER (WHERE r.producer_attempt_id IS NOT NULL AND NOT EXISTS (
     SELECT 1 FROM public.powerhub_message_automations a
     WHERE a.id=r.automation_id AND a.tenant_id=r.tenant_id AND a.site_id=r.site_id
   )) AS v2_scope_unresolved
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
       AND m.status IN ('pending','processing')))) AS fenced_provider_unresolved,
   -- Historical automation messages can have no explicit site. If present,
   -- the message site must match the automation and its occurrence.
   -- A renewed lease may replace the attempt UUID, not the occurrence.
   -- Require the matching scoped V2 occurrence without equating UUIDs.
   count(*) FILTER (WHERE m.producer_attempt_id IS NOT NULL AND NOT EXISTS (
     SELECT 1 FROM public.powerhub_message_automations a
     JOIN public.powerhub_message_automation_runs r ON r.automation_id=a.id
       AND r.tenant_id=a.tenant_id AND r.site_id=a.site_id
     WHERE a.id=m.automation_id AND a.tenant_id=m.tenant_id
       AND (m.site_id IS NULL OR m.site_id=a.site_id)
       AND r.producer_attempt_id IS NOT NULL
       AND jsonb_typeof(m.payload->'occurrenceKey')='string'
       AND btrim(m.payload->>'occurrenceKey')<>''
       AND r.occurrence_key=m.payload->>'occurrenceKey'
       -- A lease takeover resets started_at; a queued row may predate
       -- the latest attempt. A terminal occurrence still needs a real
       -- finish after both anchors. A processing run must remain unended.
       -- Preserve terminal message history; this is not a send decision.
       AND (m.status NOT IN ('pending','processing') OR (
          r.started_at IS NOT NULL AND r.started_at<=(SELECT observed_at FROM observed_clock)
          AND ((r.status='processing' AND r.finished_at IS NULL)
            OR (r.status IN ('completed','failed','skipped')
              AND r.finished_at>=r.started_at AND r.finished_at>=m.created_at
              AND r.finished_at<=(SELECT observed_at FROM observed_clock)))))
   )) AS fenced_occurrence_unresolved,
   -- Pending or processing payment messages must still have the exact
   -- committed source, target and subscriber/invoice binding before cutover.
   -- Terminal history is preserved, including previously reviewed sources.
   count(*) FILTER (WHERE m.producer_attempt_id IS NOT NULL
     AND m.event_type='payment_received' AND m.status IN ('pending','processing')
     AND NOT EXISTS (
       SELECT 1 FROM public.powerhub_message_automations a
       JOIN public.powerhub_payment_completion_targets_v2 t ON t.automation_id=a.id
         AND t.tenant_id=a.tenant_id AND t.site_id=a.site_id
       JOIN public.powerhub_payment_completion_events_v2 e ON e.payment_id=t.payment_id
         AND e.tenant_id=t.tenant_id AND e.site_id=t.site_id
       JOIN public.payments p ON p.id=e.payment_id AND p.tenant_id=e.tenant_id AND p.site_id=e.site_id
       WHERE a.id=m.automation_id AND a.tenant_id=m.tenant_id AND a.event_type='payment_received'
         AND (m.site_id IS NULL OR m.site_id=p.site_id)
         AND p.id=m.payment_id AND p.subscriber_id=m.subscriber_id
         AND p.invoice_id IS NOT DISTINCT FROM m.invoice_id AND p.status='completed'
         AND p.payment_purpose IS DISTINCT FROM 'security_deposit_refund'
         AND m.channel='sms' AND m.operation_key=format('automation:%s:payment:%s',a.id,p.id)
         AND m.payload->>'operationKey'=m.operation_key AND m.payload->>'automationId'=a.id::text
     )) AS fenced_payment_source_unresolved,
   -- Subscriber creation messages can outlive the active subscriber
   -- association. A valid originating occurrence alone is not a
   -- sufficient source for a message still eligible for delivery.
   count(*) FILTER (WHERE m.producer_attempt_id IS NOT NULL
     AND m.event_type='subscriber_reference' AND m.status IN ('pending','processing')
     AND NOT EXISTS (
       SELECT 1 FROM public.powerhub_message_automations a
       JOIN public.subscribers subscriber ON subscriber.tenant_id=a.tenant_id
         AND subscriber.site_id=a.site_id AND subscriber.id=m.subscriber_id
       WHERE a.id=m.automation_id AND a.tenant_id=m.tenant_id AND a.event_type='subscriber_created'
         AND (m.site_id IS NULL OR m.site_id=subscriber.site_id)
         AND subscriber.archived_at IS NULL
         AND m.invoice_id IS NULL AND m.payment_id IS NULL AND m.channel='sms'
         AND m.operation_key=format('automation:%s:subscriber:%s',a.id,subscriber.id)
         AND m.payload->>'operationKey'=m.operation_key AND m.payload->>'automationId'=a.id::text
     )) AS fenced_subscriber_source_unresolved,
   -- Check current reminder eligibility and the exact queued identity.
   -- Use the schedule captured on the message, not a later automation edit.
   count(*) FILTER (WHERE m.producer_attempt_id IS NOT NULL
     AND m.event_type='invoice_overdue' AND m.status IN ('pending','processing')
     AND NOT EXISTS (
       SELECT 1 FROM public.powerhub_message_automations a
       JOIN public.invoices i ON i.tenant_id=a.tenant_id AND i.site_id=a.site_id AND i.id=m.invoice_id
       WHERE a.id=m.automation_id AND a.tenant_id=m.tenant_id AND a.event_type='invoice_overdue'
         AND (m.site_id IS NULL OR m.site_id=i.site_id) AND i.subscriber_id=m.subscriber_id
         AND m.channel='sms' AND m.payment_id IS NULL
         AND m.send_type IN ('automatic','scheduled')
         AND m.operation_key=format('automation:%s:invoice:%s:%s',a.id,i.id,
           CASE WHEN m.send_type='automatic' AND m.schedule_type='none' THEN 'eligible'
                ELSE m.payload->>'occurrenceKey' END)
         AND m.payload->>'operationKey'=m.operation_key AND m.payload->>'automationId'=a.id::text
         AND i.status IN ('issued','partially_paid','overdue') AND i.balance_due>0
         AND i.due_date<=statement_timestamp()
     )) AS fenced_overdue_source_unresolved
 FROM public.notification_messages m JOIN scope s ON m.tenant_id=s.tenant_id
 WHERE m.event_type IS DISTINCT FROM 'invoice_issued'
   AND (m.automation_id IS NOT NULL OR m.producer_attempt_id IS NOT NULL OR m.operation_key LIKE 'automation:%'
     -- Some pre-fence receipts only retained the exact automation key in
     -- their structured payload. Report unresolved custody, never infer
     -- automation identity or a provider result from that payload.
     OR (m.event_type='payment_received' AND m.channel='sms'
       AND jsonb_typeof(m.payload->'operationKey')='string'
       AND m.payload->>'operationKey' ~ '^automation:[1-9][0-9]*:payment:[1-9][0-9]*$'))
 GROUP BY m.automation_id
), payment_targets AS (
 SELECT t.automation_id,
   -- A matched ID is not enough: a retained target for a repurposed
   -- automation, or a refund target, lacks valid payment-message custody.
   count(*) FILTER (WHERE a.id IS NULL OR e.payment_id IS NULL OR p.id IS NULL
     OR a.event_type IS DISTINCT FROM 'payment_received'
     OR a.send_type IS NULL OR a.send_type NOT IN ('automatic','scheduled')
     OR p.status='pending'
     OR p.payment_purpose IS NOT DISTINCT FROM 'security_deposit_refund') AS source_scope_unresolved,
   count(*) FILTER (WHERE a.id IS NOT NULL AND e.payment_id IS NOT NULL AND p.id IS NOT NULL
     AND a.enabled AND a.archived_at IS NULL AND a.event_type='payment_received'
     AND a.send_type IN ('automatic','scheduled') AND p.status='completed'
     AND p.payment_purpose IS DISTINCT FROM 'security_deposit_refund'
     AND NOT EXISTS (
       SELECT 1 FROM public.notification_messages m
       WHERE m.tenant_id=t.tenant_id AND m.automation_id=t.automation_id AND m.payment_id=t.payment_id
         AND (m.site_id IS NULL OR m.site_id=t.site_id)
         AND m.operation_key=format('automation:%s:payment:%s',t.automation_id,t.payment_id)
         AND m.subscriber_id=p.subscriber_id AND m.invoice_id IS NOT DISTINCT FROM p.invoice_id
         AND m.channel='sms' AND m.event_type='payment_received'
         AND m.producer_attempt_id IS NOT NULL AND m.id>0
         AND m.payload->>'operationKey'=m.operation_key AND m.payload->>'automationId'=t.automation_id::text
         AND jsonb_typeof(m.payload->'occurrenceKey')='string'
         AND btrim(m.payload->>'occurrenceKey')<>''
     )) AS eligible_without_fenced_message
 FROM public.powerhub_payment_completion_targets_v2 t JOIN scope s ON s.tenant_id=t.tenant_id
 LEFT JOIN public.powerhub_payment_completion_events_v2 e
   ON e.payment_id=t.payment_id AND e.tenant_id=t.tenant_id AND e.site_id=t.site_id
 LEFT JOIN public.payments p
   ON p.id=e.payment_id AND p.tenant_id=e.tenant_id AND p.site_id=e.site_id
 LEFT JOIN public.powerhub_message_automations a
   ON a.id=t.automation_id AND a.tenant_id=t.tenant_id AND a.site_id=t.site_id
 GROUP BY t.automation_id
), subscriber_backlog AS (
 -- Fresh work has no durable target table for subscriber creation. Use
 -- the same activation floor and audience as the V2 page, but check any
 -- fenced occurrence: exact retries in the same occurrence aren't backlog.
 SELECT a.id AS automation_id
 FROM public.powerhub_message_automations a JOIN scope z ON z.tenant_id=a.tenant_id
 WHERE a.enabled AND a.archived_at IS NULL AND a.event_type='subscriber_created'
   AND a.send_type IN ('automatic','scheduled')
   AND EXISTS (
     SELECT 1 FROM public.subscribers s
     WHERE s.tenant_id=a.tenant_id AND s.site_id=a.site_id AND s.id>0
       AND s.archived_at IS NULL AND s.created_at>=a.created_at
       AND (CASE WHEN jsonb_typeof(a.audience->'subscriberIds')='array'
         THEN jsonb_array_length(a.audience->'subscriberIds')=0 OR EXISTS(
           SELECT 1 FROM jsonb_array_elements_text(a.audience->'subscriberIds') AS e(id)
           WHERE e.id=s.id::text)
         ELSE true END)
       AND (nullif(a.audience->>'serviceStatus','') IS NULL
         OR s.service_status::text=a.audience->>'serviceStatus')
       AND NOT EXISTS (
         SELECT 1 FROM public.notification_messages m
         WHERE m.tenant_id=s.tenant_id AND m.automation_id=a.id
           AND (m.site_id IS NULL OR m.site_id=s.site_id)
           AND m.subscriber_id=s.id AND m.invoice_id IS NULL AND m.payment_id IS NULL
           AND m.operation_key=format('automation:%s:subscriber:%s',a.id,s.id)
           AND m.channel='sms' AND m.event_type='subscriber_reference'
           AND m.producer_attempt_id IS NOT NULL AND m.id>0
           AND m.payload->>'operationKey'=m.operation_key AND m.payload->>'automationId'=a.id::text
           AND jsonb_typeof(m.payload->'occurrenceKey')='string'
           AND btrim(m.payload->>'occurrenceKey')<>''
       )
   )
), payment_event_scope AS (
 -- Journal identity may outlive its source. Even without an automation
 -- target, report a missing, pending, or impermissible refund source at tenant level.
 -- Do not invent a target for a valid event captured while no automation was eligible.
 SELECT EXISTS (
   SELECT 1
   FROM public.powerhub_payment_completion_events_v2 e
   JOIN scope s ON s.tenant_id=e.tenant_id
   WHERE NOT EXISTS (
     SELECT 1 FROM public.payments p
     WHERE p.id=e.payment_id AND p.tenant_id=e.tenant_id AND p.site_id=e.site_id
       AND p.status IS DISTINCT FROM 'pending'
       AND p.payment_purpose IS DISTINCT FROM 'security_deposit_refund'
   )
 ) AS source_unresolved
), automation_keys AS (
 SELECT a.id AS automation_id FROM public.powerhub_message_automations a JOIN scope s ON a.tenant_id=s.tenant_id
 UNION SELECT automation_id FROM runs
 UNION SELECT automation_id FROM messages
 UNION SELECT automation_id FROM payment_targets
), observed_keys AS (
 SELECT automation_id FROM automation_keys
 UNION SELECT NULL::bigint
 WHERE NOT EXISTS(SELECT 1 FROM automation_keys)
    OR EXISTS(SELECT 1 FROM payment_event_scope WHERE source_unresolved)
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
      WHEN k.automation_id IS NULL AND pes.source_unresolved THEN 'PAYMENT_EVENT_SOURCE_REQUIRES_RECONCILIATION'
      WHEN r.legacy_scope_unresolved>0 THEN 'LEGACY_RUN_BRANCH_REQUIRES_RECONCILIATION'
      WHEN r.legacy_terminal_time_unresolved>0 THEN 'LEGACY_RUN_TIME_REQUIRES_RECONCILIATION'
      WHEN r.legacy_processing>0 THEN 'LEGACY_RUN_REQUIRES_RECONCILIATION'
      WHEN m.unfenced_provider_started>0 THEN 'UNFENCED_PROVIDER_ATTEMPT_REQUIRES_RECONCILIATION'
      WHEN m.unfenced_messages>0 THEN 'UNFENCED_MESSAGE_REQUIRES_DISPOSITION'
      WHEN m.fenced_provider_unresolved>0 THEN 'FENCED_PROVIDER_ATTEMPT_REQUIRES_RECONCILIATION'
      WHEN r.v2_scope_unresolved>0 THEN 'V2_RUN_BRANCH_REQUIRES_RECONCILIATION'
      WHEN m.fenced_occurrence_unresolved>0 THEN 'FENCED_MESSAGE_OCCURRENCE_REQUIRES_RECONCILIATION'
      WHEN m.fenced_payment_source_unresolved>0 THEN 'FENCED_PAYMENT_SOURCE_REQUIRES_RECONCILIATION'
      WHEN m.fenced_subscriber_source_unresolved>0 THEN 'FENCED_SUBSCRIBER_SOURCE_REQUIRES_RECONCILIATION'
      WHEN m.fenced_overdue_source_unresolved>0 THEN 'FENCED_OVERDUE_SOURCE_REQUIRES_RECONCILIATION'
      WHEN r.v2_processing_missing_lease>0 THEN 'V2_RUN_LEASE_MISSING_REQUIRES_REVIEW'
      WHEN r.v2_processing_expired>0 THEN 'V2_RUN_LEASE_EXPIRED_REQUIRES_REVIEW'
      WHEN r.v2_processing>0 THEN 'V2_RUN_IN_PROGRESS'
      WHEN pt.source_scope_unresolved>0 THEN 'PAYMENT_TARGET_SOURCE_REQUIRES_RECONCILIATION'
      WHEN pt.eligible_without_fenced_message>0 THEN 'PAYMENT_TARGET_BACKLOG_REQUIRES_REVIEW'
      WHEN sb.automation_id IS NOT NULL THEN 'SUBSCRIBER_CREATION_BACKLOG_REQUIRES_REVIEW'
      ELSE 'NO_BLOCKER_OBSERVED_IN_SNAPSHOT' END AS disposition,
 false AS cutover_authorized
FROM scope s CROSS JOIN observed_keys k CROSS JOIN payment_event_scope pes
LEFT JOIN runs r ON r.automation_id IS NOT DISTINCT FROM k.automation_id
LEFT JOIN messages m ON m.automation_id IS NOT DISTINCT FROM k.automation_id
LEFT JOIN payment_targets pt ON pt.automation_id=k.automation_id
LEFT JOIN subscriber_backlog sb ON sb.automation_id=k.automation_id
UNION ALL
SELECT :'cba_preflight_tenant_id'::bigint, NULL::bigint,
 NULL::bigint, NULL::bigint, NULL::bigint, NULL::bigint, NULL::bigint, NULL::bigint, NULL::bigint, NULL::bigint, NULL::bigint,
 'PREFLIGHT_SOURCE_VISIBILITY_UNVERIFIED', false
FROM visibility WHERE NOT full_visibility
ORDER BY automation_id NULLS LAST;
