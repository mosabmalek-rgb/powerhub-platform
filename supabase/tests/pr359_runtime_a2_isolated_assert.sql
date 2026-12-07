-- Uses actual draft RPC bodies against a synthetic extension of the repository invoice fixture.
BEGIN;
DO $test$
DECLARE t bigint; a bigint; n integer; row_data jsonb;
 attempt_a uuid:='00000000-0000-4000-8000-000000000001';
 attempt_b uuid:='00000000-0000-4000-8000-000000000002';
 occurrence text:='event:payment_received:test';
 op text;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'fixture only'; END IF;
 INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body) VALUES(10,'cba isolated payment','sms','payment_received','receipt') RETURNING id INTO t;
 INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type,schedule_type) VALUES(10,20,t,'cba isolated payment','payment_received','automatic','none') RETURNING id INTO a;
 INSERT INTO public.payments(id,tenant_id,site_id,subscriber_id,invoice_id,amount,status) VALUES(800001,10,20,101,502,10,'pending');
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(10,20,a,occurrence,0)) THEN RAISE EXCEPTION 'pending appeared'; END IF;
 UPDATE public.payments SET status='completed' WHERE id=800001;
 SELECT count(*) INTO n FROM public.powerhub_payment_completion_page_v2(10,20,a,occurrence,0);
 IF n<>1 THEN RAISE EXCEPTION 'completion not discovered'; END IF;
 IF NOT public.powerhub_claim_unified_automation_run_v2(10,20,a,occurrence,attempt_a) THEN RAISE EXCEPTION 'claim failed'; END IF;
 IF public.powerhub_claim_unified_automation_run_v2(10,20,a,occurrence,attempt_b) THEN RAISE EXCEPTION 'concurrent claim accepted'; END IF;
 UPDATE public.powerhub_message_automation_runs SET lease_until=clock_timestamp()-interval '1 second' WHERE automation_id=a;
 IF NOT public.powerhub_claim_unified_automation_run_v2(10,20,a,occurrence,attempt_b) THEN RAISE EXCEPTION 'reclaim failed'; END IF;
 BEGIN
  PERFORM public.powerhub_touch_unified_automation_run_v2(10,20,a,occurrence,attempt_a);
  RAISE EXCEPTION 'stale touch accepted';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'AUTOMATION_RUN_LEASE_LOST' THEN RAISE; END IF; END;
 op:=format('automation:%s:payment:800001',a);
 row_data:=jsonb_build_object('subscriber_id',101,'invoice_id',502,'payment_id',800001,'operation_key',op,'event_type','payment_received','template_id',t,'recipient',(SELECT phone FROM public.subscribers WHERE id=101),'scheduled_at',now(),'link_token_hash',repeat('a',64),'link_token_preview','ABCDEFGH','payload',jsonb_build_object('operationKey',op,'automationId',a,'occurrenceKey',occurrence,'renderedText','fixture receipt'));
 BEGIN
  PERFORM public.powerhub_queue_automation_page_v2(10,20,a,occurrence,attempt_a,1,jsonb_build_array(row_data));
  RAISE EXCEPTION 'stale queue accepted';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'AUTOMATION_RUN_LEASE_LOST' THEN RAISE; END IF; END;
 IF EXISTS(SELECT 1 FROM public.invoice_share_links WHERE token_hash=repeat('a',64)) THEN RAISE EXCEPTION 'stale attempt created link'; END IF;
 BEGIN
  PERFORM public.powerhub_finish_unified_automation_run_v2(10,20,a,occurrence,attempt_a,'completed',1,1,0,0,NULL);
  RAISE EXCEPTION 'stale finish accepted';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'AUTOMATION_RUN_LEASE_LOST' THEN RAISE; END IF; END;
 BEGIN
  PERFORM public.powerhub_queue_automation_page_v2(10,20,a,occurrence,attempt_b,1,jsonb_build_array(row_data||jsonb_build_object('link_token_hash',repeat('a',63))));
  RAISE EXCEPTION 'malformed link hash accepted';
 EXCEPTION WHEN OTHERS THEN IF SQLERRM<>'INVALID_SHARE_TOKEN' THEN RAISE; END IF; END;
 -- Inject a deterministic downstream failure with a fixture-only constraint.
 EXECUTE format('ALTER TABLE public.notification_messages ADD CONSTRAINT cba_fixture_reject_message CHECK(operation_key IS DISTINCT FROM %L) NOT VALID',op);
 BEGIN
  PERFORM public.powerhub_queue_automation_page_v2(10,20,a,occurrence,attempt_b,1,jsonb_build_array(row_data));
  RAISE EXCEPTION 'fault did not roll back';
 EXCEPTION WHEN check_violation THEN NULL; END;
 IF EXISTS(SELECT 1 FROM public.invoice_share_links WHERE token_hash=repeat('a',64)) OR EXISTS(SELECT 1 FROM public.audit_logs WHERE entity_type='invoice_share_link') THEN RAISE EXCEPTION 'link or audit survived rollback'; END IF;
 ALTER TABLE public.notification_messages DROP CONSTRAINT cba_fixture_reject_message;
 PERFORM public.powerhub_queue_automation_page_v2(10,20,a,occurrence,attempt_b,1,jsonb_build_array(row_data));
 PERFORM public.powerhub_queue_automation_page_v2(10,20,a,occurrence,attempt_b,1,jsonb_build_array(row_data||jsonb_build_object('link_token_hash',repeat('b',64))));
 IF (SELECT count(*) FROM public.notification_messages WHERE tenant_id=10 AND operation_key=op)<>1 OR (SELECT count(*) FROM public.invoice_share_links WHERE token_hash IN (repeat('a',64),repeat('b',64)))<>1 OR (SELECT count(*) FROM public.audit_logs WHERE entity_type='invoice_share_link')<>1 THEN RAISE EXCEPTION 'replay produced duplicate effects'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(10,20,a,occurrence,attempt_b,'completed',1,1,0,0,NULL);
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(10,20,a,'next',0)) THEN RAISE EXCEPTION 'already queued payment rediscovered'; END IF;
 RAISE NOTICE 'PR359_A2_ACTUAL_DRAFT_SYNTHETIC_FIXTURE_PASS';
END $test$;
ROLLBACK;
