-- Distinguish retained legacy automation from exact fenced producers; rollback only.
-- Count claim rows; never expose returned credentials or invoke a provider.
BEGIN ISOLATION LEVEL READ COMMITTED;
DO $guard$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR session_user<>'postgres' OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 THEN RAISE EXCEPTION 'CB_A_SMS_UNRESOLVED_CLAIM_DISPOSABLE_ONLY'; END IF;
END $guard$;
-- @CBA_SMS_PROVIDER_CONFIG_LEASE_CANDIDATE@
-- @CBA_SMS_STARTED_CONFIG_CUSTODY_CANDIDATE@
DO $seed$
DECLARE t bigint; s bigint; actor bigint; sub bigint; tag text; variant text; n bigint;
BEGIN
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-baseline-author@example.invalid' AND account_status='active' AND platform_role='platform_admin';
 FOREACH tag IN ARRAY ARRAY['cba-a2-vis-fixture','cba-correction-race-fixture'] LOOP
  SELECT x.id,y.id INTO STRICT t,s FROM public.tenants x JOIN public.sites y ON y.tenant_id=x.id WHERE x.slug=tag;
  SELECT id INTO STRICT sub FROM public.subscribers WHERE tenant_id=t AND site_id=s ORDER BY id LIMIT 1;
  IF EXISTS(SELECT FROM public.tenant_tweetsms_accounts WHERE tenant_id=t)
  OR EXISTS(SELECT FROM public.notification_messages WHERE tenant_id=t AND channel='sms' AND status IN ('processing','needs_review') AND provider_request_started_at IS NOT NULL)
  THEN RAISE EXCEPTION 'CB_A_SMS_UNRESOLVED_CLAIM_SEED_COLLISION'; END IF;
  INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status,limit_mode,manual_limit)
   VALUES(t,'sms','enabled','manual',100)
   ON CONFLICT(tenant_id,feature_key) DO UPDATE SET status='enabled',limit_mode='manual',manual_limit=100;
  INSERT INTO public.tenant_sms_wallets(tenant_id) VALUES(t) ON CONFLICT DO NOTHING;
  INSERT INTO public.tenant_sms_recharge_ledger(tenant_id,provider_mode,status,requested_messages,credited_messages,idempotency_key,requested_by_user_id,processed_by_user_id,confirmed_at,note)
   VALUES(t,'manual','manual_confirmed',1000,1000,
    CASE WHEN tag='cba-a2-vis-fixture' THEN 'cba00000-0000-4000-8000-000000000821'::uuid ELSE 'cba00000-0000-4000-8000-000000000822'::uuid END,
    actor,actor,now(),'Synthetic custody fixture');
  INSERT INTO public.tenant_tweetsms_accounts(tenant_id,api_endpoint,credential_ciphertext,credential_iv,sender_name,monthly_limit,is_active,last_tested_at)
   VALUES(t,'https://sms.invalid','synthetic-ciphertext','synthetic-iv','SYNTHETIC',100,true,now());
  FOREACH variant IN ARRAY (CASE WHEN tag='cba-a2-vis-fixture' THEN ARRAY['a','b'] ELSE ARRAY['c'] END) LOOP
   INSERT INTO public.notification_messages(tenant_id,site_id,subscriber_id,channel,event_type,recipient,status,attempts,send_type,operation_key,payload)
   VALUES(t,s,sub,'sms','manual','0000000000','pending',0,'manual','cba-unresolved-claim:'||variant,jsonb_build_object('renderedText','Synthetic SMS'))
   RETURNING id INTO n;
  END LOOP;
 END LOOP;
