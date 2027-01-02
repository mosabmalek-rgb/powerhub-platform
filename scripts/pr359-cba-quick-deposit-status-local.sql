-- Disposable draft of the exact, read-only legacy receipt status contract.
-- Trusted server authorization must derive the tenant/site/actor before any
-- future caller uses it. Missing or ambiguous evidence is not a reversal.
DO $local_guard$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
    OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
    OR session_user<>'postgres' OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
    OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
    OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 THEN RAISE EXCEPTION 'CB_A_QUICK_DEPOSIT_STATUS_DISPOSABLE_ONLY'; END IF;
END $local_guard$;

CREATE FUNCTION public.powerhub_cba_quick_deposit_receipt_confirmed(
 p_tenant_id bigint,p_site_id bigint,p_actor_id bigint,p_operation_id uuid
) RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER
SET search_path=pg_catalog AS $receipt$
 WITH candidates AS MATERIALIZED (
  SELECT p.id,p.subscriber_id,p.amount,p.reference_no,p.payment_no,p.payment_method::text AS method
  FROM public.payments p
  WHERE p.tenant_id=p_tenant_id AND p.site_id=p_site_id
    AND p.collected_by_user_id=p_actor_id AND p.client_operation_id=p_operation_id::text
    AND p.payment_no='DEP-'||p_operation_id::text AND p.payment_purpose='security_deposit'
    AND p.status='completed' AND p.invoice_id IS NULL AND p.invoice_applied_amount=0
    AND p.subscriber_credit_amount=0 AND p.amount>0
 ), movements AS MATERIALIZED (
  SELECT a.tenant_id,a.account_id,a.site_id,a.created_by_user_id,a.transaction_type,a.amount,a.reference_no
  FROM candidates p JOIN public.account_transactions a
    ON a.related_payment_id=p.id
 ), liability AS MATERIALIZED (
  SELECT l.tenant_id,l.site_id,l.subscriber_id,l.balance_type,l.entry_type,l.direction,l.amount,l.metadata,
    l.created_by_user_id,l.idempotency_key
  FROM candidates p JOIN public.subscriber_balance_ledger l
    ON l.payment_id=p.id
 ), receipts AS MATERIALIZED (
  SELECT o.tenant_id,o.client_operation_id,o.site_id,o.user_id,o.operation_type,o.entity_type,o.entity_id,o.response,o.request_fingerprint
  FROM public.offline_sync_operations o
  WHERE pg_catalog.lower(o.client_operation_id)=p_operation_id::text
 )
 SELECT NOT (row_security_active('public.payments'::regclass)
   OR row_security_active('public.account_transactions'::regclass)
   OR row_security_active('public.subscriber_balance_ledger'::regclass)
   OR row_security_active('public.offline_sync_operations'::regclass))
   AND (SELECT count(*) FROM candidates)=1
   AND (SELECT count(*) FROM public.payments allp
     WHERE pg_catalog.lower(allp.client_operation_id)=p_operation_id::text
       OR pg_catalog.lower(allp.payment_no)='dep-'||p_operation_id::text)=1
   AND (SELECT count(*) FROM receipts)=1
   AND (SELECT count(*) FROM movements)=1
   AND (SELECT count(*) FROM liability)=1
   AND EXISTS (
    SELECT 1 FROM candidates p CROSS JOIN movements a CROSS JOIN liability l CROSS JOIN receipts o
    WHERE a.tenant_id=p_tenant_id AND a.site_id=p_site_id AND a.created_by_user_id=p_actor_id
      AND a.transaction_type='deposit' AND a.amount=p.amount AND a.account_id>0
      AND a.reference_no IS NOT DISTINCT FROM p.reference_no
      AND l.tenant_id=p_tenant_id AND l.site_id=p_site_id AND l.subscriber_id=p.subscriber_id
      AND l.balance_type='security_deposit' AND l.entry_type='receipt'
      AND l.direction='credit' AND l.amount=p.amount
      AND l.metadata->>'companyAccountId'=a.account_id::text
      AND l.created_by_user_id=p_actor_id
      AND l.idempotency_key='security-deposit:receipt:'||p_operation_id::text
      AND l.metadata->>'paymentNo'='DEP-'||p_operation_id::text
      AND l.metadata->'referenceNo'=COALESCE(to_jsonb(p.reference_no),'null'::jsonb)
      AND o.tenant_id=p_tenant_id AND o.client_operation_id=p_operation_id::text
      AND o.site_id=p_site_id AND o.user_id=p_actor_id
      AND o.operation_type='security_deposit_receipt' AND o.entity_type='subscriber_balance'
      AND o.entity_id=p.subscriber_id AND o.response->'paymentId'=to_jsonb(p.id)
      AND o.request_fingerprint=pg_catalog.md5(pg_catalog.jsonb_build_object(
        'tenantId',p_tenant_id,'siteId',p_site_id,'userId',p_actor_id,'subscriberId',p.subscriber_id,
        'paymentNo',p.payment_no,'amount',pg_catalog.round(p.amount,2),'companyAccountId',a.account_id,
        'paymentMethod',p.method,'referenceNo',p.reference_no)::text)
   );
$receipt$;
REVOKE ALL ON FUNCTION public.powerhub_cba_quick_deposit_receipt_confirmed(bigint,bigint,bigint,uuid)
 FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.powerhub_cba_quick_deposit_receipt_confirmed(bigint,bigint,bigint,uuid)
 TO service_role;
