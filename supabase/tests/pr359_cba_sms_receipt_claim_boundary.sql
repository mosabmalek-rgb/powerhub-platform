-- Exercises the actual shared dispatch claim using committed correction
-- refunds and deliberately malformed legacy notifications. Never delivers SMS.
BEGIN;
DO $guard$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_SMS_CLAIM_DISPOSABLE_ONLY'; END IF;
END $guard$;
SET LOCAL ROLE service_role;
DO $test$
DECLARE t bigint; s bigint; actor bigint; refund public.payments%rowtype;
 receipt public.payments%rowtype; other_sub bigint; n bigint; variant text; caught boolean; initial_attempts integer; state text;
BEGIN
 SELECT x.id,y.id INTO STRICT t,s FROM public.tenants x JOIN public.sites y ON y.tenant_id=x.id WHERE x.slug='cba-correction-race-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-correction-race-maker@example.invalid';
 SELECT * INTO STRICT refund FROM public.payments p WHERE p.tenant_id=t AND p.site_id=s AND p.payment_purpose='security_deposit_refund' AND p.status='completed' ORDER BY p.id LIMIT 1;
 SELECT * INTO STRICT receipt FROM public.payments p WHERE p.tenant_id=t AND p.site_id=s AND p.payment_purpose='security_deposit' AND p.status='completed' ORDER BY p.id LIMIT 1;
 SELECT id INTO STRICT other_sub FROM public.subscribers WHERE tenant_id=t AND site_id=s AND id<>receipt.subscriber_id ORDER BY id LIMIT 1;
 FOREACH variant IN ARRAY ARRAY['refund','missing','wrong_subscriber','failed_refund'] LOOP
  INSERT INTO public.notification_messages(tenant_id,subscriber_id,invoice_id,payment_id,channel,event_type,recipient,status,scheduled_at,send_type,schedule_type,operation_key,payload)
  VALUES(t,CASE WHEN variant='wrong_subscriber' THEN other_sub WHEN variant IN ('refund','failed_refund') THEN refund.subscriber_id ELSE receipt.subscriber_id END,
   CASE WHEN variant IN ('refund','failed_refund') THEN refund.invoice_id ELSE receipt.invoice_id END,
   CASE WHEN variant='missing' THEN NULL WHEN variant='wrong_subscriber' THEN receipt.id ELSE refund.id END,
   'sms','payment_received','0000000000',CASE WHEN variant='failed_refund' THEN 'failed' ELSE 'pending' END,now(),'manual','none',
   'cba-receipt-claim-test:'||variant,jsonb_build_object('renderedText','Disposable invalid receipt'))
  RETURNING id,attempts,status INTO n,initial_attempts,state;
  caught:=false;
  BEGIN
   PERFORM * FROM public.powerhub_claim_sms_notification(actor,n);
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
   IF SQLERRM<>'SMS_PAYMENT_RECEIPT_SOURCE_INVALID' THEN RAISE; END IF;
   caught:=true;
  END;
  IF NOT caught THEN RAISE EXCEPTION 'invalid receipt claim accepted: %',variant; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.id=n AND m.status=state AND m.attempts=initial_attempts AND m.provider_request_started_at IS NULL)
   OR EXISTS(SELECT 1 FROM public.audit_logs a WHERE a.tenant_id=t AND a.entity_type='notification_message' AND a.entity_id=n::text AND a.action='sms_dispatch_claimed')
  THEN RAISE EXCEPTION 'invalid receipt entered provider custody: %',variant; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_SMS_RECEIPT_CLAIM_BOUNDARY_PASS variants=4; unchanged attempts and state; no provider custody';
END $test$;
ROLLBACK;
