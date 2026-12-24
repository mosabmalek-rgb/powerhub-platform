-- Counts only, on an authorized snapshot with the V2 schema. Supply one
-- exact legacy automation scope and UTC [start,end) derived independently
-- from the legacy worker's coverage. The entire window must already have
-- elapsed when the reporting transaction began. Use the pinned worker 8602b155
-- (server/powerhub-unified-messaging.ts): its payment branch reads created_at
-- and matches the subscriber by site, without applying subscriber audience
-- or archived filters. Never infer coverage from this report or backfill.
WITH inputs AS (
  SELECT :'cba_legacy_tenant_id'::bigint AS tenant_id,
         :'cba_legacy_site_id'::bigint AS site_id,
         :'cba_legacy_automation_id'::bigint AS automation_id,
         :'cba_legacy_start_utc'::text AS from_utc,
         :'cba_legacy_end_utc'::text AS to_utc
), window_bounds AS (
  SELECT tenant_id,site_id,automation_id,
    CASE WHEN from_utc ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]{1,6})?Z$'
         AND pg_input_is_valid(from_utc,'timestamp with time zone') THEN from_utc::timestamptz END AS starts_at,
    CASE WHEN to_utc ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]{1,6})?Z$'
         AND pg_input_is_valid(to_utc,'timestamp with time zone') THEN to_utc::timestamptz END AS ends_at
  FROM inputs
), visibility AS (
  -- This diagnostic distinguishes no observed gap from a filtered snapshot.
  -- Missing sources or SELECT privileges still fail at query execution.
  SELECT NOT EXISTS (
    SELECT 1 FROM unnest(ARRAY[
      'public.powerhub_message_automations'::regclass, 'public.payments'::regclass,
      'public.subscribers'::regclass, 'public.powerhub_payment_completion_events_v2'::regclass,
      'public.powerhub_payment_completion_targets_v2'::regclass,
      'public.notification_messages'::regclass, 'public.powerhub_message_automation_runs'::regclass
    ]) AS source(relation_oid) WHERE row_security_active(source.relation_oid)
  ) AS full_visibility
), scope AS (
  SELECT w.*, v.full_visibility, v.full_visibility AND EXISTS (
    SELECT 1 FROM public.powerhub_message_automations a
    WHERE a.tenant_id=w.tenant_id AND a.site_id=w.site_id AND a.id=w.automation_id
      AND a.event_type='payment_received' AND a.send_type IN ('automatic','scheduled')
  ) AS known_scope
  FROM window_bounds w CROSS JOIN visibility v
), window_payments AS (
  SELECT p.id,p.tenant_id,p.site_id,p.subscriber_id,p.invoice_id,s.automation_id,p.created_at,
    p.payment_purpose IS NOT DISTINCT FROM 'security_deposit_refund' AS is_refund
  FROM scope s JOIN public.payments p ON p.tenant_id=s.tenant_id AND p.site_id=s.site_id
  JOIN public.subscribers b ON b.tenant_id=p.tenant_id AND b.site_id=p.site_id AND b.id=p.subscriber_id
  WHERE s.known_scope AND s.starts_at<s.ends_at AND s.ends_at<=transaction_timestamp()
    AND p.created_at>=s.starts_at AND p.created_at<s.ends_at
    AND p.id>0 AND p.status='completed'
),
-- An event proves capture, not coverage for this specific automation.
-- A missing target can be intentional, but needs an explicit disposition
-- before the legacy window can be reconciled.
untargeted_events AS (
  SELECT EXISTS (
    SELECT 1 FROM window_payments p
    JOIN public.powerhub_payment_completion_events_v2 e
      ON (e.tenant_id,e.site_id,e.payment_id)=(p.tenant_id,p.site_id,p.id)
    WHERE NOT p.is_refund AND NOT EXISTS (
      SELECT 1 FROM public.powerhub_payment_completion_targets_v2 t
      WHERE (t.tenant_id,t.site_id,t.payment_id,t.automation_id)
        =(p.tenant_id,p.site_id,p.id,p.automation_id)
    )
  ) AS has_gap
), targeted_legacy_receipts AS (
  -- A matching V2 target does not dispose of an existing pre-fence SMS.
  -- Preserve even JSON-only or inconsistent claims for manual reconciliation;
  -- the canonical tuple scopes them without assigning delivery or custody.
  SELECT EXISTS (
    SELECT 1 FROM window_payments p
    JOIN public.powerhub_payment_completion_targets_v2 t
      ON (t.tenant_id,t.site_id,t.payment_id,t.automation_id)
        =(p.tenant_id,p.site_id,p.id,p.automation_id)
    CROSS JOIN LATERAL (SELECT format('automation:%s:payment:%s',p.automation_id,p.id) AS operation_key) k
    JOIN public.notification_messages m ON m.tenant_id=p.tenant_id
      AND m.channel='sms' AND m.event_type='payment_received'
      AND m.producer_attempt_id IS NULL
      AND (m.operation_key=k.operation_key
        OR (m.payload ? 'operationKey' AND m.payload->>'operationKey'=k.operation_key))
    WHERE NOT p.is_refund
  ) AS has_overlap
), candidates AS (
  -- The pinned legacy selector did not filter payment_purpose. Inspect
  -- refunds separately even though they must never be receipt candidates.
  SELECT p.* FROM window_payments p WHERE p.is_refund OR NOT EXISTS (
      SELECT 1 FROM public.powerhub_payment_completion_events_v2 e
      WHERE e.tenant_id=p.tenant_id AND e.site_id=p.site_id AND e.payment_id=p.id
    )
), legacy_evidence AS (
  -- Older JSON-only rows can coexist with the unique canonical column.
  -- A terminal row is not unambiguous if another row claims the same key.
  SELECT p.id, count(*) AS claims,
    count(*) FILTER (WHERE m.automation_id=p.automation_id
        AND (m.site_id IS NULL OR m.site_id=p.site_id)
        AND (m.payment_id IS NULL OR m.payment_id=p.id)
        AND m.subscriber_id=p.subscriber_id AND m.invoice_id IS NOT DISTINCT FROM p.invoice_id
        AND m.operation_key=k.operation_key
        AND m.payload->>'operationKey'=k.operation_key AND m.payload->>'automationId'=p.automation_id::text
        AND jsonb_typeof(m.payload->'occurrenceKey')='string'
        AND btrim(m.payload->>'occurrenceKey')<>''
        -- A receipt predating its payment cannot witness custody of that payment.
        AND m.created_at >= p.created_at
        -- A provider receipt alone does not establish its legacy producer scope.
        AND EXISTS (
          SELECT 1 FROM public.powerhub_message_automation_runs r
          WHERE (r.tenant_id,r.site_id,r.automation_id)=(p.tenant_id,p.site_id,p.automation_id)
            AND r.occurrence_key=m.payload->>'occurrenceKey'
            AND r.producer_attempt_id IS NULL
            -- A same-key placeholder or zero-queue finish cannot witness
            -- receipt custody. A failed run can have queued an earlier page.
            AND r.status IN ('completed','failed')
            AND r.finished_at >= r.started_at
            -- The producer claims the occurrence before inserting the message.
            -- A reused occurrence key cannot prove custody outside this run's interval.
            AND m.created_at BETWEEN r.started_at AND r.finished_at
            AND r.queued > 0 AND r.requested >= r.queued
        )
        AND m.producer_attempt_id IS NULL AND m.status IN ('delivered','read')
        AND nullif(btrim(m.provider_message_id),'') IS NOT NULL
        -- Without provider-account provenance, another same-tenant SMS with
        -- this exact provider receipt makes the attribution nonexclusive.
        AND NOT EXISTS (
          SELECT 1 FROM public.notification_messages receipt
          WHERE receipt.tenant_id=m.tenant_id AND receipt.channel=m.channel
            AND receipt.provider_message_id=m.provider_message_id AND receipt.id<>m.id
        )
    ) AS terminal_claims
  FROM candidates p
  CROSS JOIN LATERAL (SELECT format('automation:%s:payment:%s',p.automation_id,p.id) AS operation_key) k
  JOIN public.notification_messages m ON m.tenant_id=p.tenant_id
    AND m.channel='sms' AND m.event_type='payment_received'
    AND (m.operation_key=k.operation_key OR (m.payload ? 'operationKey' AND m.payload->>'operationKey'=k.operation_key))
  WHERE NOT p.is_refund
  GROUP BY p.id
), counts AS (
  SELECT count(*) FILTER (WHERE NOT p.is_refund) AS missing_event,
    count(*) FILTER (WHERE e.claims=1 AND e.terminal_claims=1) AS exact_legacy_terminal_evidence,
    count(*) FILTER (WHERE e.claims>1) AS ambiguous_legacy_receipts,
    count(*) FILTER (WHERE p.is_refund AND EXISTS (
      SELECT 1 FROM public.notification_messages m
      CROSS JOIN LATERAL (SELECT format('automation:%s:payment:%s',p.automation_id,p.id) AS operation_key) k
      WHERE m.tenant_id=p.tenant_id AND m.channel='sms' AND m.event_type='payment_received'
        AND m.producer_attempt_id IS NULL
        -- A refund claim is an anomaly, never delivery proof. Don't let a missing
        -- indexed key or inconsistent legacy row metadata hide a payload claim.
        AND (m.operation_key=k.operation_key
          OR (m.payload ? 'operationKey' AND m.payload->>'operationKey'=k.operation_key))
    )) AS refund_receipt_anomalies
  FROM candidates p LEFT JOIN legacy_evidence e ON e.id=p.id
)
SELECT s.tenant_id,s.site_id,s.automation_id,
  CASE WHEN s.full_visibility THEN c.missing_event END AS missing_event,
  CASE WHEN s.full_visibility THEN c.exact_legacy_terminal_evidence END AS exact_legacy_terminal_evidence,
  CASE WHEN s.full_visibility THEN c.refund_receipt_anomalies END AS refund_receipt_anomalies,
  CASE WHEN s.full_visibility THEN c.ambiguous_legacy_receipts END AS ambiguous_legacy_receipts,
  CASE WHEN NOT s.full_visibility THEN 'LEGACY_PAYMENT_SOURCE_VISIBILITY_UNVERIFIED'
       WHEN NOT s.known_scope THEN 'LEGACY_PAYMENT_SCOPE_UNVERIFIED'
       WHEN s.starts_at IS NULL OR s.ends_at IS NULL OR s.starts_at>=s.ends_at
         OR s.ends_at>transaction_timestamp()
         THEN 'LEGACY_PAYMENT_WINDOW_UNVERIFIED'
       WHEN c.refund_receipt_anomalies>0 THEN 'LEGACY_REFUND_RECEIPT_REQUIRES_REVIEW'
       WHEN c.ambiguous_legacy_receipts>0 THEN 'LEGACY_PAYMENT_DUPLICATE_RECEIPT_REQUIRES_REVIEW'
       WHEN c.missing_event>c.exact_legacy_terminal_evidence
         THEN 'LEGACY_PAYMENT_SOURCE_REQUIRES_RECONCILIATION'
       WHEN c.missing_event>0 THEN 'LEGACY_PAYMENT_TERMINAL_EVIDENCE_REQUIRES_REVIEW'
       WHEN x.has_overlap THEN 'LEGACY_PAYMENT_V2_OVERLAP_REQUIRES_RECONCILIATION'
       WHEN u.has_gap THEN 'LEGACY_PAYMENT_AUTOMATION_TARGET_REQUIRES_REVIEW'
       ELSE 'NO_EVENT_GAP_OBSERVED_IN_SUPPLIED_WINDOW' END AS disposition,
  false AS cutover_authorized
FROM scope s CROSS JOIN counts c CROSS JOIN untargeted_events u CROSS JOIN targeted_legacy_receipts x;
