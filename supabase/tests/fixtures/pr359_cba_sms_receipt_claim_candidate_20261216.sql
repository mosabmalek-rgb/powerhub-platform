-- Clean candidate: fail closed at the common dispatch claim boundary.
-- Covers manual retries and automatic workers without contacting a provider.
BEGIN;
DO $patch$
DECLARE
 fn oid:=to_regprocedure('public.powerhub_claim_sms_notification(bigint,bigint)');
 original text; expected text; prior_meta jsonb; next_meta jsonb;
 anchor text:=$a$  select *
  into v_feature_policy
  from public.powerhub_resolve_tenant_feature_policy(v_message.tenant_id, 'sms');$a$;
 replacement text:=$a$  -- A payment receipt is never an outgoing deposit refund. Check the
  -- persisted source before acquiring quota, account lease or provider custody.
  -- Do not lock payments after the message row: the producer holds payment
  -- before message. This is source validation, not a global cancellation fence.
  if v_message.event_type = 'payment_received' and not exists(
    select 1 from public.payments p
    where p.id=v_message.payment_id and p.tenant_id=v_message.tenant_id
      and p.site_id=v_site_id and p.subscriber_id=v_message.subscriber_id
      and p.invoice_id is not distinct from v_message.invoice_id
      and p.status='completed'
      and p.payment_purpose is not null
      and p.payment_purpose <> 'security_deposit_refund'
  ) then
    raise exception 'SMS_PAYMENT_RECEIPT_SOURCE_INVALID' using errcode='P0001';
  end if;

  select *
  into v_feature_policy
  from public.powerhub_resolve_tenant_feature_policy(v_message.tenant_id, 'sms');$a$;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 THEN RAISE EXCEPTION 'disposable SMS receipt claim candidate only'; END IF;
 IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_SMS_RECEIPT_CLAIM_MISSING'; END IF;
 SELECT pg_get_functiondef(p.oid),to_jsonb(p)-'prosrc' INTO STRICT original,prior_meta FROM pg_proc p WHERE p.oid=fn;
 IF (length(original)-length(replace(original,anchor,'')))/length(anchor)<>1
  OR position('where id = p_notification_id' in original)=0
  OR position('MESSAGING_PERMISSION_REQUIRED' in original)=0
 THEN RAISE EXCEPTION 'CB_A_SMS_RECEIPT_CLAIM_SOURCE_DRIFT'; END IF;
 expected:=replace(original,anchor,replacement);
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT next_meta FROM pg_proc p WHERE p.oid=fn;
 IF next_meta IS DISTINCT FROM prior_meta OR pg_get_functiondef(fn) IS DISTINCT FROM expected
 OR NOT has_function_privilege('service_role',fn,'EXECUTE')
 OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_SMS_RECEIPT_CLAIM_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_SMS_RECEIPT_CLAIM_GUARD_INSTALLED; no ACL expansion';
END $patch$;
COMMIT;
