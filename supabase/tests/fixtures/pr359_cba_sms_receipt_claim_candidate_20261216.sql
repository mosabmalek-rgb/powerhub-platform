-- Clean candidate: fail closed at the common dispatch claim boundary.
-- Covers manual retries and automatic workers without contacting a provider.
BEGIN;
DO $patch$
DECLARE
 fn oid:=to_regprocedure('public.powerhub_claim_sms_notification(bigint,bigint)');
 original text; expected text; prior_meta jsonb; next_meta jsonb;
 start_fn oid:=to_regprocedure('public.powerhub_mark_sms_provider_request_started(bigint,bigint,integer)');
 start_anchor constant text:=$a$  update public.notification_messages
  set provider_request_started_at=now(), updated_at=now()$a$;
 overdue_guard constant text:=$a$  -- Avoid invoice locks after the queue row: producers lock in the
  -- opposite order. Recheck committed eligibility at each custody boundary.
  if v_message.event_type='invoice_overdue' and v_message.automation_id is not null and not exists(
    select 1 from public.invoices i
    where i.id=v_message.invoice_id and i.tenant_id=v_message.tenant_id
      and i.site_id=v_site_id and i.subscriber_id=v_message.subscriber_id
      and i.status in ('issued','partially_paid','overdue')
      and i.balance_due>0 and i.due_date<=statement_timestamp()
  ) then
    raise exception 'SMS_OVERDUE_INVOICE_NO_LONGER_ELIGIBLE' using errcode='P0001';
  end if;

$a$;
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
 expected:=replace(original,anchor,replace(replacement,anchor,overdue_guard||anchor));
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT next_meta FROM pg_proc p WHERE p.oid=fn;
 IF next_meta IS DISTINCT FROM prior_meta OR pg_get_functiondef(fn) IS DISTINCT FROM expected
 OR NOT has_function_privilege('service_role',fn,'EXECUTE')
 OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_SMS_RECEIPT_CLAIM_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_SMS_RECEIPT_CLAIM_GUARD_INSTALLED; no ACL expansion';

 SELECT pg_get_functiondef(p.oid),to_jsonb(p)-'prosrc' INTO STRICT original,prior_meta FROM pg_proc p WHERE p.oid=start_fn;
 IF (length(original)-length(replace(original,start_anchor,'')))/length(start_anchor)<>1
    OR strpos(original,'ACTIVE_ACTOR_REQUIRED')=0
    OR strpos(original,'ACTIVE_ACTOR_REQUIRED')>=strpos(original,start_anchor)
    OR strpos(original,'SMS_DISPATCH_LEASE_LOST')=0
    OR strpos(original,'SMS_DISPATCH_LEASE_LOST')>=strpos(original,start_anchor)
 THEN RAISE EXCEPTION 'CB_A_SMS_PROVIDER_START_SOURCE_DRIFT'; END IF;
 expected:=replace(original,start_anchor,overdue_guard||start_anchor);
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT next_meta FROM pg_proc p WHERE p.oid=start_fn;
 IF next_meta IS DISTINCT FROM prior_meta OR pg_get_functiondef(start_fn) IS DISTINCT FROM expected
 OR NOT has_function_privilege('service_role',start_fn,'EXECUTE')
 OR has_function_privilege('anon',start_fn,'EXECUTE') OR has_function_privilege('authenticated',start_fn,'EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_SMS_PROVIDER_START_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_OVERDUE_SMS_CUSTODY_GUARD_INSTALLED; claim and provider start; no ACL expansion';
END $patch$;
COMMIT;
