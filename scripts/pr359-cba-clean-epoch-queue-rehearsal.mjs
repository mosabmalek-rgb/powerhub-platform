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
CREATE TABLE public.powerhub_message_automations(id bigint, tenant_id bigint,event_type text,template_id bigint,site_id bigint,send_type text,schedule_type text);
CREATE TABLE public.notification_messages(
 id int PRIMARY KEY, tenant_id bigint DEFAULT 1, automation_id bigint, event_type text, operation_key text, channel text DEFAULT 'sms',
 template_id bigint, payload jsonb, recipient text, subscriber_id bigint, invoice_id bigint, payment_id bigint,
 send_type text,schedule_type text,producer_attempt_id uuid,status text DEFAULT 'pending');
GRANT USAGE ON SCHEMA public,cba_epoch_fixture TO cba_queue_fixture_writer;
GRANT EXECUTE ON FUNCTION cba_epoch_fixture.matches_clean_seal(text,integer,text,text) TO cba_queue_fixture_writer;
GRANT SELECT,INSERT,UPDATE ON public.notification_messages TO cba_queue_fixture_writer;
GRANT SELECT ON public.powerhub_message_automations TO cba_queue_fixture_writer;
INSERT INTO public.powerhub_message_automations(id,tenant_id,event_type) VALUES(10,1,'invoice_issued'),(12,2,'invoice_issued');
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
ROLLBACK;
DO $$ BEGIN
 IF to_regclass('public.notification_messages') IS NOT NULL OR
    (SELECT mode FROM cba_epoch_fixture.seal) IS DISTINCT FROM 'prepared'
 THEN RAISE EXCEPTION 'QUEUE_FIXTURE_LEFT_SIDE_EFFECTS'; END IF;
END $$;
SELECT 'CB_A_CLEAN_EPOCH_QUEUE_PASS prepared_denied=true manual_invoice_preserved=true status_update_preserved=true legacy_insert_denied=true cross_tenant_denied=true provenance_immutable=true rollback=true sends=0';
`);
