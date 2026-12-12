-- Independent multi-session fixture. Only the disposable candidate clone.
-- Committed because other sessions must observe it; the entire clone is dropped.
BEGIN;
DO $fixture$
DECLARE package text; tenant bigint; site bigint; template bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN
  RAISE EXCEPTION 'disposable automation fixture only';
 END IF;
 IF EXISTS(SELECT 1 FROM public.tenants WHERE slug='cba-a2-queue-race-fixture') THEN
  RAISE EXCEPTION 'CB_A_A2_FIXTURE_COLLISION';
 END IF;
 SELECT p.package_code INTO package
 FROM public.package_feature_policies p JOIN public.feature_catalog f
 ON f.feature_key=p.feature_key AND f.is_active
 WHERE p.feature_key='subscriber_management' AND p.policy='included'
 AND public.powerhub_catalog_package(p.package_code) IS NOT NULL
 ORDER BY p.package_code LIMIT 1;
 IF package IS NULL THEN RAISE EXCEPTION 'CB_A_A2_FIXTURE_PACKAGE_MISSING'; END IF;
 INSERT INTO public.tenants(name,slug,status,package_code)
 VALUES('CB-A automation fixture','cba-a2-queue-race-fixture','active',package) RETURNING id INTO tenant;
 INSERT INTO public.sites(tenant_id,name,code,status)
 VALUES(tenant,'CB-A automation site','CBA-A2-'||tenant::text,'active') RETURNING id INTO site;
 INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body)
 VALUES(tenant,'CB-A payment template','sms','payment_received','Disposable acceptance text') RETURNING id INTO template;
 INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type)
 VALUES(tenant,site,template,'CB-A automatic payment','payment_received','automatic');
END $fixture$;
DO $receipt_fixture$
DECLARE tenant bigint; site bigint; package text; actor bigint; account bigint; auth_id uuid:=gen_random_uuid();
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable receipt fixture only'; END IF;
 SELECT t.id,s.id,t.package_code INTO STRICT tenant,site,package FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 WHERE t.slug='cba-a2-queue-race-fixture';
 INSERT INTO public.tenant_subscriptions(tenant_id,package_code,status,billing_cycle,started_at,ends_at,
 auto_renew,renewal_count,trial_duration_days,trial_enabled,trial_ends_at)
 VALUES(tenant,package,'active','monthly',now()-interval '1 day',now()+interval '20 days',false,0,NULL,false,NULL);
 INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status,limit_mode,manual_limit)
 VALUES(tenant,'subscriber_management','enabled','unlimited',NULL);
 INSERT INTO auth.users(id,email,aud,role)
 VALUES(auth_id,'cba-a2-queue-race@example.invalid','authenticated','authenticated');
 INSERT INTO public.users(auth_user_id,name,email,role,account_status)
 VALUES(auth_id,'CB-A receipt actor','cba-a2-queue-race@example.invalid','user','active') ON CONFLICT(auth_user_id) DO NOTHING;
 SELECT id INTO STRICT actor FROM public.users WHERE auth_user_id=auth_id AND role='user' AND account_status='active';
 INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status) VALUES(tenant,actor,'owner',true,'active');
 INSERT INTO public.staff_profiles(tenant_id,site_id,user_id,role,is_active) VALUES(tenant,site,actor,'owner',true);
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active)
 VALUES(tenant,'CB-A receipt cash','cash',0,'#64748b',true) RETURNING id INTO account;
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(tenant,account,site);
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active)
 VALUES(tenant,'CB-A visibility second cash','cash',0,'#64748b',true) RETURNING id INTO account;
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(tenant,account,site);
END $receipt_fixture$;
-- Local-only actor follows the already accepted positive queue fixture.
DO $queue_actor$
DECLARE auth_id uuid:=gen_random_uuid();
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable queue actor only'; END IF;
 INSERT INTO auth.users(id,email,aud,role)
 VALUES(auth_id,'cba-a2-queue-race-operator@example.invalid','authenticated','authenticated');
 INSERT INTO public.users(auth_user_id,name,email,role,platform_role,account_status)
 VALUES(auth_id,'CB-A late queue operator','cba-a2-queue-race-operator@example.invalid','admin','platform_admin','active')
 ON CONFLICT(auth_user_id) DO UPDATE SET role='admin',platform_role='platform_admin';
END $queue_actor$;
SET LOCAL ROLE service_role;
DO $subscriber$
DECLARE tenant bigint; site bigint; actor bigint; sub record;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-a2-queue-race-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-queue-race@example.invalid';
 SELECT * INTO STRICT sub FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A visibility subscriber','0000000122',NULL,NULL,'residential',gen_random_uuid(),9999);
 IF sub.subscriber_id IS NULL OR sub.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_VIS_FIXTURE_SUBSCRIBER'; END IF;
 SELECT * INTO STRICT sub FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A second visibility subscriber','0000000123',NULL,NULL,'residential',gen_random_uuid(),9999);
 IF sub.subscriber_id IS NULL OR sub.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_VIS_SECOND_SUBSCRIBER'; END IF;
END $subscriber$;
RESET ROLE;
COMMIT;
\echo PR359_CBA_QUEUE_RACE_FIXTURE_READY

BEGIN;
SET LOCAL ROLE service_role;
DO $queue_setup$
DECLARE tenant bigint; site bigint; automation bigint; actor bigint; subscriber bigint; account bigint; p record;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role' THEN RAISE EXCEPTION 'disposable queue race only'; END IF;
 SELECT t.id,s.id,a.id INTO STRICT tenant,site,automation FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id WHERE t.slug='cba-a2-queue-race-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-queue-race@example.invalid';
 SELECT s.id INTO STRICT subscriber FROM public.subscribers s WHERE s.tenant_id=tenant AND s.site_id=site AND s.phone='0000000122';
 SELECT a.id INTO STRICT account FROM public.company_accounts a WHERE a.tenant_id=tenant AND a.name='CB-A receipt cash';
 SELECT * INTO STRICT p FROM public.powerhub_create_payment(tenant,site,actor,subscriber,NULL,'CBA-QUEUE-RACE',25,'cash',account,NULL,NULL,NULL,NULL,NULL,NULL,gen_random_uuid());
 IF p.replayed IS DISTINCT FROM false OR p.payment_id IS NULL THEN RAISE EXCEPTION 'CB_A_QUEUE_RACE_PAYMENT'; END IF;
 IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,'cba-queue-race', 'cba00000-0000-4000-8000-000000000001'::uuid) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_QUEUE_RACE_CLAIM'; END IF;
END $queue_setup$;
COMMIT;
