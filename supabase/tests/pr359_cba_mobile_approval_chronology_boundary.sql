-- Mobile-origin pending approval chronology, rollback-only.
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
DECLARE t bigint;s bigint;owner_id bigint;reader_id bigint;a bigint;b bigint;c bigint;sid bigint;new_at timestamptz;old_at timestamptz;early_at timestamptz;row_data record;ar record;old_id bigint;new_id bigint;legacy_audit bigint;
BEGIN
 SELECT x.id,y.id INTO STRICT t,s FROM public.tenants x JOIN public.sites y ON y.tenant_id=x.id WHERE x.slug='cba-correction-race-fixture';
 SELECT u.id INTO STRICT owner_id FROM public.users u JOIN public.tenant_members m ON m.user_id=u.id AND m.tenant_id=t JOIN public.staff_profiles p ON p.user_id=u.id AND p.tenant_id=t AND p.site_id=s WHERE u.email='cba-correction-race-maker@example.invalid' AND u.account_status='active' AND m.role='owner' AND m.is_active AND m.membership_status='active' AND p.role='owner' AND p.is_active;
 SELECT u.id INTO STRICT reader_id FROM public.users u JOIN public.tenant_members m ON m.user_id=u.id AND m.tenant_id=t JOIN public.staff_profiles p ON p.user_id=u.id AND p.tenant_id=t AND p.site_id=s WHERE u.email='cba-mobile-http-reader@example.invalid' AND u.account_status='active' AND m.role='member' AND m.is_active AND m.membership_status='active' AND p.role='technician' AND p.is_active AND p.permissions @> '["recordReadings","accessFieldApp"]'::jsonb;
 IF EXISTS(SELECT FROM public.subscribers WHERE tenant_id=t AND phone IN ('0000000984','0000000985','0000000986')) THEN RAISE EXCEPTION 'CB_A_APPROVAL_CHRONOLOGY_COLLISION';END IF;
 SELECT x.subscriber_id INTO STRICT a FROM public.powerhub_create_subscriber(t,s,owner_id,'CB-A approval A','0000000984',NULL,NULL,'residential',gen_random_uuid(),9999)x;
 SELECT x.subscriber_id INTO STRICT b FROM public.powerhub_create_subscriber(t,s,owner_id,'CB-A approval B','0000000985',NULL,NULL,'residential',gen_random_uuid(),9999)x;
 SELECT x.subscriber_id INTO STRICT c FROM public.powerhub_create_subscriber(t,s,owner_id,'CB-A approval nonmobile sentinel','0000000986',NULL,NULL,'residential',gen_random_uuid(),9999)x;
 IF EXISTS(SELECT FROM public.field_reading_distribution_settings WHERE tenant_id=t AND site_id=s AND is_enabled) AND EXISTS(SELECT FROM public.subscribers WHERE id IN(a,b) AND assigned_reader_user_id IS DISTINCT FROM reader_id) THEN RAISE EXCEPTION 'CB_A_APPROVAL_CHRONOLOGY_DISTRIBUTION';END IF;
 SELECT x.cycle_start_at INTO STRICT new_at FROM public.powerhub_cycle_for_reading(t,s,now())x;
 old_at:=new_at-interval '1 microsecond';SELECT x.cycle_start_at-interval '1 microsecond' INTO STRICT early_at FROM public.powerhub_cycle_for_reading(t,s,old_at)x;
 FOREACH sid IN ARRAY ARRAY[a,b] LOOP
  SELECT * INTO STRICT row_data FROM public.powerhub_mobile_create_field_reading(t,s,reader_id,sid,gen_random_uuid(),early_at,50,'manual',NULL,NULL,NULL,false,false,'technician',NULL,NULL);
  SELECT * INTO STRICT ar FROM public.powerhub_approve_reading(t,s,owner_id,row_data.reading_id,1);
  IF ar.version_no<>2 THEN RAISE EXCEPTION 'CB_A_APPROVAL_CHRONOLOGY_BASELINE';END IF;
  SELECT * INTO STRICT row_data FROM public.powerhub_mobile_create_field_reading(t,s,reader_id,sid,gen_random_uuid(),old_at,70,'manual',NULL,NULL,NULL,false,false,'technician',NULL,NULL);
  IF row_data.status<>'pending_review' OR row_data.consumption_kwh<>20 OR row_data.replayed THEN RAISE EXCEPTION 'CB_A_APPROVAL_CHRONOLOGY_OLD_SEED';END IF;
  SELECT * INTO STRICT row_data FROM public.powerhub_mobile_create_field_reading(t,s,reader_id,sid,gen_random_uuid(),new_at,100,'manual',NULL,NULL,NULL,false,false,'technician',NULL,NULL);
  IF row_data.status<>'pending_review' OR row_data.consumption_kwh<>50 OR row_data.replayed THEN RAISE EXCEPTION 'CB_A_APPROVAL_CHRONOLOGY_NEW_SEED';END IF;
 END LOOP;
 -- Nonmobile synthetic trigger scope sentinel, not a product approval claim.
 INSERT INTO public.meter_readings(tenant_id,subscriber_id,client_operation_id,reading_at,reading_value,previous_reading_value,consumption_kwh,status,entered_by_user_id)
 VALUES(t,c,gen_random_uuid()::text,old_at,70,50,20,'pending_review',owner_id),
 (t,c,gen_random_uuid()::text,new_at,100,70,30,'approved',owner_id);
 SELECT count(*) INTO legacy_audit FROM public.audit_logs WHERE tenant_id=t;
 FOREACH sid IN ARRAY ARRAY[a,b] LOOP
  SELECT id INTO STRICT old_id FROM public.meter_readings WHERE tenant_id=t AND subscriber_id=sid AND reading_at=old_at;
  SELECT id INTO STRICT new_id FROM public.meter_readings WHERE tenant_id=t AND subscriber_id=sid AND reading_at=new_at;
  BEGIN
   IF sid=a THEN PERFORM * FROM public.powerhub_approve_reading(t,s,owner_id,old_id,1);PERFORM * FROM public.powerhub_approve_reading(t,s,owner_id,new_id,1);
   ELSE PERFORM * FROM public.powerhub_approve_reading(t,s,owner_id,new_id,1);PERFORM * FROM public.powerhub_approve_reading(t,s,owner_id,old_id,1);END IF;
   IF (SELECT count(*) FROM public.meter_readings WHERE id IN(old_id,new_id) AND status='approved' AND version_no=2)<>2 OR NOT EXISTS(SELECT FROM public.meter_readings WHERE id=new_id AND previous_reading_value=50 AND consumption_kwh=50) THEN RAISE EXCEPTION 'CB_A_APPROVAL_CHRONOLOGY_LEGACY_NOT_REPRODUCED';END IF;
   RAISE SQLSTATE 'ZC221';
  EXCEPTION WHEN SQLSTATE 'ZC221' THEN NULL;END;
  IF (SELECT count(*) FROM public.meter_readings WHERE id IN(old_id,new_id) AND status='pending_review' AND version_no=1)<>2 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=t)<>legacy_audit THEN RAISE EXCEPTION 'CB_A_APPROVAL_CHRONOLOGY_LEGACY_ROLLBACK';END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_MOBILE_APPROVAL_CHRONOLOGY_LEGACY_REPRODUCED stale_baseline=true old_after_new=true rollback=true';
