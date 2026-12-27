-- Experimental quick-deposit protocol for the independent disposable clone.
-- Include inside the same transaction as the witness; this is not a migration.
DO $guard$
BEGIN
 IF current_database() <> 'pr359_runtime_integration_test'
    OR current_user <> 'postgres'
    OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
    OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'QUICK_DEPOSIT_INTENT_DISPOSABLE_ONLY'; END IF;
END $guard$;
CREATE TABLE private.cba_quick_deposit_intents (
  operation_id uuid PRIMARY KEY,
  tenant_id bigint NOT NULL REFERENCES public.tenants(id) ON DELETE RESTRICT,
  site_id bigint NOT NULL REFERENCES public.sites(id) ON DELETE RESTRICT,
  user_id bigint NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  receipt_input jsonb NOT NULL,
  acknowledged boolean NOT NULL DEFAULT false,
  cancelled boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  CHECK (jsonb_typeof(receipt_input) = 'object')
);
CREATE UNIQUE INDEX cba_quick_deposit_one_unresolved_per_actor
  ON private.cba_quick_deposit_intents(tenant_id,site_id,user_id)
  WHERE NOT cancelled AND NOT acknowledged;
ALTER TABLE private.cba_quick_deposit_intents ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.cba_quick_deposit_intents FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.powerhub_cba_quick_deposit_intent(
  p_tenant_id bigint, p_site_id bigint, p_user_id bigint,
  p_operation_id uuid, p_action text, p_receipt_input jsonb DEFAULT NULL
) RETURNS TABLE(outcome text, payment_id bigint, operation_id uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $body$
DECLARE
  intent private.cba_quick_deposit_intents%ROWTYPE;
  prior public.offline_sync_operations%ROWTYPE;
  payment public.payments%ROWTYPE;
  normalized jsonb;
  receipt_number text;
  selected_id uuid := p_operation_id;
  existing_count bigint;
BEGIN
  IF (p_operation_id IS NULL) <> (p_action = 'pending') OR p_tenant_id IS NULL OR p_tenant_id <= 0
     OR p_site_id IS NULL OR p_site_id <= 0 OR p_user_id IS NULL OR p_user_id <= 0
     OR p_action IS NULL OR p_action NOT IN ('enroll','status','submit','cancel','pending','ack') OR
     (p_action <> 'enroll' AND p_receipt_input IS NOT NULL)
  THEN RAISE EXCEPTION 'QUICK_DEPOSIT_INTENT_INVALID'; END IF;
  -- Service-role bridge must also freshly enforce collectPayments and scope.
  IF NOT EXISTS (SELECT 1 FROM public.users u WHERE u.id=p_user_id AND u.account_status='active')
     OR NOT EXISTS (SELECT 1 FROM public.sites s WHERE s.id=p_site_id AND s.tenant_id=p_tenant_id AND s.status='active')
  THEN RAISE EXCEPTION 'QUICK_DEPOSIT_INTENT_SCOPE'; END IF;

  -- All wrapper actions serialize actor scope before operation UUID.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    'cba-quick-deposit-actor:'||p_tenant_id::text||':'||p_site_id::text||':'||p_user_id::text,0));
  IF p_action='pending' THEN
    SELECT q.operation_id INTO selected_id FROM private.cba_quick_deposit_intents q WHERE
      q.tenant_id=p_tenant_id AND q.site_id=p_site_id AND q.user_id=p_user_id AND NOT q.cancelled AND NOT q.acknowledged;
    IF NOT FOUND THEN
      RETURN QUERY SELECT 'none'::text,NULL::bigint,NULL::uuid;
      RETURN;
    END IF;
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('security-deposit-receipt:'||selected_id::text,0));
  receipt_number := 'DEP-'||selected_id::text;
  SELECT * INTO intent FROM private.cba_quick_deposit_intents q WHERE q.operation_id=selected_id;
  IF FOUND AND (intent.tenant_id,intent.site_id,intent.user_id) IS DISTINCT FROM (p_tenant_id,p_site_id,p_user_id)
  THEN RAISE EXCEPTION 'QUICK_DEPOSIT_INTENT_SCOPE'; END IF;

  SELECT count(*) INTO existing_count FROM public.offline_sync_operations o
    WHERE o.client_operation_id=selected_id::text;
  IF existing_count > 1 THEN RAISE EXCEPTION 'QUICK_DEPOSIT_INTENT_INCONSISTENT'; END IF;
  IF existing_count = 1 THEN
    SELECT * INTO STRICT prior FROM public.offline_sync_operations o WHERE o.client_operation_id=selected_id::text;
    IF intent.operation_id IS NULL OR intent.cancelled OR p_action='enroll'
       OR (prior.tenant_id,prior.site_id,prior.user_id) IS DISTINCT FROM (p_tenant_id,p_site_id,p_user_id)
       OR prior.operation_type IS DISTINCT FROM 'security_deposit_receipt'
       OR prior.entity_type IS DISTINCT FROM 'subscriber_balance'
       OR prior.entity_id IS DISTINCT FROM (intent.receipt_input->>'subscriberId')::bigint
       OR pg_catalog.jsonb_typeof(prior.response->'paymentId') IS DISTINCT FROM 'number'
       OR COALESCE(prior.response->>'paymentId','') !~ '^[1-9][0-9]{0,18}$'
       -- Match the existing writer's request checksum format; this is not an
       -- authentication primitive or a new checksum format.
       OR prior.request_fingerprint IS DISTINCT FROM pg_catalog.md5(pg_catalog.jsonb_build_object(
          'tenantId',p_tenant_id,'siteId',p_site_id,'userId',p_user_id,
          'subscriberId',(intent.receipt_input->>'subscriberId')::bigint,'paymentNo',receipt_number,
          'amount',pg_catalog.round((intent.receipt_input->>'amount')::numeric,2),
          'companyAccountId',(intent.receipt_input->>'accountId')::bigint,
          'paymentMethod',intent.receipt_input->>'method','referenceNo',intent.receipt_input->>'reference'
        )::text)
    THEN RAISE EXCEPTION 'QUICK_DEPOSIT_INTENT_INCONSISTENT'; END IF;
    SELECT * INTO payment FROM public.payments p WHERE p.id=(prior.response->>'paymentId')::bigint;
    IF NOT FOUND OR (payment.tenant_id,payment.site_id,payment.collected_by_user_id)
          IS DISTINCT FROM (p_tenant_id,p_site_id,p_user_id)
       OR payment.subscriber_id IS DISTINCT FROM prior.entity_id
       OR payment.payment_no IS DISTINCT FROM receipt_number
       OR payment.client_operation_id IS DISTINCT FROM selected_id::text
       OR payment.amount IS DISTINCT FROM (intent.receipt_input->>'amount')::numeric
       OR payment.payment_method::text IS DISTINCT FROM intent.receipt_input->>'method'
       OR payment.reference_no IS DISTINCT FROM intent.receipt_input->>'reference'
       OR payment.payment_purpose IS DISTINCT FROM 'security_deposit'
       OR payment.status::text IS DISTINCT FROM 'completed'
       OR payment.invoice_id IS NOT NULL OR payment.invoice_applied_amount IS DISTINCT FROM 0
       OR payment.subscriber_credit_amount IS DISTINCT FROM 0
       -- Check the whole original receipt evidence set, not merely that one
       -- matching row exists. Legitimate later correction types are separate.
       OR NOT (SELECT count(*)=1 AND coalesce(bool_and((
          t.tenant_id=p_tenant_id AND t.site_id=p_site_id AND t.created_by_user_id=p_user_id
          AND t.account_id=(intent.receipt_input->>'accountId')::bigint AND t.amount=payment.amount
        ) IS TRUE),false) FROM public.account_transactions t
        WHERE t.related_payment_id=payment.id AND t.transaction_type='deposit')
       OR NOT (SELECT count(*)=1 AND coalesce(bool_and((
          l.tenant_id=p_tenant_id AND l.site_id=p_site_id AND l.subscriber_id=payment.subscriber_id
          AND l.created_by_user_id=p_user_id AND l.direction='credit' AND l.amount=payment.amount
        ) IS TRUE),false) FROM public.subscriber_balance_ledger l
        WHERE l.payment_id=payment.id AND l.balance_type='security_deposit' AND l.entry_type='receipt')
    THEN RAISE EXCEPTION 'QUICK_DEPOSIT_INTENT_INCONSISTENT'; END IF;
    IF p_action='ack' THEN
      UPDATE private.cba_quick_deposit_intents q SET acknowledged=true WHERE q.operation_id=selected_id;
    END IF;
    RETURN QUERY SELECT 'posted'::text,payment.id,selected_id;
    RETURN;
  END IF;

  IF p_action='enroll' THEN
    IF pg_catalog.jsonb_typeof(p_receipt_input) IS DISTINCT FROM 'object'
       OR (p_receipt_input - ARRAY['subscriberId','accountId','amount','method','reference']) <> '{}'::jsonb
       OR COALESCE(p_receipt_input->>'subscriberId','') !~ '^[1-9][0-9]{0,14}$'
       OR COALESCE(p_receipt_input->>'accountId','') !~ '^[1-9][0-9]{0,14}$'
       OR COALESCE(p_receipt_input->>'amount','') !~ '^[0-9]{1,9}([.][0-9]{1,2})?$'
       OR COALESCE(p_receipt_input->>'method','') NOT IN ('cash','jawwal_pay','palpay','bank_of_palestine','wallet','bank_transfer','card')
       OR COALESCE(pg_catalog.jsonb_typeof(p_receipt_input->'reference'),'null') NOT IN ('null','string')
       OR pg_catalog.length(COALESCE(p_receipt_input->>'reference','')) > 120
    THEN RAISE EXCEPTION 'QUICK_DEPOSIT_INTENT_INVALID'; END IF;
    IF (p_receipt_input->>'amount')::numeric NOT BETWEEN 0.01 AND 100000000
    THEN RAISE EXCEPTION 'QUICK_DEPOSIT_INTENT_INVALID'; END IF;
    normalized:=pg_catalog.jsonb_build_object('subscriberId',(p_receipt_input->>'subscriberId')::bigint,
      'accountId',(p_receipt_input->>'accountId')::bigint,'amount',(p_receipt_input->>'amount')::numeric,
      'method',p_receipt_input->>'method','reference',NULLIF(pg_catalog.btrim(p_receipt_input->>'reference'),''));
    IF intent.operation_id IS NULL THEN
      INSERT INTO private.cba_quick_deposit_intents(operation_id,tenant_id,site_id,user_id,receipt_input)
      VALUES(selected_id,p_tenant_id,p_site_id,p_user_id,normalized);
    ELSIF intent.cancelled OR intent.receipt_input IS DISTINCT FROM normalized
    THEN RAISE EXCEPTION 'QUICK_DEPOSIT_INTENT_CONFLICT'; END IF;
    RETURN QUERY SELECT 'enrolled'::text,NULL::bigint,selected_id;
    RETURN;
  END IF;
  IF intent.operation_id IS NULL THEN RAISE EXCEPTION 'QUICK_DEPOSIT_INTENT_MISSING'; END IF;
  IF p_action='ack' THEN RAISE EXCEPTION 'QUICK_DEPOSIT_INTENT_NOT_POSTED'; END IF;
  IF intent.cancelled THEN
    RETURN QUERY SELECT 'cancelled'::text,NULL::bigint,selected_id;
  ELSIF p_action='cancel' THEN
    UPDATE private.cba_quick_deposit_intents q SET cancelled=true WHERE q.operation_id=selected_id;
    RETURN QUERY SELECT 'cancelled'::text,NULL::bigint,selected_id;
  ELSIF p_action IN ('status','pending') THEN
    RETURN QUERY SELECT 'enrolled'::text,NULL::bigint,selected_id;
  ELSE
    RETURN QUERY SELECT 'posted'::text,r.payment_id,selected_id FROM public.powerhub_record_security_deposit_receipt(
      p_tenant_id,p_site_id,p_user_id,(intent.receipt_input->>'subscriberId')::bigint,
      receipt_number,(intent.receipt_input->>'amount')::numeric,(intent.receipt_input->>'accountId')::bigint,
      intent.receipt_input->>'method',intent.receipt_input->>'reference',selected_id
    ) r;
  END IF;
END;
$body$;
REVOKE ALL ON FUNCTION public.powerhub_cba_quick_deposit_intent(bigint,bigint,bigint,uuid,text,jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_cba_quick_deposit_intent(bigint,bigint,bigint,uuid,text,jsonb)
  TO service_role;
