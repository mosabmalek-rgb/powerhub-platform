-- Disposable clone only; real mobile HTTP uses a dedicated technician and subscriber.
BEGIN;
CREATE TEMP TABLE cba_mobile_auth_identity(id uuid PRIMARY KEY,email text UNIQUE NOT NULL) ON COMMIT DROP;
INSERT INTO pg_temp.cba_mobile_auth_identity VALUES (:'cba_auth_user_id'::uuid,'cba-mobile-http-reader@example.invalid'),
 (:'cba_field_auth_user_id'::uuid,'cba-mounted-field-reader@example.invalid');
DO $fixture$
DECLARE t bigint; s bigint; u bigint; identity record;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_MOBILE_HTTP_DISPOSABLE_ONLY'; END IF;
 SELECT x.id,y.id INTO STRICT t,s FROM public.tenants x JOIN public.sites y ON y.tenant_id=x.id WHERE x.slug='cba-correction-race-fixture';
 IF EXISTS(SELECT 1 FROM public.users account JOIN pg_temp.cba_mobile_auth_identity i
           ON i.id=account.auth_user_id OR i.email=account.email)
 THEN RAISE EXCEPTION 'CB_A_MOBILE_HTTP_FIXTURE_COLLISION'; END IF;
 -- Both subjects come from the isolated Auth service. The clone stores no passwords.
 FOR identity IN SELECT id,email FROM pg_temp.cba_mobile_auth_identity ORDER BY email LOOP
  INSERT INTO auth.users(id,email,aud,role) VALUES(identity.id,identity.email,'authenticated','authenticated');
  INSERT INTO public.users(auth_user_id,name,email,role,account_status,must_change_password)
  VALUES(identity.id,'CB-A disposable reader',identity.email,'user','active',false);
  SELECT id INTO STRICT u FROM public.users WHERE auth_user_id=identity.id;
  INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status)
  VALUES(t,u,'member',true,'active');
  INSERT INTO public.staff_profiles(tenant_id,site_id,user_id,role,is_active,permissions)
  VALUES(t,s,u,'technician',true,'["recordReadings","accessFieldApp"]'::jsonb);
 END LOOP;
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
 SELECT * INTO STRICT sub FROM public.powerhub_create_subscriber(t,s,u,'CB-A dedicated mounted field subscriber','0000000996',NULL,NULL,'residential',gen_random_uuid(),9999);
 IF sub.subscriber_id IS NULL OR sub.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_MOUNTED_FIELD_SUBSCRIBER'; END IF;
END $subscriber$;
COMMIT;
