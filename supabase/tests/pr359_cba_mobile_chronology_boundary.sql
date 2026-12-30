-- Committed newer-approved chronology only; no archive upload or invoice issue.
BEGIN ISOLATION LEVEL READ COMMITTED;
DO $guard$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres' OR session_user<>'postgres'
 OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 THEN RAISE EXCEPTION 'CB_A_CHRONOLOGY_DISPOSABLE_ONLY'; END IF;
END $guard$;
SET LOCAL ROLE service_role;
DO $seed$
DECLARE t bigint;s bigint;owner_id bigint;reader_id bigint;a bigint;b bigint;row_data record;approved record;
 new_at timestamptz;old_at timestamptz;early_at timestamptz;legacy_op uuid:=gen_random_uuid();audit_before bigint;
BEGIN
 SELECT x.id,y.id INTO STRICT t,s FROM public.tenants x JOIN public.sites y ON y.tenant_id=x.id WHERE x.slug='cba-correction-race-fixture';
 SELECT u.id INTO STRICT owner_id FROM public.users u JOIN public.tenant_members m ON m.user_id=u.id AND m.tenant_id=t JOIN public.staff_profiles p ON p.user_id=u.id AND p.tenant_id=t AND p.site_id=s WHERE u.email='cba-correction-race-maker@example.invalid' AND u.account_status='active' AND m.role='owner' AND m.is_active AND m.membership_status='active' AND p.role='owner' AND p.is_active;
 SELECT u.id INTO STRICT reader_id FROM public.users u JOIN public.tenant_members m ON m.user_id=u.id AND m.tenant_id=t JOIN public.staff_profiles p ON p.user_id=u.id AND p.tenant_id=t AND p.site_id=s WHERE u.email='cba-mobile-http-reader@example.invalid' AND u.account_status='active' AND m.role='member' AND m.is_active AND m.membership_status='active' AND p.role='technician' AND p.is_active AND p.permissions @> '["recordReadings","accessFieldApp"]'::jsonb;
 IF EXISTS(SELECT FROM public.subscribers WHERE tenant_id=t AND phone IN ('0000000981','0000000982')) THEN RAISE EXCEPTION 'CB_A_CHRONOLOGY_FIXTURE_COLLISION'; END IF;
 SELECT sub.subscriber_id INTO STRICT a FROM public.powerhub_create_subscriber(t,s,owner_id,'CB-A chronology A','0000000981',NULL,NULL,'residential',gen_random_uuid(),9999) sub;
 SELECT sub.subscriber_id INTO STRICT b FROM public.powerhub_create_subscriber(t,s,owner_id,'CB-A chronology B','0000000982',NULL,NULL,'residential',gen_random_uuid(),9999) sub;
 IF EXISTS(SELECT FROM public.field_reading_distribution_settings WHERE tenant_id=t AND site_id=s AND is_enabled) AND EXISTS(SELECT FROM public.subscribers WHERE id IN(a,b) AND assigned_reader_user_id IS DISTINCT FROM reader_id) THEN RAISE EXCEPTION 'CB_A_CHRONOLOGY_FIXTURE_DISTRIBUTION';END IF;
 SELECT c.cycle_start_at INTO STRICT new_at FROM public.powerhub_cycle_for_reading(t,s,now()) c;
 old_at:=new_at-interval '1 microsecond';
 SELECT c.cycle_start_at-interval '1 microsecond' INTO STRICT early_at FROM public.powerhub_cycle_for_reading(t,s,old_at)c;
 SELECT * INTO STRICT row_data FROM public.powerhub_mobile_create_field_reading(t,s,reader_id,a,gen_random_uuid(),new_at,100,'manual',NULL,NULL,NULL,false,false,'technician',NULL,NULL);
 IF row_data.status<>'pending_review' OR row_data.replayed THEN RAISE EXCEPTION 'CB_A_CHRONOLOGY_A_SEED';END IF;
 SELECT * INTO STRICT approved FROM public.powerhub_approve_reading(t,s,owner_id,row_data.reading_id,1);
 IF approved.reading_id IS DISTINCT FROM row_data.reading_id OR approved.version_no IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'CB_A_CHRONOLOGY_A_APPROVE';END IF;
 SELECT * INTO STRICT row_data FROM public.powerhub_mobile_create_field_reading(t,s,reader_id,b,gen_random_uuid(),early_at,50,'manual',NULL,NULL,NULL,false,false,'technician',NULL,NULL);
 IF row_data.status<>'pending_review' OR row_data.replayed THEN RAISE EXCEPTION 'CB_A_CHRONOLOGY_B_SEED';END IF;
 SELECT * INTO STRICT approved FROM public.powerhub_approve_reading(t,s,owner_id,row_data.reading_id,1);
 IF approved.reading_id IS DISTINCT FROM row_data.reading_id OR approved.version_no IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'CB_A_CHRONOLOGY_B_APPROVE';END IF;
 SELECT count(*) INTO audit_before FROM public.audit_logs WHERE tenant_id=t;
 BEGIN
  SELECT * INTO STRICT row_data FROM public.powerhub_mobile_create_field_reading(t,s,reader_id,a,legacy_op,old_at,120,'manual',NULL,NULL,NULL,false,false,'technician',NULL,NULL);
  IF row_data.status<>'pending_review' OR row_data.replayed OR row_data.consumption_kwh IS DISTINCT FROM 20::numeric OR NOT EXISTS(SELECT FROM public.meter_readings r WHERE r.id=row_data.reading_id AND r.reading_at=old_at AND r.previous_reading_value=100) THEN RAISE EXCEPTION 'CB_A_CHRONOLOGY_LEGACY_NOT_REPRODUCED';END IF;
  RAISE SQLSTATE 'ZC221';
 EXCEPTION WHEN SQLSTATE 'ZC221' THEN NULL;
 END;
 IF EXISTS(SELECT FROM public.meter_readings WHERE client_operation_id=legacy_op::text) OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=t)<>audit_before THEN RAISE EXCEPTION 'CB_A_CHRONOLOGY_LEGACY_ROLLBACK';END IF;
 RAISE NOTICE 'PR359_CBA_MOBILE_CHRONOLOGY_LEGACY_REPRODUCED old_timestamp=true wrong_previous=true synthetic_rollback=true';
