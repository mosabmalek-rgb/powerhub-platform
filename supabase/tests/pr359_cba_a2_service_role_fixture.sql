-- Actual A2 candidate bodies, positive service_role path on synthetic data.
-- Grants are fixture-only, rolled back, and do not establish hosted ACL parity.
BEGIN;
DO $guard$ BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'fixture only'; END IF;
 IF EXISTS(SELECT 1 FROM public.payments WHERE id=800099)
 THEN RAISE EXCEPTION 'fixture payment collision'; END IF;
END $guard$;
GRANT USAGE ON SCHEMA public TO service_role;
GRANT SELECT ON public.users,public.subscribers,public.invoices,public.payments,
 public.powerhub_message_templates,public.powerhub_message_automations,
 public.powerhub_message_automation_runs,public.notification_messages,public.invoice_share_links,public.audit_logs TO service_role;
-- Row locks in the invoker RPCs require update privilege; these grants are
-- confined to fixture tables and the enclosing transaction.
GRANT UPDATE ON public.subscribers,public.invoices,public.payments,
 public.powerhub_message_templates,public.powerhub_message_automations,public.powerhub_message_automation_runs,public.notification_messages TO service_role;
GRANT INSERT ON public.powerhub_message_automation_runs,public.notification_messages,public.invoice_share_links,public.audit_logs TO service_role;
GRANT USAGE,SELECT ON ALL SEQUENCES IN SCHEMA public TO service_role;
WITH t AS (
 INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body)
 VALUES(10,'cba service role fixture','sms','payment_received','receipt') RETURNING id
)
INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type,schedule_type)
SELECT 10,20,id,'cba service role fixture','payment_received','automatic','none' FROM t;
INSERT INTO public.payments(id,tenant_id,site_id,subscriber_id,invoice_id,amount,status)
VALUES(800099,10,20,101,502,10,'pending');
SET LOCAL ROLE service_role;
DO $test$
DECLARE a bigint; t bigint; op text;
 occurrence text:='event:payment_received:service-role-fixture';
 attempt uuid:='00000000-0000-4000-8000-000000000099';
 page jsonb;
BEGIN
 IF current_user<>'service_role' THEN RAISE EXCEPTION 'service role not active'; END IF;
 SELECT id,template_id INTO STRICT a,t FROM public.powerhub_message_automations WHERE tenant_id=10 AND name='cba service role fixture';
 UPDATE public.payments SET status='completed' WHERE id=800099;
 IF NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(10,20,a,occurrence,0) WHERE id=800099)
 THEN RAISE EXCEPTION 'service payment completion not visible'; END IF;
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(11,20,a,occurrence,0))
 THEN RAISE EXCEPTION 'cross-tenant payment visible'; END IF;
 IF NOT public.powerhub_claim_unified_automation_run_v2(10,20,a,occurrence,attempt)
 THEN RAISE EXCEPTION 'service claim rejected'; END IF;
 op:=format('automation:%s:payment:800099',a);
 page:=jsonb_build_array(jsonb_build_object('subscriber_id',101,'invoice_id',502,'payment_id',800099,
   'operation_key',op,'event_type','payment_received','template_id',t,
   'recipient',(SELECT phone FROM public.subscribers WHERE id=101),'scheduled_at',now(),
   'link_token_hash',repeat('e',64),'link_token_preview','ABCDEFGH',
   'payload',jsonb_build_object('operationKey',op,'automationId',a,'occurrenceKey',occurrence,'renderedText','synthetic receipt')));
 PERFORM public.powerhub_queue_automation_page_v2(10,20,a,occurrence,attempt,1,page);
 PERFORM public.powerhub_queue_automation_page_v2(10,20,a,occurrence,attempt,1,page);
 IF (SELECT count(*) FROM public.notification_messages WHERE tenant_id=10 AND operation_key=op)<>1
    OR (SELECT count(*) FROM public.invoice_share_links WHERE token_hash=repeat('e',64))<>1
    OR (SELECT count(*) FROM public.audit_logs WHERE entity_type='invoice_share_link' AND metadata->>'invoiceId'='502'
       AND entity_id=(SELECT id::text FROM public.invoice_share_links WHERE token_hash=repeat('e',64)))<>1
 THEN RAISE EXCEPTION 'service replay duplicate or missing effects'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(10,20,a,occurrence,attempt,'completed',1,1,0,0,NULL);
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(10,20,a,'next-service-role-occurrence',0) WHERE id=800099)
 THEN RAISE EXCEPTION 'queued payment rediscovered'; END IF;
 RAISE NOTICE 'PR359_CBA_A2_SERVICE_ROLE_POSITIVE_FIXTURE_PASS';
END $test$;
RESET ROLE;
ROLLBACK;
