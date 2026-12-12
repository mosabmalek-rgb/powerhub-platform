-- Actual A2 candidate bodies, positive service_role path on synthetic data.
-- Grants and the service_role attribute are fixture-only, rolled back, and do not establish hosted ACL parity.
-- Supabase's built-in service_role has BYPASSRLS; the legacy synthetic setup creates it without that attribute.
-- https://supabase.com/docs/guides/database/postgres/roles
BEGIN;
DO $guard$ BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'fixture only'; END IF;
 IF current_user<>'postgres' OR NOT EXISTS(SELECT 1 FROM pg_roles WHERE rolname='service_role' AND NOT rolbypassrls AND NOT rolsuper)
    OR (SELECT count(*) FROM pg_roles WHERE rolname IN ('anon','authenticated') AND NOT rolbypassrls AND NOT rolsuper)<>2
 THEN RAISE EXCEPTION 'unexpected synthetic role attributes'; END IF;
 IF (SELECT count(*) FROM pg_class WHERE oid IN ('public.powerhub_payment_completion_events_v2'::regclass,
      'public.powerhub_payment_completion_targets_v2'::regclass) AND relrowsecurity)<>2
 THEN RAISE EXCEPTION 'journal RLS missing'; END IF;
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
-- Prove the exact failure with the unmodified synthetic role, then emulate
-- only the built-in Supabase service role inside this disposable transaction.
SET LOCAL ROLE service_role;
DO $negative$
BEGIN
 IF NOT row_security_active('public.powerhub_payment_completion_events_v2'::regclass)
 THEN RAISE EXCEPTION 'expected synthetic RLS to be active'; END IF;
 BEGIN
  UPDATE public.payments SET status='completed' WHERE id=800099;
  RAISE EXCEPTION 'expected synthetic RLS denial did not occur';
 EXCEPTION WHEN insufficient_privilege THEN
  IF SQLERRM NOT LIKE '%row-level security policy%powerhub_payment_completion_events_v2%' THEN RAISE; END IF;
 END;
 IF (SELECT status FROM public.payments WHERE id=800099) IS DISTINCT FROM 'pending'
 THEN RAISE EXCEPTION 'denied transition changed payment'; END IF;
END $negative$;
RESET ROLE;
ALTER ROLE service_role BYPASSRLS;
DO $acl$
DECLARE r text; rel regclass;
BEGIN
 FOREACH r IN ARRAY ARRAY['anon','authenticated'] LOOP
  IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname=r AND (rolbypassrls OR rolsuper))
  THEN RAISE EXCEPTION 'unauthorized role elevated: %',r; END IF;
  FOREACH rel IN ARRAY ARRAY['public.powerhub_payment_completion_events_v2'::regclass,
                             'public.powerhub_payment_completion_targets_v2'::regclass] LOOP
   IF has_table_privilege(r,rel,'SELECT,INSERT,UPDATE,DELETE') THEN
    RAISE EXCEPTION 'unauthorized journal privilege: % %',r,rel;
   END IF;
  END LOOP;
  IF has_function_privilege(r,'public.powerhub_payment_completion_page_v2(bigint,bigint,bigint,text,bigint)','EXECUTE')
  THEN RAISE EXCEPTION 'unauthorized page RPC: %',r; END IF;
 END LOOP;
END $acl$;
SET LOCAL ROLE anon;
DO $deny$ BEGIN
 BEGIN
  PERFORM 1 FROM public.powerhub_payment_completion_events_v2;
  RAISE EXCEPTION 'anon journal read accepted';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $deny$;
RESET ROLE;
SET LOCAL ROLE authenticated;
DO $deny$ BEGIN
 BEGIN
  PERFORM 1 FROM public.powerhub_payment_completion_page_v2(10,20,0,'unauthorized',0);
  RAISE EXCEPTION 'authenticated page RPC accepted';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $deny$;
RESET ROLE;
SET LOCAL ROLE service_role;
DO $test$
DECLARE a bigint; t bigint; op text;
 occurrence text:='event:payment_received:service-role-fixture';
 attempt uuid:='00000000-0000-4000-8000-000000000099';
 page jsonb;
BEGIN
 IF current_user<>'service_role'
    OR row_security_active('public.powerhub_payment_completion_events_v2'::regclass)
    OR row_security_active('public.powerhub_payment_completion_targets_v2'::regclass)
 THEN RAISE EXCEPTION 'Supabase service role semantics not active'; END IF;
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
DO $verify$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_roles WHERE rolname='service_role' AND rolbypassrls)
    OR EXISTS(SELECT 1 FROM public.payments WHERE id=800099)
    OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_events_v2 WHERE payment_id=800099)
    OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_targets_v2 WHERE payment_id=800099)
    OR EXISTS(SELECT 1 FROM public.invoice_share_links WHERE token_hash=repeat('e',64))
 THEN RAISE EXCEPTION 'service role fixture rollback mismatch'; END IF;
 RAISE NOTICE 'PR359_CBA_A2_SYNTHETIC_SERVICE_ROLE_PARITY_ROLLBACK_PASS';
END $verify$;
