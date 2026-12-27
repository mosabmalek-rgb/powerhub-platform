// Generate synthetic rehearsal SQL only. It refuses any non-disposable target;
// the application tables and trigger created by this script never commit.
import {readFileSync} from "node:fs";
const fixture = readFileSync(new URL("../supabase/tests/fixtures/pr359_cba_legacy_automation_cutover_candidate_20261213.sql",import.meta.url),"utf8");
const start = fixture.indexOf("CREATE FUNCTION public.powerhub_guard_unified_automation_insert_cba()");
const end = fixture.indexOf("\n\nDO $queue_provenance$",start);
const body = fixture.slice(start,end);
const oldCheck = "IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'CBA_DISPOSABLE_ONLY'; END IF;";
if(start<0||end<0||body.split(oldCheck).length!==2||!body.includes("CREATE TRIGGER powerhub_guard_unified_automation_insert_cba")) throw new Error("QUEUE_GUARD_SOURCE_DRIFT");
const rehearsalCheck = `IF NOT cba_epoch_fixture.matches_clean_seal(repeat('c',20),2,repeat('b',40),repeat('d',64))
 THEN RAISE EXCEPTION 'CBA_QUEUE_EPOCH_NOT_CLEAN' USING ERRCODE='55000'; END IF;`;
const trigger = body.replace(oldCheck,rehearsalCheck);
const runtime = readFileSync(new URL("../docs/security/pr359-cb-a-runtime-integration-draft-20261207.sql",import.meta.url),"utf8");
const helperStart=runtime.indexOf("CREATE FUNCTION public.powerhub_claim_unified_automation_run_v2(");
const helperEnd=runtime.indexOf("\nREVOKE ALL ON FUNCTION public.powerhub_claim_unified_automation_run_v2(",helperStart);
const runRoutines=runtime.slice(helperStart,helperEnd);
if(helperStart<0||helperEnd<0||!runRoutines.endsWith("END $fn$;")||
 !runRoutines.includes("r.lease_until>clock_timestamp() FOR UPDATE")||
 !runRoutines.includes("ON CONFLICT(automation_id,occurrence_key)")) throw new Error("QUEUE_ATTEMPT_SOURCE_DRIFT");

