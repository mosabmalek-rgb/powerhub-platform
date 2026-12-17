-- Disposable clone only; real mobile HTTP uses a dedicated technician and subscriber.
BEGIN;
CREATE TEMP TABLE cba_mobile_auth_identity(id uuid NOT NULL) ON COMMIT DROP;
INSERT INTO pg_temp.cba_mobile_auth_identity VALUES (:'cba_auth_user_id'::uuid);
DO $fixture$
DECLARE t bigint; s bigint; u bigint; auth_id uuid;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_MOBILE_HTTP_DISPOSABLE_ONLY'; END IF;
 SELECT x.id,y.id INTO STRICT t,s FROM public.tenants x JOIN public.sites y ON y.tenant_id=x.id WHERE x.slug='cba-correction-race-fixture';
 IF EXISTS(SELECT 1 FROM public.users WHERE email='cba-mobile-http-reader@example.invalid')
 THEN RAISE EXCEPTION 'CB_A_MOBILE_HTTP_FIXTURE_COLLISION'; END IF;
 SELECT id INTO STRICT auth_id FROM pg_temp.cba_mobile_auth_identity;
 -- Same subject issued by the isolated real Auth service; clone contains no password.
 INSERT INTO auth.users(id,email,aud,role) VALUES(auth_id,'cba-mobile-http-reader@example.invalid','authenticated','authenticated');
 INSERT INTO public.users(auth_user_id,name,email,role,account_status,must_change_password)
 VALUES(auth_id,'CB-A mobile reader','cba-mobile-http-reader@example.invalid','user','active',false)
 ON CONFLICT(auth_user_id) DO NOTHING;
 SELECT id INTO STRICT u FROM public.users WHERE auth_user_id=auth_id;
 INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status)
 VALUES(t,u,'member',true,'active');
 INSERT INTO public.staff_profiles(tenant_id,site_id,user_id,role,is_active,permissions)
 VALUES(t,s,u,'technician',true,'["recordReadings","accessFieldApp"]'::jsonb);
END $fixture$;
SET LOCAL ROLE service_role;
DO $subscriber$
DECLARE t bigint; s bigint; u bigint; sub record;
BEGIN
 SELECT x.id,y.id INTO STRICT t,s FROM public.tenants x JOIN public.sites y ON y.tenant_id=x.id WHERE x.slug='cba-correction-race-fixture';
 SELECT id INTO STRICT u FROM public.users WHERE email='cba-correction-race-maker@example.invalid';
 SELECT * INTO STRICT sub FROM public.powerhub_create_subscriber(t,s,u,'CB-A mobile HTTP subscriber','0000000991',NULL,NULL,'residential',gen_random_uuid(),9999);
 IF sub.subscriber_id IS NULL OR sub.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_MOBILE_HTTP_SUBSCRIBER'; END IF;
 SELECT * INTO STRICT sub FROM public.powerhub_create_subscriber(t,s,u,'CB-A mobile outbox subscriber','0000000992',NULL,NULL,'residential',gen_random_uuid(),9999);
 IF sub.subscriber_id IS NULL OR sub.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_MOBILE_HTTP_OUTBOX_SUBSCRIBER'; END IF;
END $subscriber$;
COMMIT;
