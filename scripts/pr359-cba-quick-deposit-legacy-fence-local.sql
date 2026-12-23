-- Disposable rollback-only overlay. The caller owns guarding and rollback.
DO $copy$
DECLARE original text; copied text;
BEGIN
  IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
     OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
  THEN RAISE EXCEPTION 'CBA_LEGACY_QUICK_FENCE_DISPOSABLE_ONLY'; END IF;
  SELECT pg_catalog.pg_get_functiondef('public.powerhub_record_security_deposit_receipt(bigint,bigint,bigint,bigint,text,numeric,bigint,text,text,uuid)'::pg_catalog.regprocedure) INTO STRICT original;
  copied:=pg_catalog.replace(original,'CREATE OR REPLACE FUNCTION public.powerhub_record_security_deposit_receipt(',
    'CREATE FUNCTION private.cba_post_security_deposit_receipt(');
  IF original=copied OR pg_catalog.to_regprocedure('private.cba_post_security_deposit_receipt(bigint,bigint,bigint,bigint,text,numeric,bigint,text,text,uuid)') IS NOT NULL
  THEN RAISE EXCEPTION 'CBA_LEGACY_QUICK_FENCE_COPY_INVALID'; END IF;
  EXECUTE copied;
END $copy$;
REVOKE ALL ON FUNCTION private.cba_post_security_deposit_receipt(bigint,bigint,bigint,bigint,text,numeric,bigint,text,text,uuid) FROM PUBLIC, anon, authenticated, service_role;
CREATE OR REPLACE FUNCTION public.powerhub_record_security_deposit_receipt(
 p_tenant_id bigint,p_site_id bigint,p_user_id bigint,p_subscriber_id bigint,p_payment_no text,p_amount numeric,
 p_company_account_id bigint,p_payment_method text,p_reference_no text,p_client_operation_id uuid
) RETURNS TABLE(payment_id bigint,replayed boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $fence$
DECLARE legacy public.offline_sync_operations%ROWTYPE; matches bigint;
BEGIN
 IF p_payment_no ~* '^DEP-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' THEN
  IF p_client_operation_id IS NULL OR pg_catalog.lower(p_payment_no) IS DISTINCT FROM 'dep-'||p_client_operation_id::text
  THEN RAISE EXCEPTION 'CBA_LEGACY_QUICK_DEPOSIT_REPLAY_ONLY'; END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('security-deposit-receipt:'||p_client_operation_id::text,0));
  SELECT count(*) INTO matches FROM public.offline_sync_operations o WHERE o.client_operation_id=p_client_operation_id::text;
  IF matches <> 1 THEN RAISE EXCEPTION 'CBA_LEGACY_QUICK_DEPOSIT_REPLAY_ONLY'; END IF;
  SELECT * INTO legacy FROM public.offline_sync_operations o WHERE o.client_operation_id=p_client_operation_id::text
     AND o.user_id=p_user_id FOR UPDATE;
  IF NOT FOUND OR (legacy.tenant_id,legacy.site_id,legacy.user_id,legacy.entity_id)
      IS DISTINCT FROM (p_tenant_id,p_site_id,p_user_id,p_subscriber_id)
     OR legacy.operation_type IS DISTINCT FROM 'security_deposit_receipt'
     OR legacy.entity_type IS DISTINCT FROM 'subscriber_balance'
  THEN RAISE EXCEPTION 'CBA_LEGACY_QUICK_DEPOSIT_REPLAY_ONLY'; END IF;
 END IF;
 RETURN QUERY SELECT r.payment_id,r.replayed FROM private.cba_post_security_deposit_receipt(
  p_tenant_id,p_site_id,p_user_id,p_subscriber_id,p_payment_no,p_amount,p_company_account_id,
  p_payment_method,p_reference_no,p_client_operation_id) r;
END;
$fence$;