END $seed$;
RESET ROLE;
-- @CBA_MOBILE_CHRONOLOGY_CANDIDATE@
SET LOCAL ROLE service_role;
DO $proof$
DECLARE t bigint;s bigint;owner_id bigint;reader_id bigint;a bigint;b bigint;new_at timestamptz;old_at timestamptz;v numeric;op uuid;
 delayed_op uuid:=gen_random_uuid();delayed_id bigint;row_data record;approved record;denied boolean;audit_before bigint;money_before bigint[];
BEGIN
 SELECT x.id,y.id INTO STRICT t,s FROM public.tenants x JOIN public.sites y ON y.tenant_id=x.id WHERE x.slug='cba-correction-race-fixture';
 SELECT id INTO STRICT owner_id FROM public.users WHERE email='cba-correction-race-maker@example.invalid';
 SELECT id INTO STRICT reader_id FROM public.users WHERE email='cba-mobile-http-reader@example.invalid';
 SELECT id INTO STRICT a FROM public.subscribers WHERE tenant_id=t AND site_id=s AND phone='0000000981';
 SELECT id INTO STRICT b FROM public.subscribers WHERE tenant_id=t AND site_id=s AND phone='0000000982';
 SELECT c.cycle_start_at INTO STRICT new_at FROM public.powerhub_cycle_for_reading(t,s,now()) c;old_at:=new_at-interval '1 microsecond';
 money_before:=ARRAY[(SELECT count(*) FROM public.invoices WHERE tenant_id=t),(SELECT count(*) FROM public.payments WHERE tenant_id=t),(SELECT count(*) FROM public.account_transactions WHERE tenant_id=t),(SELECT count(*) FROM public.financial_gl_entries WHERE tenant_id=t)];
 SELECT count(*) INTO audit_before FROM public.audit_logs WHERE tenant_id=t;
 FOREACH v IN ARRAY ARRAY[90::numeric,120::numeric] LOOP
  op:=gen_random_uuid();denied:=false;
  BEGIN
   PERFORM * FROM public.powerhub_mobile_create_field_reading(t,s,reader_id,a,op,old_at,v,'manual',NULL,NULL,NULL,false,false,'technician',NULL,NULL);
  EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'MOBILE_READING_OUT_OF_ORDER' THEN RAISE; END IF;denied:=true;END;
  IF NOT denied OR EXISTS(SELECT FROM public.meter_readings WHERE client_operation_id=op::text) OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=t)<>audit_before THEN RAISE EXCEPTION 'CB_A_CHRONOLOGY_DENIAL_MUTATED_STATE %',v;END IF;
 END LOOP;
 SELECT * INTO STRICT row_data FROM public.powerhub_mobile_create_field_reading(t,s,reader_id,b,delayed_op,old_at,70,'manual',NULL,NULL,NULL,false,false,'technician',NULL,NULL);delayed_id:=row_data.reading_id;
 IF row_data.status<>'pending_review' OR row_data.replayed OR row_data.consumption_kwh IS DISTINCT FROM 20::numeric OR NOT EXISTS(SELECT FROM public.meter_readings r WHERE r.id=delayed_id AND r.reading_at=old_at AND r.previous_reading_value=50 AND r.reading_value=70) THEN RAISE EXCEPTION 'CB_A_CHRONOLOGY_DELAYED_VALID_DENIED';END IF;
 SELECT * INTO STRICT approved FROM public.powerhub_approve_reading(t,s,owner_id,delayed_id,1);
 IF approved.reading_id IS DISTINCT FROM delayed_id OR approved.version_no IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'CB_A_CHRONOLOGY_DELAYED_APPROVE';END IF;
 SELECT * INTO STRICT row_data FROM public.powerhub_mobile_create_field_reading(t,s,reader_id,b,gen_random_uuid(),new_at,100,'manual',NULL,NULL,NULL,false,false,'technician',NULL,NULL);
 IF row_data.status<>'pending_review' OR row_data.replayed OR row_data.consumption_kwh IS DISTINCT FROM 30::numeric THEN RAISE EXCEPTION 'CB_A_CHRONOLOGY_NEWER_WRITER';END IF;
 SELECT * INTO STRICT approved FROM public.powerhub_approve_reading(t,s,owner_id,row_data.reading_id,1);
 IF approved.reading_id IS DISTINCT FROM row_data.reading_id OR approved.version_no IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'CB_A_CHRONOLOGY_NEWER_APPROVE';END IF;
 SELECT count(*) INTO audit_before FROM public.audit_logs WHERE tenant_id=t;
 SELECT * INTO STRICT row_data FROM public.powerhub_mobile_create_field_reading(t,s,reader_id,b,delayed_op,old_at,70,'manual',NULL,NULL,NULL,false,false,'technician',NULL,NULL);
 IF row_data.reading_id IS DISTINCT FROM delayed_id OR NOT row_data.replayed OR row_data.status<>'approved' OR row_data.consumption_kwh IS DISTINCT FROM 20::numeric THEN RAISE EXCEPTION 'CB_A_CHRONOLOGY_REPLAY_CHANGED';END IF;
 denied:=false;
 BEGIN
  PERFORM * FROM public.powerhub_mobile_create_field_reading(t,s,reader_id,b,delayed_op,old_at,71,'manual',NULL,NULL,NULL,false,false,'technician',NULL,NULL);
 EXCEPTION WHEN SQLSTATE '23505' THEN IF SQLERRM<>'MOBILE_READING_IDEMPOTENCY_KEY_REUSED' THEN RAISE;END IF;denied:=true;END;
 IF NOT denied OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=t)<>audit_before OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=t AND entity_type='meter_reading' AND entity_id=delayed_id::text AND action='mobile_create' AND after_data->>'clientOperationId'=delayed_op::text AND after_data->>'requestFingerprint' LIKE 'mobile-reading-v1:%')<>1 THEN RAISE EXCEPTION 'CB_A_CHRONOLOGY_REPLAY_AUDIT';END IF;
 IF ARRAY[(SELECT count(*) FROM public.invoices WHERE tenant_id=t),(SELECT count(*) FROM public.payments WHERE tenant_id=t),(SELECT count(*) FROM public.account_transactions WHERE tenant_id=t),(SELECT count(*) FROM public.financial_gl_entries WHERE tenant_id=t)] IS DISTINCT FROM money_before THEN RAISE EXCEPTION 'CB_A_CHRONOLOGY_FINANCIAL_EFFECT';END IF;
 RAISE NOTICE 'PR359_CBA_MOBILE_CHRONOLOGY_GUARD_PASS newer_approved_lower_and_higher_denied=true delayed_no_newer_allowed=true exact_replay=true changed_intent_denied=true no_financial_effect=true historical_upload=false';
END $proof$;
ROLLBACK;