process.stdout.write(`BEGIN;
SET LOCAL statement_timeout='8s';
SET LOCAL lock_timeout='4s';
DO $$ BEGIN
 IF current_database()<>'ph_cba_epoch_fixture' OR inet_server_addr() IS DISTINCT FROM inet '127.0.0.1'
 THEN RAISE EXCEPTION 'CB_A_EPOCH_FIXTURE_DATABASE_REQUIRED'; END IF;
END $$;
-- Bind the exact synthetic seal from the independent cross-session proof.
CREATE ROLE cba_queue_fixture_writer NOLOGIN;
DO $$ DECLARE role_name text;
BEGIN
 FOREACH role_name IN ARRAY ARRAY['anon','authenticated','service_role'] LOOP
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname=role_name) THEN
   EXECUTE format('CREATE ROLE %I NOLOGIN',role_name);
  END IF;
 END LOOP;
END $$;
CREATE TABLE public.powerhub_message_automations(id bigint, tenant_id bigint,event_type text,template_id bigint,site_id bigint,send_type text,schedule_type text,enabled boolean DEFAULT true,archived_at timestamptz);
CREATE TABLE public.notification_messages(
 id int PRIMARY KEY, tenant_id bigint DEFAULT 1, automation_id bigint, event_type text, operation_key text, channel text DEFAULT 'sms',
 template_id bigint, payload jsonb, recipient text, subscriber_id bigint, invoice_id bigint, payment_id bigint,
 send_type text,schedule_type text,producer_attempt_id uuid,status text DEFAULT 'pending');
CREATE TABLE public.subscribers(id bigint, tenant_id bigint, site_id bigint, phone text);
CREATE TABLE public.powerhub_message_templates(id bigint, tenant_id bigint, is_active boolean, channel text);
CREATE TABLE public.invoices(id bigint, tenant_id bigint, site_id bigint, subscriber_id bigint, status text, balance_due numeric, due_date timestamptz);
CREATE TABLE public.payments(id bigint, tenant_id bigint, site_id bigint, subscriber_id bigint, invoice_id bigint, status text, payment_purpose text);
CREATE TABLE public.powerhub_payment_completion_targets_v2(payment_id bigint, tenant_id bigint, site_id bigint, automation_id bigint);
CREATE TABLE public.powerhub_message_automation_runs(id bigint GENERATED ALWAYS AS IDENTITY,
 tenant_id bigint,site_id bigint,automation_id bigint,occurrence_key text,producer_attempt_id uuid,status text,lease_until timestamptz,
 started_at timestamptz DEFAULT clock_timestamp(),finished_at timestamptz,error text,
 requested integer,queued integer,skipped integer,failed integer,UNIQUE(automation_id,occurrence_key));
${runRoutines}
REVOKE ALL ON FUNCTION public.powerhub_claim_unified_automation_run_v2(bigint,bigint,bigint,text,uuid),
 public.powerhub_touch_unified_automation_run_v2(bigint,bigint,bigint,text,uuid),
 public.powerhub_finish_unified_automation_run_v2(bigint,bigint,bigint,text,uuid,text,integer,integer,integer,integer,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.powerhub_claim_unified_automation_run_v2(bigint,bigint,bigint,text,uuid),
 public.powerhub_touch_unified_automation_run_v2(bigint,bigint,bigint,text,uuid),
 public.powerhub_finish_unified_automation_run_v2(bigint,bigint,bigint,text,uuid,text,integer,integer,integer,integer,text) TO cba_queue_fixture_writer;
REVOKE ALL ON FUNCTION public.powerhub_require_automation_attempt_v2(bigint,bigint,bigint,text,uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.powerhub_require_automation_attempt_v2(bigint,bigint,bigint,text,uuid) TO cba_queue_fixture_writer;
GRANT USAGE ON SCHEMA public,cba_epoch_fixture TO cba_queue_fixture_writer;
GRANT EXECUTE ON FUNCTION cba_epoch_fixture.matches_clean_seal(text,integer,text,text) TO cba_queue_fixture_writer;
GRANT SELECT,INSERT,UPDATE ON public.notification_messages TO cba_queue_fixture_writer;
GRANT SELECT ON public.powerhub_message_automations,public.subscribers,public.powerhub_message_templates,
 public.invoices,public.payments,public.powerhub_payment_completion_targets_v2 TO cba_queue_fixture_writer;
-- PostgreSQL row-locking clauses on source records require UPDATE privilege
-- on at least one column. This is fixture-only and rolls back with the roles.
GRANT UPDATE(status) ON public.invoices,public.payments TO cba_queue_fixture_writer;
GRANT UPDATE(enabled) ON public.powerhub_message_automations TO cba_queue_fixture_writer;
GRANT SELECT,INSERT,UPDATE ON public.powerhub_message_automation_runs TO cba_queue_fixture_writer;
INSERT INTO public.powerhub_message_automations(id,tenant_id,event_type) VALUES(10,1,'invoice_issued'),(12,2,'invoice_issued');
INSERT INTO public.powerhub_message_automations(id,tenant_id,event_type,template_id,site_id,send_type,schedule_type) VALUES (20,1,'payment_received',50,21,'automatic','none'),(30,1,'invoice_overdue',50,21,'automatic','none'),(40,1,'payment_received',50,21,'automatic','none');
INSERT INTO public.powerhub_message_automation_runs(tenant_id,site_id,automation_id,occurrence_key,producer_attempt_id,status,lease_until)
 SELECT 1,21,a,occ,'cba00000-0000-4000-8000-000000000001',
        CASE WHEN occ='finished' THEN 'completed' ELSE 'processing' END,
        clock_timestamp()+CASE WHEN occ='expired' THEN interval '-5 minutes' ELSE interval '15 minutes' END
 FROM unnest(ARRAY[20,30]) a CROSS JOIN unnest(ARRAY['expired','finished']) occ;
INSERT INTO public.powerhub_message_automation_runs(tenant_id,site_id,automation_id,occurrence_key,status,lease_until)
 VALUES(1,21,40,'legacy','processing',clock_timestamp()-interval '1 day');
INSERT INTO public.powerhub_message_automations(id,tenant_id,event_type,template_id,site_id,send_type,schedule_type)
 VALUES(50,1,'payment_received',50,21,'automatic','none');
INSERT INTO public.powerhub_message_automation_runs(tenant_id,site_id,automation_id,occurrence_key,status,lease_until,producer_attempt_id)
 VALUES(1,21,50,'recover','processing',clock_timestamp()-interval '1 day','cba00000-0000-4000-8000-000000000001');
INSERT INTO public.subscribers VALUES(100,1,21,'5550100');
INSERT INTO public.powerhub_message_templates VALUES(50,1,true,'sms');
INSERT INTO public.invoices VALUES
 (200,1,21,100,'overdue',25,statement_timestamp()-interval '1 day'),
 (201,1,21,100,'paid',0,statement_timestamp()-interval '1 day');
INSERT INTO public.payments VALUES
 (301,1,21,100,200,'completed','invoice_payment'),
 (302,1,21,100,200,'completed','security_deposit_refund'),
 (303,1,21,100,200,'completed','invoice_payment'),
 (304,1,21,100,200,'pending','invoice_payment');
INSERT INTO public.powerhub_payment_completion_targets_v2 VALUES
 (301,1,21,20),(302,1,21,20),(303,1,22,20),(304,1,21,20),(301,1,21,50);
${trigger}
SET LOCAL ROLE cba_queue_fixture_writer;
DO $$ BEGIN
 BEGIN
  INSERT INTO public.notification_messages(id,event_type) VALUES(1,'manual');
  RAISE EXCEPTION 'PREPARED_QUEUE_INSERTED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM <> 'CBA_QUEUE_EPOCH_NOT_CLEAN' THEN RAISE; END IF;
 END;
END $$;
RESET ROLE;
UPDATE cba_epoch_fixture.seal SET mode='clean';
SET LOCAL ROLE cba_queue_fixture_writer;
INSERT INTO public.notification_messages(id,event_type) VALUES(1,'manual');
INSERT INTO public.notification_messages(id,event_type,automation_id) VALUES(2,'invoice_issued',10);
UPDATE public.notification_messages SET status='delivered' WHERE id=2;
DO $$ BEGIN
 BEGIN
  INSERT INTO public.notification_messages(id,event_type,automation_id) VALUES(3,'invoice_issued',12);
  RAISE EXCEPTION 'CROSS_TENANT_INVOICE_INSERTED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM <> 'AUTOMATION_INVOICE_PRODUCER_SCOPE_MISMATCH' THEN RAISE; END IF;
 END;
 BEGIN
  INSERT INTO public.notification_messages(id,event_type,automation_id) VALUES(3,'payment_received',10);
  RAISE EXCEPTION 'LEGACY_AUTOMATION_INSERTED';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM <> 'AUTOMATION_LEGACY_DIRECT_INSERT_RETIRED' THEN RAISE; END IF;
 END;
 BEGIN
  UPDATE public.notification_messages SET operation_key='automation:10:forged' WHERE id=1;
  RAISE EXCEPTION 'MANUAL_PROVENANCE_REWRITTEN';
 EXCEPTION WHEN SQLSTATE '55000' THEN
  IF SQLERRM <> 'AUTOMATION_PRODUCER_IDENTITY_IMMUTABLE' THEN RAISE; END IF;
 END;
 IF (SELECT count(*) FROM public.notification_messages)<>2 OR
    (SELECT status FROM public.notification_messages WHERE id=2)<>'delivered'
 THEN RAISE EXCEPTION 'QUEUE_FIXTURE_EFFECT_MISMATCH'; END IF;
END $$;
DO $claims$
DECLARE first_id uuid:='cba00000-0000-4000-8000-000000000001';
DECLARE second_id uuid:='cba00000-0000-4000-8000-000000000002';
BEGIN
 IF public.powerhub_claim_unified_automation_run_v2(1,21,40,'new',first_id) IS DISTINCT FROM false
 OR public.powerhub_claim_unified_automation_run_v2(1,21,20,'fixture',first_id) IS DISTINCT FROM true
 OR public.powerhub_claim_unified_automation_run_v2(1,21,30,'fixture',first_id) IS DISTINCT FROM true
 OR public.powerhub_claim_unified_automation_run_v2(1,21,20,'fixture',second_id) IS DISTINCT FROM false
 OR public.powerhub_claim_unified_automation_run_v2(1,21,20,'competing_occurrence',second_id) IS DISTINCT FROM false
 OR public.powerhub_touch_unified_automation_run_v2(1,21,20,'fixture',first_id) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'FIXTURE_CLAIM_EFFECT_MISMATCH'; END IF;
END $claims$;
DO $lease$
DECLARE c record;
BEGIN
 FOR c IN SELECT * FROM (VALUES
   ('expired','cba00000-0000-4000-8000-000000000001'::uuid),
   ('finished','cba00000-0000-4000-8000-000000000001'::uuid),
   ('unknown','cba00000-0000-4000-8000-000000000001'::uuid),
   ('fixture','cba00000-0000-4000-8000-000000000002'::uuid)
 ) x(occ,attempt) LOOP
  BEGIN
   INSERT INTO public.notification_messages
    (id,event_type,automation_id,invoice_id,payment_id,operation_key,payload,subscriber_id,recipient,template_id,send_type,schedule_type,producer_attempt_id)
   VALUES(9,'payment_received',20,200,301,'automation:20:payment:301',
    jsonb_build_object('occurrenceKey',c.occ,'operationKey','automation:20:payment:301','automationId','20','renderedText','synthetic'),
    100,'5550100',50,'automatic','none',c.attempt);
   RAISE EXCEPTION 'STALE_AUTOMATION_RUN_ENQUEUED';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
   IF SQLERRM <> 'AUTOMATION_RUN_LEASE_LOST' THEN RAISE; END IF;
  END;
 END LOOP;
END $lease$;
DO $sources$
DECLARE c record;
BEGIN
 FOR c IN SELECT * FROM (VALUES
   (3,20,'payment_received',200,301,'automation:20:payment:301',NULL),
   (4,20,'payment_received',200,302,'automation:20:payment:302','AUTOMATION_DIRECT_PAYMENT_SOURCE_MISMATCH'),
   (5,20,'payment_received',200,303,'automation:20:payment:303','AUTOMATION_DIRECT_PAYMENT_SOURCE_MISMATCH'),
   (6,20,'payment_received',200,304,'automation:20:payment:304','AUTOMATION_DIRECT_PAYMENT_SOURCE_MISMATCH'),
   (7,30,'invoice_overdue',200,NULL,'automation:30:invoice:200:eligible',NULL),
   (8,30,'invoice_overdue',201,NULL,'automation:30:invoice:201:eligible','OVERDUE_INVOICE_NO_LONGER_ELIGIBLE')
 ) x(id,automation_id,event_type,invoice_id,payment_id,key,error) LOOP
  BEGIN
   INSERT INTO public.notification_messages
    (id,event_type,automation_id,invoice_id,payment_id,operation_key,payload,subscriber_id,recipient,template_id,send_type,schedule_type,producer_attempt_id)
   VALUES(c.id,c.event_type,c.automation_id,c.invoice_id,c.payment_id,c.key,
    jsonb_build_object('occurrenceKey','fixture','operationKey',c.key,'automationId',c.automation_id::text,'renderedText','synthetic'),
    100,'5550100',50,'automatic','none','cba00000-0000-4000-8000-000000000001');
   IF c.error IS NOT NULL THEN RAISE EXCEPTION 'INVALID_SOURCE_ENQUEUED'; END IF;
  EXCEPTION WHEN SQLSTATE '55000' THEN
   IF SQLERRM IS DISTINCT FROM c.error THEN RAISE; END IF;
  END;
 END LOOP;
 IF ARRAY(SELECT id FROM public.notification_messages ORDER BY id) IS DISTINCT FROM ARRAY[1,2,3,7]
 THEN RAISE EXCEPTION 'QUEUE_SOURCE_EFFECT_MISMATCH'; END IF;
END $sources$;
DO $finalize$
DECLARE first_id uuid:='cba00000-0000-4000-8000-000000000001';
DECLARE second_id uuid:='cba00000-0000-4000-8000-000000000002';
BEGIN
 BEGIN
  PERFORM public.powerhub_finish_unified_automation_run_v2(1,21,20,'fixture',second_id,'completed',1,1,0,0);
  RAISE EXCEPTION 'WRONG_ATTEMPT_FINALIZED';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM <> 'AUTOMATION_RUN_LEASE_LOST' THEN RAISE; END IF;
 END;
 PERFORM public.powerhub_finish_unified_automation_run_v2(1,21,20,'fixture',first_id,'completed',1,1,0,0);
 IF public.powerhub_claim_unified_automation_run_v2(1,21,20,'fixture',second_id) IS DISTINCT FROM false
 OR NOT EXISTS(SELECT FROM public.powerhub_message_automation_runs WHERE automation_id=20
  AND occurrence_key='fixture' AND status='completed' AND requested=1 AND queued=1 AND producer_attempt_id=first_id)
 OR EXISTS(SELECT FROM public.powerhub_message_automation_runs WHERE automation_id=40 AND occurrence_key='new')
 THEN RAISE EXCEPTION 'FIXTURE_FINISH_EFFECT_MISMATCH'; END IF;
END $finalize$;
DO $takeover$
DECLARE stale uuid:='cba00000-0000-4000-8000-000000000001';
DECLARE current_attempt uuid:='cba00000-0000-4000-8000-000000000002';
DECLARE original_id bigint;
BEGIN
 SELECT id INTO STRICT original_id FROM public.powerhub_message_automation_runs
 WHERE automation_id=50 AND occurrence_key='recover';
 IF public.powerhub_claim_unified_automation_run_v2(1,21,50,'recover',stale) IS DISTINCT FROM false
 OR public.powerhub_claim_unified_automation_run_v2(1,21,50,'recover',current_attempt) IS DISTINCT FROM true
 OR public.powerhub_touch_unified_automation_run_v2(1,21,50,'recover',current_attempt) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'FIXTURE_TAKEOVER_LEASE_MISMATCH'; END IF;
 BEGIN
  PERFORM public.powerhub_touch_unified_automation_run_v2(1,21,50,'recover',stale);
  RAISE EXCEPTION 'DISPLACED_ATTEMPT_RENEWED';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM <> 'AUTOMATION_RUN_LEASE_LOST' THEN RAISE; END IF;
 END;
 BEGIN
  INSERT INTO public.notification_messages
   (id,event_type,automation_id,invoice_id,payment_id,operation_key,payload,subscriber_id,recipient,template_id,send_type,schedule_type,producer_attempt_id)
  VALUES(10,'payment_received',50,200,301,'automation:50:payment:301',
   '{"occurrenceKey":"recover","operationKey":"automation:50:payment:301","automationId":"50","renderedText":"synthetic"}',
   100,'5550100',50,'automatic','none',stale);
  RAISE EXCEPTION 'DISPLACED_ATTEMPT_ENQUEUED';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM <> 'AUTOMATION_RUN_LEASE_LOST' THEN RAISE; END IF;
 END;
 INSERT INTO public.notification_messages
  (id,event_type,automation_id,invoice_id,payment_id,operation_key,payload,subscriber_id,recipient,template_id,send_type,schedule_type,producer_attempt_id)
 VALUES(10,'payment_received',50,200,301,'automation:50:payment:301',
  '{"occurrenceKey":"recover","operationKey":"automation:50:payment:301","automationId":"50","renderedText":"synthetic"}',
  100,'5550100',50,'automatic','none',current_attempt);
 PERFORM public.powerhub_finish_unified_automation_run_v2(1,21,50,'recover',current_attempt,'completed',1,1,0,0);
 IF (SELECT count(*) FROM public.notification_messages WHERE automation_id=50)<>1
 OR NOT EXISTS(SELECT FROM public.powerhub_message_automation_runs WHERE id=original_id
  AND producer_attempt_id=current_attempt AND status='completed' AND queued=1)
 THEN RAISE EXCEPTION 'FIXTURE_TAKEOVER_EFFECT_MISMATCH'; END IF;
END $takeover$;
ROLLBACK;
DO $$ BEGIN
 IF to_regclass('public.notification_messages') IS NOT NULL OR
    (SELECT mode FROM cba_epoch_fixture.seal) IS DISTINCT FROM 'prepared'
 THEN RAISE EXCEPTION 'QUEUE_FIXTURE_LEFT_SIDE_EFFECTS'; END IF;
END $$;
SELECT 'CB_A_CLEAN_EPOCH_QUEUE_PASS prepared_denied=true manual_invoice_preserved=true status_update_preserved=true legacy_insert_denied=true cross_tenant_denied=true provenance_immutable=true rollback=true sends=0';
SELECT 'CB_A_CLEAN_EPOCH_QUEUE_SOURCE_PASS completed_payment=true overdue_invoice=true refund_denied=true wrong_site_denied=true pending_payment_denied=true paid_invoice_denied=true exact_lease_checker=true expired_finished_unknown_stale_attempts_denied=true real_claim_touch_finish=true expired_legacy_blocks_claim=true terminal_reclaim_denied=true sends=0';
SELECT 'CB_A_CLEAN_EPOCH_QUEUE_TAKEOVER_PASS expired_v2_reassigned=true same_attempt_denied=true stale_touch_denied=true stale_enqueue_denied=true exact_run_preserved=true sends=0';
`);
