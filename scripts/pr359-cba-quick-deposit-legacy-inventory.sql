-- Read-only reconciliation inventory. No individual keys, money, identities,
-- operation bodies or references are returned. Empty counts cannot prove drain.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path=pg_catalog;
SET LOCAL statement_timeout='8s';
SET LOCAL lock_timeout='2s';
DO $visibility$
DECLARE relation regclass;
BEGIN
 FOREACH relation IN ARRAY ARRAY['public.payments'::regclass,
  'public.offline_sync_operations'::regclass,'public.account_transactions'::regclass,
  'public.subscriber_balance_ledger'::regclass] LOOP
  IF NOT has_table_privilege(relation,'SELECT') OR row_security_active(relation)
  THEN RAISE EXCEPTION 'QUICK_DEPOSIT_LEGACY_VISIBILITY_UNVERIFIED' USING ERRCODE='42501'; END IF;
 END LOOP;
END
$visibility$;
WITH quick_payments AS MATERIALIZED (
 SELECT p.*
 FROM public.payments p
 WHERE p.payment_purpose='security_deposit' AND upper(left(p.payment_no,4))='DEP-'
), buckets AS (
 SELECT
  (p.payment_no='DEP-'||p.client_operation_id AND p.client_operation_id ~
    '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$') IS TRUE AS exact_key,
  ((SELECT count(*) FROM public.offline_sync_operations o WHERE lower(o.client_operation_id)=p.client_operation_id)=1
   AND EXISTS(SELECT FROM public.offline_sync_operations o WHERE o.client_operation_id=p.client_operation_id
    AND (o.tenant_id,o.site_id,o.user_id,o.entity_id)=(p.tenant_id,p.site_id,p.collected_by_user_id,p.subscriber_id)
    AND o.operation_type='security_deposit_receipt' AND o.entity_type='subscriber_balance'
    AND o.response->'paymentId'=to_jsonb(p.id) AND o.request_fingerprint ~ '^[0-9a-f]{32}$')) AS bound_record,
  ((SELECT count(*) FROM public.account_transactions t WHERE t.related_payment_id=p.id AND t.transaction_type='deposit')=1
   AND (SELECT count(*) FROM public.subscriber_balance_ledger l WHERE l.payment_id=p.id AND l.balance_type='security_deposit' AND l.entry_type='receipt')=1
   AND EXISTS(SELECT FROM public.account_transactions t JOIN public.subscriber_balance_ledger l ON l.payment_id=t.related_payment_id
    WHERE t.related_payment_id=p.id AND t.transaction_type='deposit'
      AND (t.tenant_id,t.site_id,t.created_by_user_id,t.amount)=(p.tenant_id,p.site_id,p.collected_by_user_id,p.amount)
      AND l.balance_type='security_deposit' AND l.entry_type='receipt' AND l.direction='credit'
      AND (l.tenant_id,l.site_id,l.subscriber_id,l.created_by_user_id,l.amount)=(p.tenant_id,p.site_id,p.subscriber_id,p.collected_by_user_id,p.amount)
      AND l.metadata->>'companyAccountId'=t.account_id::text
      AND l.idempotency_key='security-deposit:receipt:'||p.client_operation_id)) AS bound_original_effects
 FROM quick_payments p
), unmatched AS (
 SELECT count(*) AS total FROM public.offline_sync_operations o
 WHERE o.operation_type='security_deposit_receipt'
 AND NOT EXISTS(SELECT FROM public.payments p
  WHERE (p.tenant_id,p.site_id,p.collected_by_user_id,p.subscriber_id)=(o.tenant_id,o.site_id,o.user_id,o.entity_id)
    AND p.client_operation_id=o.client_operation_id AND p.payment_purpose='security_deposit'
    AND o.response->'paymentId'=to_jsonb(p.id))
)
SELECT jsonb_build_object(
 'format','powerhub-quick-deposit-legacy-inventory-v1',
 'read_only',current_setting('transaction_read_only')::boolean,
 'snapshot_at',transaction_timestamp(),
 'quick_like_payments',(SELECT count(*) FROM buckets),
 'noncanonical_quick_keys',(SELECT count(*) FROM buckets WHERE NOT exact_key),
 'quick_missing_exact_operation',(SELECT count(*) FROM buckets WHERE NOT bound_record),
 'quick_missing_exact_effects',(SELECT count(*) FROM buckets WHERE NOT bound_original_effects),
 'deposit_operations_unmatched',(SELECT total FROM unmatched),
 'legacy_writer_drain_verified',false,'candidate_activation_authorized',false);
ROLLBACK;
