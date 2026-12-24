-- Disposable draft of the exact, read-only legacy receipt status contract.
-- Trusted server authorization must derive the tenant/site/actor before any
-- future caller uses it. Missing or ambiguous evidence is not a reversal.
DO $local_guard$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
    OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
    OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_QUICK_DEPOSIT_STATUS_DISPOSABLE_ONLY'; END IF;
END $local_guard$;

CREATE FUNCTION public.powerhub_cba_quick_deposit_receipt_confirmed(
 p_tenant_id bigint,p_site_id bigint,p_actor_id bigint,p_operation_id uuid
) RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER
SET search_path=pg_catalog AS $receipt$
 WITH candidates AS MATERIALIZED (
  SELECT p.id,p.subscriber_id,p.amount
  FROM public.payments p
  WHERE p.tenant_id=p_tenant_id AND p.site_id=p_site_id
    AND p.collected_by_user_id=p_actor_id AND p.client_operation_id=p_operation_id::text
    AND p.payment_no='DEP-'||p_operation_id::text AND p.payment_purpose='security_deposit'
    AND p.status='completed' AND p.invoice_id IS NULL AND p.invoice_applied_amount=0
    AND p.subscriber_credit_amount=0 AND p.amount>0
 ), movements AS MATERIALIZED (
  SELECT a.account_id,a.site_id,a.created_by_user_id,a.transaction_type,a.amount
  FROM candidates p JOIN public.account_transactions a
    ON a.tenant_id=p_tenant_id AND a.related_payment_id=p.id
 ), liability AS MATERIALIZED (
  SELECT l.site_id,l.subscriber_id,l.balance_type,l.entry_type,l.direction,l.amount,l.metadata
  FROM candidates p JOIN public.subscriber_balance_ledger l
    ON l.tenant_id=p_tenant_id AND l.payment_id=p.id
 )
 SELECT (SELECT count(*) FROM candidates)=1
   AND (SELECT count(*) FROM movements)=1
   AND (SELECT count(*) FROM liability)=1
   AND EXISTS (
    SELECT 1 FROM candidates p CROSS JOIN movements a CROSS JOIN liability l
    WHERE a.site_id=p_site_id AND a.created_by_user_id=p_actor_id
      AND a.transaction_type='deposit' AND a.amount=p.amount AND a.account_id>0
      AND l.site_id=p_site_id AND l.subscriber_id=p.subscriber_id
      AND l.balance_type='security_deposit' AND l.entry_type='receipt'
      AND l.direction='credit' AND l.amount=p.amount
      AND l.metadata->>'companyAccountId'=a.account_id::text
   );
$receipt$;
REVOKE ALL ON FUNCTION public.powerhub_cba_quick_deposit_receipt_confirmed(bigint,bigint,bigint,uuid)
 FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.powerhub_cba_quick_deposit_receipt_confirmed(bigint,bigint,bigint,uuid)
 TO service_role;
