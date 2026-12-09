-- Event-discovery characterization on the composed schema. Pending source is
-- a synthetic local row; this does NOT assert financial approval/GL acceptance.
BEGIN;
DO $seed$
DECLARE tenant bigint; site bigint; subscriber bigint; actor bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable late payment fixture only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-a2-late-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-late@example.invalid';
 SELECT s.id INTO STRICT subscriber FROM public.subscribers s WHERE s.tenant_id=tenant AND s.site_id=site AND s.phone='0000000122';
 -- A synthetic unallocated receipt must still satisfy the amount-allocation
 -- check for every status. This row is not evidence of actual cash/GL posting.
 INSERT INTO public.payments(tenant_id,site_id,subscriber_id,payment_no,amount,payment_method,status,collected_by_user_id,paid_at,created_at,
   payment_purpose,invoice_applied_amount,subscriber_credit_amount)
 VALUES(tenant,site,subscriber,'CBA-LATE-PENDING',25,'cash','pending',actor,now()-interval '1 day',now()-interval '1 day',
   'subscriber_credit',0,25);
END $seed$;
COMMIT;
BEGIN;
SET LOCAL ROLE service_role;
DO $newer$
DECLARE tenant bigint; site bigint; actor bigint; account bigint; subscriber bigint; automation bigint; old_id bigint; p record;
BEGIN
 SELECT t.id,s.id,a.id INTO STRICT tenant,site,automation FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id WHERE t.slug='cba-a2-late-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-late@example.invalid';
 SELECT a.id INTO STRICT account FROM public.company_accounts a WHERE a.tenant_id=tenant AND a.name='CB-A receipt cash';
 SELECT s.id INTO STRICT subscriber FROM public.subscribers s WHERE s.tenant_id=tenant AND s.site_id=site AND s.phone='0000000123';
 SELECT id INTO STRICT old_id FROM public.payments WHERE tenant_id=tenant AND payment_no='CBA-LATE-PENDING';
 SELECT * INTO STRICT p FROM public.powerhub_create_payment(tenant,site,actor,subscriber,NULL,'CBA-LATE-NEWER',25,'cash',account,NULL,NULL,NULL,NULL,NULL,NULL,gen_random_uuid());
 IF p.payment_id<=old_id OR p.replayed IS DISTINCT FROM false
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_events_v2 e WHERE e.payment_id=old_id)
 OR (SELECT count(*) FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-late-first',0))<>1
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-late-first',0) q WHERE q.id=p.payment_id)
 THEN RAISE EXCEPTION 'CB_A_LATE_CURSOR_SETUP_MISMATCH'; END IF;
END $newer$;
COMMIT;
-- Characterize the actual installed trigger, with no privilege or trigger changes.
-- A rolled-back transition must not leave an event.
BEGIN;
SET LOCAL ROLE service_role;
UPDATE public.payments SET status='completed' WHERE payment_no='CBA-LATE-PENDING' AND tenant_id=(SELECT id FROM public.tenants WHERE slug='cba-a2-late-fixture');
ROLLBACK;
BEGIN;
SET LOCAL ROLE service_role;
DO $before$
DECLARE tenant bigint; old_id bigint;
BEGIN
 SELECT id INTO STRICT tenant FROM public.tenants WHERE slug='cba-a2-late-fixture';
 SELECT p.id INTO STRICT old_id FROM public.payments p WHERE p.tenant_id=tenant AND p.payment_no='CBA-LATE-PENDING' AND p.status='pending';
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_events_v2 e WHERE e.payment_id=old_id)
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_targets_v2 t WHERE t.payment_id=old_id)
 THEN RAISE EXCEPTION 'CB_A_LATE_ROLLBACK_LEAK'; END IF;
 UPDATE public.payments SET status='completed' WHERE id=old_id AND tenant_id=tenant;
 IF NOT FOUND THEN RAISE EXCEPTION 'CB_A_LATE_TRANSITION_MISSING'; END IF;
END $before$;
COMMIT;
BEGIN;
SET LOCAL ROLE service_role;
DO $rediscover$
DECLARE tenant bigint; site bigint; automation bigint; old_id bigint; new_id bigint; observed timestamptz;
BEGIN
 SELECT t.id,s.id,a.id INTO STRICT tenant,site,automation FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id WHERE t.slug='cba-a2-late-fixture';
 SELECT p.id INTO STRICT old_id FROM public.payments p WHERE p.tenant_id=tenant AND p.payment_no='CBA-LATE-PENDING' AND p.status='completed';
 SELECT p.id INTO STRICT new_id FROM public.payments p WHERE p.tenant_id=tenant AND p.payment_no='CBA-LATE-NEWER';
 IF old_id>=new_id
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-late-first',new_id) q WHERE q.id=old_id)
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-late-second',0) q WHERE q.id=old_id)
 OR (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 e WHERE e.payment_id=old_id AND e.tenant_id=tenant AND e.site_id=site)<>1
 OR (SELECT count(*) FROM public.powerhub_payment_completion_targets_v2 x WHERE x.payment_id=old_id AND x.tenant_id=tenant AND x.site_id=site AND x.automation_id=automation)<>1
 THEN RAISE EXCEPTION 'CB_A_LATE_REDISCOVERY_MISMATCH'; END IF;
 SELECT e.observed_at INTO STRICT observed FROM public.powerhub_payment_completion_events_v2 e WHERE e.payment_id=old_id;
 UPDATE public.payments SET status='completed' WHERE id=old_id AND tenant_id=tenant;
 IF (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 e WHERE e.payment_id=old_id)<>1
 OR (SELECT count(*) FROM public.powerhub_payment_completion_targets_v2 x WHERE x.payment_id=old_id)<>1
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_events_v2 e WHERE e.payment_id=old_id AND e.observed_at=observed)
 THEN RAISE EXCEPTION 'CB_A_LATE_REPLAY_DUPLICATE'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A2_LATE_STATUS_REDISCOVERY_PASS; synthetic pending source, real newer payment RPC, committed transition, next occurrence reset; financial approval not accepted';
END $rediscover$;
ROLLBACK;
