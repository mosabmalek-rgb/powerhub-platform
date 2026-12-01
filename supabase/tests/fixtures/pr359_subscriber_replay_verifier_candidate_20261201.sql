-- Disposable experiment for an online subscriber/deposit replay preflight.
-- This verifies an existing journal response only. A fresh operation must
-- still be created by the atomic outer writer; do not use this as a gate for
-- a separate insert or treat the returned response as a new operation.
DO $guard$ BEGIN
  IF current_database() <> 'company_account_delta_sync_test' THEN
    RAISE EXCEPTION 'disposable replay verifier only';
  END IF;
END $guard$;

CREATE FUNCTION public.pr359_verify_subscriber_deposit_replay_candidate(
  p_tenant_id bigint,p_site_id bigint,p_user_id bigint,p_full_name text,p_phone text,
  p_whatsapp_number text,p_address text,p_subscription_type text,p_client_operation_id uuid,
  p_opening_reading numeric,p_opening_reading_at timestamptz,p_opening_image_hash text,
  p_opening_reading_approved boolean,p_offline_device_id uuid,p_offline_grant_id uuid,
  p_offline_number_value text,p_security_deposit_amount numeric,
  p_security_deposit_company_account_id bigint,p_security_deposit_payment_method text,
  p_security_deposit_payment_no text,p_security_deposit_reference_no text,
  p_security_deposit_operation_id uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $candidate$
DECLARE
  v_expected text;
  v_original public.offline_sync_operations%rowtype;
BEGIN
  IF p_client_operation_id IS NULL OR p_security_deposit_operation_id IS NULL
     OR p_client_operation_id=p_security_deposit_operation_id THEN
    RAISE EXCEPTION 'SUBSCRIBER_COMPOSITION_INPUT_INVALID' USING ERRCODE='P0001';
  END IF;
  v_expected := 'subscriber-deposit-v1:'||encode(sha256(convert_to(jsonb_build_array(
    p_tenant_id,p_site_id,p_user_id,p_client_operation_id,trim(p_full_name),trim(p_phone),
    nullif(trim(p_whatsapp_number),''),nullif(trim(p_address),''),p_subscription_type,
    trim_scale(p_opening_reading),extract(epoch from p_opening_reading_at),nullif(trim(p_opening_image_hash),''),p_opening_reading_approved,
    p_offline_device_id,p_offline_grant_id,p_offline_number_value,trim_scale(p_security_deposit_amount),
    p_security_deposit_company_account_id,p_security_deposit_payment_method,p_security_deposit_payment_no,
    p_security_deposit_reference_no,p_security_deposit_operation_id
  )::text,'UTF8')),'hex');
  SELECT * INTO v_original FROM public.offline_sync_operations o
   WHERE o.user_id=p_user_id AND o.client_operation_id=p_client_operation_id::text FOR UPDATE;
  IF NOT FOUND THEN RETURN NULL; END IF;
  IF v_original.tenant_id IS DISTINCT FROM p_tenant_id OR v_original.site_id IS DISTINCT FROM p_site_id
     OR v_original.operation_type IS DISTINCT FROM 'subscriber_create'
     OR v_original.entity_type IS DISTINCT FROM 'subscriber'
     OR v_original.request_fingerprint IS DISTINCT FROM v_expected
     OR v_original.response->>'id' IS DISTINCT FROM v_original.entity_id::text
     OR NOT EXISTS(SELECT 1 FROM public.offline_sync_operations o
       WHERE o.user_id=p_user_id AND o.tenant_id=p_tenant_id AND o.site_id=p_site_id
         AND o.client_operation_id=p_security_deposit_operation_id::text
         AND o.operation_type='security_deposit_receipt' AND o.entity_type='subscriber_balance'
         AND o.entity_id=v_original.entity_id
         AND o.response->>'paymentId'=v_original.response->>'securityDepositPaymentId') THEN
    RAISE EXCEPTION 'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' USING ERRCODE='P0001';
  END IF;
  RETURN v_original.response;
END $candidate$;