END $seed$;
-- @CBA_SMS_UNRESOLVED_CLAIM_CANDIDATE@
SET LOCAL ROLE service_role;
DO $legacy$
DECLARE t bigint;s bigint;actor bigint;sub bigint;phone text;legacy bigint;n int;prior jsonb;account_before jsonb;audit_before bigint;
BEGIN
 SELECT x.id,y.id INTO STRICT t,s FROM public.tenants x JOIN public.sites y ON y.tenant_id=x.id WHERE x.slug='cba-a2-vis-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-baseline-author@example.invalid';
 SELECT id,subscribers.phone INTO STRICT sub,phone FROM public.subscribers WHERE tenant_id=t AND site_id=s AND archived_at IS NULL AND nullif(trim(subscribers.phone),'') IS NOT NULL ORDER BY id LIMIT 1;
 -- Reproduce a retained JSON-only legacy source without disabling producer fencing.
 INSERT INTO public.notification_messages(tenant_id,site_id,subscriber_id,channel,event_type,recipient,status,attempts,send_type,operation_key,payload)
 VALUES(t,s,sub,'sms','service_alert',phone,'pending',0,'automatic','cba-unfenced-provenance-proof',jsonb_build_object('renderedText','Synthetic legacy','operationKey','automation:123:subscriber:456:occurrence:legacy')) RETURNING id INTO legacy;
 SELECT to_jsonb(m) INTO STRICT prior FROM public.notification_messages m WHERE id=legacy;
 SELECT to_jsonb(a) INTO STRICT account_before FROM public.tenant_tweetsms_accounts a WHERE tenant_id=t;
 SELECT count(*) INTO audit_before FROM public.audit_logs WHERE tenant_id=t;
 BEGIN
  SELECT count(*) INTO n FROM public.powerhub_claim_sms_notification(actor,legacy);
  IF n<>1 OR NOT EXISTS(SELECT FROM public.notification_messages m WHERE id=legacy AND status='processing' AND attempts=1 AND provider_request_started_at IS NULL) THEN RAISE EXCEPTION 'CB_A_SMS_PROVENANCE_LEGACY_NOT_REPRODUCED';END IF;
  RAISE SQLSTATE 'ZC221';
 EXCEPTION WHEN SQLSTATE 'ZC221' THEN NULL;END;
 IF (SELECT to_jsonb(m) FROM public.notification_messages m WHERE id=legacy) IS DISTINCT FROM prior OR
 (SELECT to_jsonb(a) FROM public.tenant_tweetsms_accounts a WHERE tenant_id=t) IS DISTINCT FROM account_before OR
 (SELECT count(*) FROM public.audit_logs WHERE tenant_id=t)<>audit_before
 THEN RAISE EXCEPTION 'CB_A_SMS_PROVENANCE_LEGACY_ROLLBACK';END IF;
 RAISE NOTICE 'PR359_CBA_SMS_AUTOMATION_LEGACY_CLAIM_REPRODUCED json_only=true rollback=true provider_calls=0';
END $legacy$;
RESET ROLE;
-- @CBA_SMS_AUTOMATION_PROVENANCE_CANDIDATE@
SET LOCAL ROLE service_role;
DO $proof$
DECLARE t bigint;s bigint;actor bigint;sub bigint;phone text;legacy bigint;template_key bigint;auto_key bigint;invoice_key bigint;msg bigint;n int;
 event text;op text;occurrence text;attempt uuid;page jsonb;denied boolean;variant text;mode text;cadence text;claimed_payment int:=0;positives int:=0; receipt_actor bigint;
 prior jsonb;account_before jsonb;wallet_before jsonb;ledger_before jsonb;audit_before bigint;
