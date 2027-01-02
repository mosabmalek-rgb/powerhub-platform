-- Read-only evidence over the independently restored V2 visibility fixture.
-- Check source relationships, not just equal aggregate totals.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
DO $audit$
DECLARE t bigint; s bigint; a bigint; n bigint; done_count bigint; amount_total numeric;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_A2_CROSSWALK_DISPOSABLE_ONLY'; END IF;
 SELECT tn.id,st.id,au.id INTO STRICT t,s,a
 FROM public.tenants tn JOIN public.sites st ON st.tenant_id=tn.id
 JOIN public.powerhub_message_automations au ON au.tenant_id=tn.id AND au.site_id=st.id
 WHERE tn.slug='cba-a2-vis-fixture' AND au.name='CB-A automatic payment';
 SELECT count(*),sum(p.amount) INTO n,amount_total FROM public.payments p WHERE p.tenant_id=t AND p.site_id=s;
 SELECT count(*) INTO done_count FROM public.payments p
 WHERE p.tenant_id=t AND p.site_id=s AND p.status='completed'
 AND (SELECT count(*) FROM public.account_transactions x WHERE x.tenant_id=t AND x.related_payment_id=p.id)=1
 AND EXISTS (SELECT 1 FROM public.account_transactions x
    JOIN public.company_accounts ca ON ca.tenant_id=t AND ca.id=x.account_id AND ca.account_type='cash'
    WHERE x.tenant_id=t AND x.site_id=s AND x.related_payment_id=p.id
      AND x.transaction_type='collection' AND x.amount=p.amount
      AND ca.name=CASE WHEN p.payment_no='CBA-VIS-SECOND' THEN 'CB-A visibility second cash' ELSE 'CB-A receipt cash' END)
 AND (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 e WHERE e.tenant_id=t AND e.site_id=s AND e.payment_id=p.id)=1
 AND (SELECT count(*) FROM public.powerhub_payment_completion_targets_v2 x WHERE x.tenant_id=t AND x.site_id=s AND x.automation_id=a AND x.payment_id=p.id)=1
 AND (SELECT count(*) FROM public.notification_messages m
    WHERE m.tenant_id=t AND m.automation_id=a AND m.payment_id=p.id
      AND m.subscriber_id=p.subscriber_id AND m.status='pending' AND m.producer_attempt_id IS NOT NULL
      AND m.provider_request_started_at IS NULL)=1;
 IF n<>3 OR done_count<>n OR amount_total IS DISTINCT FROM 75::numeric
 OR (SELECT count(*) FROM public.account_transactions x WHERE x.tenant_id=t)<>3
 OR (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 e WHERE e.tenant_id=t)<>3
 OR (SELECT count(*) FROM public.powerhub_payment_completion_targets_v2 x WHERE x.tenant_id=t)<>3
 OR (SELECT count(*) FROM public.notification_messages m WHERE m.tenant_id=t)<>3
 THEN RAISE EXCEPTION 'CB_A_A2_COMMITTED_SOURCE_CROSSWALK_MISMATCH'; END IF;
END $audit$;
ROLLBACK;
SELECT 'PR359_CBA_A2_COMMITTED_SOURCE_CROSSWALK_PASS payments=3 amount=75 exact_source_chains=3 provider_attempts=0';