END $seed$;
RESET ROLE;
-- @CBA_MOBILE_APPROVAL_CHRONOLOGY_CANDIDATE@
SET LOCAL ROLE service_role;
DO $proof$
DECLARE t bigint;s bigint;owner_id bigint;reader_id bigint;a bigint;b bigint;c bigint;new_at timestamptz;old_at timestamptz;old_a bigint;new_a bigint;old_b bigint;new_b bigint;old_c bigint;op uuid;original_op uuid;denied boolean;prior jsonb;audit_before bigint;money_before bigint[];ar record;row_data record;
BEGIN
 SELECT x.id,y.id INTO STRICT t,s FROM public.tenants x JOIN public.sites y ON y.tenant_id=x.id WHERE x.slug='cba-correction-race-fixture';
 SELECT id INTO STRICT owner_id FROM public.users WHERE email='cba-correction-race-maker@example.invalid';SELECT id INTO STRICT reader_id FROM public.users WHERE email='cba-mobile-http-reader@example.invalid';
 SELECT id INTO STRICT a FROM public.subscribers WHERE tenant_id=t AND site_id=s AND phone='0000000984';SELECT id INTO STRICT b FROM public.subscribers WHERE tenant_id=t AND site_id=s AND phone='0000000985';SELECT id INTO STRICT c FROM public.subscribers WHERE tenant_id=t AND site_id=s AND phone='0000000986';
 SELECT x.cycle_start_at INTO STRICT new_at FROM public.powerhub_cycle_for_reading(t,s,now())x;old_at:=new_at-interval '1 microsecond';
 SELECT id INTO STRICT old_a FROM public.meter_readings WHERE tenant_id=t AND subscriber_id=a AND reading_at=old_at;SELECT id,client_operation_id::uuid INTO STRICT new_a,original_op FROM public.meter_readings WHERE tenant_id=t AND subscriber_id=a AND reading_at=new_at;
 SELECT id INTO STRICT old_b FROM public.meter_readings WHERE tenant_id=t AND subscriber_id=b AND reading_at=old_at;SELECT id INTO STRICT new_b FROM public.meter_readings WHERE tenant_id=t AND subscriber_id=b AND reading_at=new_at;SELECT id INTO STRICT old_c FROM public.meter_readings WHERE tenant_id=t AND subscriber_id=c AND reading_at=old_at;
 money_before:=ARRAY[(SELECT count(*) FROM public.invoices WHERE tenant_id=t),(SELECT count(*) FROM public.payments WHERE tenant_id=t),(SELECT count(*) FROM public.account_transactions WHERE tenant_id=t),(SELECT count(*) FROM public.financial_gl_entries WHERE tenant_id=t),(SELECT count(*) FROM public.notification_messages WHERE tenant_id=t)];
 op:=gen_random_uuid();SELECT count(*) INTO audit_before FROM public.audit_logs WHERE tenant_id=t;denied:=false;
 BEGIN PERFORM * FROM public.powerhub_mobile_create_field_reading(t,s,reader_id,b,op,old_at,71,'manual',NULL,NULL,NULL,false,false,'technician',NULL,NULL);
 EXCEPTION WHEN SQLSTATE '23505' THEN IF SQLERRM<>'READING_ALREADY_EXISTS_IN_CYCLE' THEN RAISE;END IF;denied:=true;END;
 IF NOT denied OR EXISTS(SELECT FROM public.meter_readings WHERE client_operation_id=op::text) OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=t)<>audit_before THEN RAISE EXCEPTION 'CB_A_APPROVAL_CHRONOLOGY_DUPLICATE';END IF;
 SELECT * INTO STRICT ar FROM public.powerhub_approve_reading(t,s,owner_id,old_a,1);IF ar.reading_id<>old_a OR ar.version_no<>2 THEN RAISE EXCEPTION 'CB_A_APPROVAL_CHRONOLOGY_OLD_VALID';END IF;
 SELECT to_jsonb(r) INTO STRICT prior FROM public.meter_readings r WHERE id=new_a;SELECT count(*) INTO audit_before FROM public.audit_logs WHERE tenant_id=t;denied:=false;
 BEGIN PERFORM * FROM public.powerhub_approve_reading(t,s,owner_id,new_a,1);EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'MOBILE_READING_STALE_BASELINE' THEN RAISE;END IF;denied:=true;END;
 IF NOT denied OR (SELECT to_jsonb(r) FROM public.meter_readings r WHERE id=new_a) IS DISTINCT FROM prior OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=t)<>audit_before THEN RAISE EXCEPTION 'CB_A_APPROVAL_CHRONOLOGY_STALE_CHANGED';END IF;
 -- The actual atomic approval+invoice routine must hit the same trigger
 -- before issuing an invoice or creating a notification.
 denied:=false;
 BEGIN PERFORM * FROM public.powerhub_approve_and_issue_mobile_reading(t,s,owner_id,new_a,1,now()+interval '14 days',to_char(new_at AT TIME ZONE 'Asia/Gaza','YYYY-MM'),0);
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'MOBILE_READING_STALE_BASELINE' THEN RAISE;END IF;denied:=true;END;
 IF NOT denied OR (SELECT to_jsonb(r) FROM public.meter_readings r WHERE id=new_a) IS DISTINCT FROM prior
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=t)<>audit_before
 OR ARRAY[(SELECT count(*) FROM public.invoices WHERE tenant_id=t),(SELECT count(*) FROM public.payments WHERE tenant_id=t),(SELECT count(*) FROM public.account_transactions WHERE tenant_id=t),(SELECT count(*) FROM public.financial_gl_entries WHERE tenant_id=t),(SELECT count(*) FROM public.notification_messages WHERE tenant_id=t)] IS DISTINCT FROM money_before
 THEN RAISE EXCEPTION 'CB_A_APPROVAL_CHRONOLOGY_ATOMIC_INVOICE_EFFECT';END IF;
 SELECT * INTO STRICT ar FROM public.powerhub_update_pending_reading(t,s,owner_id,new_a,1,100,new_at,NULL);
 IF ar.consumption_kwh IS DISTINCT FROM 30::numeric OR NOT EXISTS(SELECT FROM public.meter_readings WHERE id=new_a AND status='pending_review' AND version_no=2 AND previous_reading_value=70 AND consumption_kwh=30) THEN RAISE EXCEPTION 'CB_A_APPROVAL_CHRONOLOGY_EXPLICIT_EDIT';END IF;
 SELECT * INTO STRICT ar FROM public.powerhub_approve_reading(t,s,owner_id,new_a,2);IF ar.reading_id<>new_a OR ar.version_no<>3 OR NOT EXISTS(SELECT FROM public.meter_readings WHERE id=new_a AND status='approved' AND previous_reading_value=70 AND consumption_kwh=30 AND version_no=3) THEN RAISE EXCEPTION 'CB_A_APPROVAL_CHRONOLOGY_REVIEW_APPROVE';END IF;
 SELECT count(*) INTO audit_before FROM public.audit_logs WHERE tenant_id=t;
 SELECT * INTO STRICT row_data FROM public.powerhub_mobile_create_field_reading(t,s,reader_id,a,original_op,new_at,100,'manual',NULL,NULL,NULL,false,false,'technician',NULL,NULL);
 IF row_data.reading_id<>new_a OR NOT row_data.replayed OR row_data.status<>'approved' OR row_data.consumption_kwh IS DISTINCT FROM 30::numeric THEN RAISE EXCEPTION 'CB_A_APPROVAL_CHRONOLOGY_REPLAY';END IF;
 denied:=false;BEGIN PERFORM * FROM public.powerhub_mobile_create_field_reading(t,s,reader_id,a,original_op,new_at,101,'manual',NULL,NULL,NULL,false,false,'technician',NULL,NULL);EXCEPTION WHEN SQLSTATE '23505' THEN IF SQLERRM<>'MOBILE_READING_IDEMPOTENCY_KEY_REUSED' THEN RAISE;END IF;denied:=true;END;
 IF NOT denied OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=t)<>audit_before OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=t AND entity_type='meter_reading' AND entity_id=new_a::text AND action='mobile_create' AND after_data->>'clientOperationId'=original_op::text)<>1 THEN RAISE EXCEPTION 'CB_A_APPROVAL_CHRONOLOGY_REPLAY_AUDIT';END IF;
 SELECT * INTO STRICT ar FROM public.powerhub_approve_reading(t,s,owner_id,new_b,1);IF ar.reading_id<>new_b OR ar.version_no<>2 THEN RAISE EXCEPTION 'CB_A_APPROVAL_CHRONOLOGY_NEW_VALID';END IF;
 SELECT to_jsonb(r) INTO STRICT prior FROM public.meter_readings r WHERE id=old_b;SELECT count(*) INTO audit_before FROM public.audit_logs WHERE tenant_id=t;denied:=false;
 BEGIN PERFORM * FROM public.powerhub_approve_reading(t,s,owner_id,old_b,1);EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'MOBILE_READING_OUT_OF_ORDER' THEN RAISE;END IF;denied:=true;END;
 IF NOT denied OR (SELECT to_jsonb(r) FROM public.meter_readings r WHERE id=old_b) IS DISTINCT FROM prior OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=t)<>audit_before THEN RAISE EXCEPTION 'CB_A_APPROVAL_CHRONOLOGY_OUT_OF_ORDER_CHANGED';END IF;
 SELECT * INTO STRICT ar FROM public.powerhub_approve_reading(t,s,owner_id,old_c,1);
 IF ar.reading_id<>old_c OR ar.version_no<>2 OR EXISTS(SELECT FROM public.audit_logs WHERE tenant_id=t AND entity_type='meter_reading' AND entity_id=old_c::text AND action='mobile_create') THEN RAISE EXCEPTION 'CB_A_APPROVAL_CHRONOLOGY_NONMOBILE_CHANGED';END IF;
 IF ARRAY[(SELECT count(*) FROM public.invoices WHERE tenant_id=t),(SELECT count(*) FROM public.payments WHERE tenant_id=t),(SELECT count(*) FROM public.account_transactions WHERE tenant_id=t),(SELECT count(*) FROM public.financial_gl_entries WHERE tenant_id=t),(SELECT count(*) FROM public.notification_messages WHERE tenant_id=t)] IS DISTINCT FROM money_before THEN RAISE EXCEPTION 'CB_A_APPROVAL_CHRONOLOGY_FINANCIAL_EFFECT';END IF;
 RAISE NOTICE 'PR359_CBA_MOBILE_APPROVAL_CHRONOLOGY_GUARD_PASS atomic_issue_denied=true stale_baseline_denied=true newer_first_old_denied=true explicit_edit_approve=true exact_mobile_replay=true duplicate_unchanged=true nonmobile_scope_unchanged=true no_financial_effect=true global_chronology=false';
END $proof$;
ROLLBACK;