BEGIN
 SELECT x.id,y.id INTO STRICT t,s FROM public.tenants x JOIN public.sites y ON y.tenant_id=x.id WHERE x.slug='cba-a2-vis-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-baseline-author@example.invalid';
 SELECT id,subscribers.phone INTO STRICT sub,phone FROM public.subscribers WHERE tenant_id=t AND site_id=s AND archived_at IS NULL AND nullif(trim(subscribers.phone),'') IS NOT NULL ORDER BY id LIMIT 1;
 SELECT id INTO STRICT legacy FROM public.notification_messages WHERE tenant_id=t AND operation_key='cba-unfenced-provenance-proof';
 SELECT to_jsonb(m) INTO STRICT prior FROM public.notification_messages m WHERE id=legacy;
 SELECT to_jsonb(a) INTO STRICT account_before FROM public.tenant_tweetsms_accounts a WHERE tenant_id=t;
 SELECT to_jsonb(w) INTO STRICT wallet_before FROM public.tenant_sms_wallets w WHERE tenant_id=t;
 SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) INTO ledger_before FROM public.tenant_sms_recharge_ledger l WHERE tenant_id=t;
 SELECT count(*) INTO audit_before FROM public.audit_logs WHERE tenant_id=t;
 denied:=false;
 BEGIN PERFORM * FROM public.powerhub_claim_sms_notification(actor,legacy);
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SMS_AUTOMATION_PROVENANCE_UNVERIFIED' THEN RAISE;END IF;denied:=true;END;
 IF NOT denied OR (SELECT to_jsonb(m) FROM public.notification_messages m WHERE id=legacy) IS DISTINCT FROM prior
 OR (SELECT to_jsonb(a) FROM public.tenant_tweetsms_accounts a WHERE tenant_id=t) IS DISTINCT FROM account_before
 OR (SELECT to_jsonb(w) FROM public.tenant_sms_wallets w WHERE tenant_id=t) IS DISTINCT FROM wallet_before
 OR (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.tenant_sms_recharge_ledger l WHERE tenant_id=t) IS DISTINCT FROM ledger_before
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=t)<>audit_before THEN RAISE EXCEPTION 'CB_A_SMS_PROVENANCE_DENIAL_CHANGED_STATE';END IF;

 -- Actual committed V2 payment messages seeded before this fixture.
 FOR msg IN SELECT id FROM public.notification_messages WHERE tenant_id=t AND channel='sms' AND event_type='payment_received' AND producer_attempt_id IS NOT NULL AND status='pending' ORDER BY id LOOP
  SELECT count(*) INTO n FROM public.powerhub_claim_sms_notification(actor,msg);
  IF n<>1 OR NOT EXISTS(SELECT FROM public.notification_messages WHERE id=msg AND status='processing' AND attempts=1 AND provider_request_started_at IS NULL) THEN RAISE EXCEPTION 'CB_A_SMS_PROVENANCE_PAYMENT_POSITIVE';END IF;
  PERFORM * FROM public.powerhub_finish_sms_notification(actor,msg,1,false,NULL,'synthetic unstarted fixture');
  claimed_payment:=claimed_payment+1;
 END LOOP;
 IF claimed_payment<>3 THEN RAISE EXCEPTION 'CB_A_SMS_PROVENANCE_PAYMENT_COUNT %',claimed_payment;END IF;

 -- The committed payment fixture holds unapplied credit, which legitimately
 -- settles its next invoice via the after-insert trigger. Create a distinct
 -- ordinary subscriber with no credit; never bypass that trigger to force eligibility.
 SELECT id INTO STRICT receipt_actor FROM public.users WHERE email='cba-a2-vis@example.invalid';
 IF EXISTS(SELECT FROM public.subscribers x WHERE x.tenant_id=t AND x.phone='0000000987') THEN RAISE EXCEPTION 'CB_A_SMS_PROVENANCE_SUBSCRIBER_COLLISION';END IF;
 SELECT x.subscriber_id INTO STRICT sub FROM public.powerhub_create_subscriber(t,s,receipt_actor,'CB-A custody fresh subscriber','0000000987',NULL,NULL,'residential',gen_random_uuid(),9999)x;
 SELECT subscribers.phone INTO STRICT phone FROM public.subscribers WHERE tenant_id=t AND site_id=s AND id=sub;
 INSERT INTO public.invoices(tenant_id,site_id,subscriber_id,invoice_no,billing_period,due_date,previous_reading,current_reading,consumption_kwh,price_per_kwh,total_amount,paid_amount,balance_due,status,created_by_user_id)
 VALUES(t,s,sub,'CBA-PROVENANCE-OVERDUE',to_char(now(),'YYYY-MM'),now()-interval '3 days',0,10,10,1,10,0,10,'issued',actor) RETURNING id INTO invoice_key;
 IF NOT EXISTS(SELECT FROM public.invoices i WHERE i.id=invoice_key AND i.tenant_id=t AND i.site_id=s AND i.subscriber_id=sub AND i.status='issued' AND i.paid_amount=0 AND i.balance_due=10 AND i.due_date<=statement_timestamp())
 THEN RAISE EXCEPTION 'CB_A_SMS_PROVENANCE_FRESH_OVERDUE_NOT_ELIGIBLE';END IF;
 FOREACH variant IN ARRAY ARRAY['subscriber_created','service_alert','invoice_overdue','invoice_overdue_scheduled'] LOOP
  event:=CASE WHEN variant='invoice_overdue_scheduled' THEN 'invoice_overdue' ELSE variant END;
  mode:=CASE WHEN variant IN ('service_alert','invoice_overdue_scheduled') THEN 'scheduled' ELSE 'automatic' END;
  cadence:=CASE WHEN mode='scheduled' THEN 'one_time' ELSE 'none' END;
  INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body) VALUES(t,'Synthetic custody '||variant,'sms',event,'Synthetic text') RETURNING id INTO template_key;
  INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type,schedule_type,schedule_anchor_at)
   VALUES(t,s,template_key,'Synthetic custody '||variant,event,mode,cadence,CASE WHEN mode='scheduled' THEN now() ELSE NULL END) RETURNING id INTO auto_key;
  occurrence:='cba-custody-'||variant;attempt:=gen_random_uuid();
  IF public.powerhub_claim_unified_automation_run_v2(t,s,auto_key,occurrence,attempt) IS DISTINCT FROM true THEN RAISE EXCEPTION 'CB_A_SMS_PROVENANCE_RUN_CLAIM %',variant;END IF;
  op:=CASE WHEN event='invoice_overdue' THEN format('automation:%s:invoice:%s:%s',auto_key,invoice_key,CASE WHEN mode='automatic' THEN 'eligible' ELSE occurrence END)
   WHEN event='service_alert' THEN format('automation:%s:subscriber:%s:occurrence:%s',auto_key,sub,occurrence)
   ELSE format('automation:%s:subscriber:%s',auto_key,sub) END;
  page:=jsonb_build_array(jsonb_build_object('subscriber_id',sub,'invoice_id',CASE WHEN event='invoice_overdue' THEN invoice_key END,'operation_key',op,
   'event_type',CASE WHEN event='subscriber_created' THEN 'subscriber_reference' ELSE event END,'template_id',template_key,'recipient',phone,'scheduled_at',now(),
   'payload',jsonb_build_object('operationKey',op,'automationId',auto_key,'occurrenceKey',occurrence,'renderedText','Synthetic text')));
  PERFORM public.powerhub_queue_automation_page_v2(t,s,auto_key,occurrence,attempt,actor,page);
  SELECT id INTO STRICT msg FROM public.notification_messages WHERE tenant_id=t AND operation_key=op AND producer_attempt_id=attempt;
  IF event<>'service_alert' THEN PERFORM public.powerhub_finish_unified_automation_run_v2(t,s,auto_key,occurrence,attempt,'completed',1,1,0,0,NULL);END IF;
  -- Active service-alert occurrence and terminal occurrences both work.
  SELECT count(*) INTO n FROM public.powerhub_claim_sms_notification(actor,msg);
  IF n<>1 OR NOT EXISTS(SELECT FROM public.notification_messages WHERE id=msg AND status='processing' AND attempts=1 AND provider_request_started_at IS NULL) THEN RAISE EXCEPTION 'CB_A_SMS_PROVENANCE_V2_POSITIVE %',variant;END IF;
  PERFORM * FROM public.powerhub_finish_sms_notification(actor,msg,1,false,NULL,'synthetic unstarted fixture');
  IF event='service_alert' THEN PERFORM public.powerhub_finish_unified_automation_run_v2(t,s,auto_key,occurrence,attempt,'completed',1,1,0,0,NULL);END IF;
  positives:=positives+1;
 END LOOP;

 SELECT notification_id INTO STRICT msg FROM public.powerhub_prepare_manual_free_sms(t,s,sub,phone,'Synthetic text',gen_random_uuid(),actor);
 SELECT count(*) INTO n FROM public.powerhub_claim_sms_notification(actor,msg);
 IF n<>1 OR NOT EXISTS(SELECT FROM public.notification_messages WHERE id=msg AND status='processing' AND attempts=1 AND provider_request_started_at IS NULL) THEN RAISE EXCEPTION 'CB_A_SMS_PROVENANCE_MANUAL_POSITIVE';END IF;
 PERFORM * FROM public.powerhub_finish_sms_notification(actor,msg,1,false,NULL,'synthetic unstarted fixture');

 -- The invoice-issued producer is the separate established path, not V2.
 INSERT INTO public.platform_settings(setting_key,is_enabled,value) VALUES('invoice_delivery_channels',true,jsonb_build_object('smsEnabled',true))
 ON CONFLICT(setting_key) DO UPDATE SET is_enabled=true,value=coalesce(platform_settings.value,'{}'::jsonb)||jsonb_build_object('smsEnabled',true);
 IF EXISTS(SELECT 1 FROM public.powerhub_message_automations WHERE tenant_id=t AND site_id=s AND event_type='invoice_issued' AND archived_at IS NULL) THEN RAISE EXCEPTION 'CB_A_SMS_PROVENANCE_INVOICE_FIXTURE_COLLISION';END IF;
 INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body) VALUES(t,'Synthetic custody invoice issued','sms','invoice_issued','Synthetic invoice') RETURNING id INTO template_key;
 INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type,schedule_type) VALUES(t,s,template_key,'Synthetic custody invoice issued','invoice_issued','automatic','none') RETURNING id INTO auto_key;
 SELECT public.powerhub_enqueue_invoice_sms(t,s,invoice_key) INTO STRICT msg;
 IF msg IS NULL OR NOT EXISTS(SELECT FROM public.notification_messages WHERE id=msg AND event_type='invoice_issued' AND producer_attempt_id IS NULL AND status='pending') THEN RAISE EXCEPTION 'CB_A_SMS_PROVENANCE_INVOICE_QUEUED';END IF;
 SELECT count(*) INTO n FROM public.powerhub_claim_sms_notification(actor,msg);
 IF n<>1 OR NOT EXISTS(SELECT FROM public.notification_messages WHERE id=msg AND status='processing' AND attempts=1 AND provider_request_started_at IS NULL) THEN RAISE EXCEPTION 'CB_A_SMS_PROVENANCE_INVOICE_POSITIVE';END IF;
 PERFORM * FROM public.powerhub_finish_sms_notification(actor,msg,1,false,NULL,'synthetic unstarted fixture');
 IF EXISTS(SELECT FROM public.notification_messages WHERE tenant_id=t AND channel='sms' AND provider_request_started_at IS NOT NULL)
 OR EXISTS(SELECT FROM public.tenant_tweetsms_accounts WHERE tenant_id=t AND sms_dispatch_lease_notification_id IS NOT NULL)
 OR (SELECT to_jsonb(m) FROM public.notification_messages m WHERE id=legacy) IS DISTINCT FROM prior
 THEN RAISE EXCEPTION 'CB_A_SMS_PROVENANCE_PROVIDER_EFFECT';END IF;
 RAISE NOTICE 'PR359_CBA_SMS_AUTOMATION_PROVENANCE_PASS legacy_denied=true payment_rows=% v2_events=% manual=true invoice_issued=true no_provider_calls=true hosted=false',claimed_payment,positives;
END $proof$;
ROLLBACK;
