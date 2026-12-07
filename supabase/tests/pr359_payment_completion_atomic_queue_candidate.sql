\set ON_ERROR_STOP on
-- Run only after unified_invoice_issued_automation.sql in its disposable DB.
-- Candidate functions and tables are rolled back. No provider, production DDL,
-- historical backfill, or actual scheduler wiring.
BEGIN;
DO $guard$ BEGIN
 IF current_database()<>'invoice_issued_automation_test'
 OR NOT EXISTS(SELECT 1 FROM public.invoices WHERE id=502 AND tenant_id=10 AND site_id=20 AND subscriber_id=101)
 THEN RAISE EXCEPTION 'disposable invoice automation fixture required'; END IF;
END $guard$;

-- Candidate completion journal captures the first completion durably in the
-- same transaction as its source row. Existing completed rows are not backfilled.
-- This is a minimal payment fixture, not a verified live payment schema.
CREATE TEMP TABLE candidate_payments(
 id bigint PRIMARY KEY,tenant_id bigint NOT NULL,site_id bigint NOT NULL,subscriber_id bigint NOT NULL,
 invoice_id bigint,created_at timestamptz NOT NULL,paid_at timestamptz NOT NULL,
 status text NOT NULL CHECK(status IN('pending','completed','cancelled','refunded'))
);
INSERT INTO candidate_payments VALUES(1,10,20,101,502,'2026-01-01','2026-01-01','completed'),
 (2,10,20,101,502,'2026-01-01','2026-01-01','pending');
CREATE TEMP TABLE candidate_completions(
 payment_id bigint PRIMARY KEY REFERENCES candidate_payments(id),tenant_id bigint NOT NULL,site_id bigint NOT NULL,
 observed_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE FUNCTION pg_temp.capture_completion() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
 IF NEW.status='completed' THEN
  IF TG_OP='INSERT' THEN
   INSERT INTO pg_temp.candidate_completions(payment_id,tenant_id,site_id) VALUES(NEW.id,NEW.tenant_id,NEW.site_id) ON CONFLICT DO NOTHING;
  ELSIF OLD.status IS DISTINCT FROM 'completed' THEN
   INSERT INTO pg_temp.candidate_completions(payment_id,tenant_id,site_id) VALUES(NEW.id,NEW.tenant_id,NEW.site_id) ON CONFLICT DO NOTHING;
  END IF;
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER candidate_capture AFTER INSERT OR UPDATE OF status ON candidate_payments
 FOR EACH ROW EXECUTE FUNCTION pg_temp.capture_completion();

-- Candidate run identity is independent of the durable operation identity.
-- Lock the real automation fixture row for claim, then lock the candidate run
-- for touch/queue/finish. No live RPC replacement or permission expansion.
CREATE TEMP TABLE candidate_runs(
 tenant_id bigint NOT NULL,site_id bigint NOT NULL,automation_id bigint NOT NULL,occurrence text NOT NULL,
 attempt bigint NOT NULL CHECK(attempt>0),lease_until timestamptz NOT NULL,
 status text NOT NULL CHECK(status IN('processing','completed')),
 PRIMARY KEY(tenant_id,site_id,automation_id,occurrence)
);
CREATE FUNCTION pg_temp.claim_attempt(t bigint,s bigint,a bigint,o text)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN
 PERFORM 1 FROM public.powerhub_message_automations x WHERE x.tenant_id=t AND x.site_id=s AND x.id=a
 AND x.enabled AND x.archived_at IS NULL AND x.event_type='payment_received' FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF EXISTS(SELECT 1 FROM pg_temp.candidate_runs r WHERE r.tenant_id=t AND r.site_id=s AND r.automation_id=a
 AND r.occurrence<>o AND r.status='processing' AND r.lease_until>clock_timestamp()) THEN RETURN NULL; END IF;
 INSERT INTO pg_temp.candidate_runs AS r VALUES(t,s,a,o,1,clock_timestamp()+interval '15 minutes','processing')
 ON CONFLICT(tenant_id,site_id,automation_id,occurrence) DO UPDATE SET attempt=r.attempt+1,lease_until=clock_timestamp()+interval '15 minutes'
 WHERE r.status='processing' AND r.lease_until<=clock_timestamp()
 RETURNING attempt INTO n;
 RETURN n;
END $$;
CREATE FUNCTION pg_temp.require_attempt(t bigint,s bigint,a bigint,o text,n bigint)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 PERFORM 1 FROM public.powerhub_message_automations x WHERE x.tenant_id=t AND x.site_id=s AND x.id=a
 AND x.enabled AND x.archived_at IS NULL AND x.event_type='payment_received' FOR SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION 'CANDIDATE_AUTOMATION_INACTIVE'; END IF;
 PERFORM 1 FROM pg_temp.candidate_runs r WHERE r.tenant_id=t AND r.site_id=s AND r.automation_id=a AND r.occurrence=o
 AND r.attempt=n AND r.status='processing' AND r.lease_until>clock_timestamp() FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'CANDIDATE_ATTEMPT_LOST'; END IF;
END $$;
CREATE FUNCTION pg_temp.touch_attempt(t bigint,s bigint,a bigint,o text,n bigint)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 PERFORM pg_temp.require_attempt(t,s,a,o,n);
 UPDATE pg_temp.candidate_runs r SET lease_until=clock_timestamp()+interval '15 minutes'
 WHERE r.tenant_id=t AND r.site_id=s AND r.automation_id=a AND r.occurrence=o AND r.attempt=n;
END $$;
CREATE FUNCTION pg_temp.finish_attempt(t bigint,s bigint,a bigint,o text,n bigint)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 PERFORM pg_temp.require_attempt(t,s,a,o,n);
 UPDATE pg_temp.candidate_runs r SET status='completed'
 WHERE r.tenant_id=t AND r.site_id=s AND r.automation_id=a AND r.occurrence=o AND r.attempt=n;
END $$;

-- Reuse the repository's actual link/audit RPC on fixture relations instead of
-- the previous invoice fixture's constant-return stub.
CREATE TABLE public.invoice_share_links(
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,tenant_id bigint NOT NULL,invoice_id bigint NOT NULL,
 token_hash text NOT NULL UNIQUE,token_preview text NOT NULL,expires_at timestamptz,
 revoked_at timestamptz,view_count integer NOT NULL DEFAULT 0,last_viewed_at timestamptz
);
CREATE TABLE public.audit_logs(
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,tenant_id bigint,site_id bigint,user_id bigint,
 actor_platform_role text,entity_type text,entity_id text,action text,metadata jsonb
);
DROP FUNCTION public.powerhub_create_invoice_share_link(bigint,bigint,bigint,bigint,text,text,timestamptz);
\ir ../migrations/0040_powerhub_invoice_share_links.sql

-- The historical RPC uses two bigint arguments to pg_advisory_xact_lock.
-- Characterize that incompatibility and change only the disposable definition.
-- The selected candidate key is not approved global lock-order evidence.
DO $lock_candidate$
DECLARE d text; needle text:='perform pg_advisory_xact_lock(p_tenant_id,p_invoice_id);';
BEGIN
 IF current_database()<>'invoice_issued_automation_test' THEN
  RAISE EXCEPTION 'disposable invoice automation fixture required';
 END IF;
 IF to_regprocedure('pg_catalog.pg_advisory_xact_lock(bigint,bigint)') IS NOT NULL THEN
  RAISE EXCEPTION 'unexpected advisory lock overload';
 END IF;
 BEGIN
  PERFORM share_link_id FROM public.powerhub_create_invoice_share_link(10,20,1,502,repeat('c',64),'fixture',NULL);
  RAISE EXCEPTION 'historical lock signature mismatch was not reproduced';
 EXCEPTION WHEN undefined_function THEN
  IF SQLERRM NOT LIKE '%pg_advisory_xact_lock(bigint, bigint)%' THEN RAISE; END IF;
 END;
 d:=pg_get_functiondef('public.powerhub_create_invoice_share_link(bigint,bigint,bigint,bigint,text,text,timestamptz)'::regprocedure);
 IF (length(d)-length(replace(d,needle,'')))/length(needle)<>1 THEN RAISE EXCEPTION 'share link lock anchor drift'; END IF;
 EXECUTE replace(d,needle,$replacement$perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('powerhub:invoice-share:'||p_tenant_id::text||':'||p_invoice_id::text,0));$replacement$);
 IF EXISTS(SELECT 1 FROM public.invoice_share_links) OR EXISTS(SELECT 1 FROM public.audit_logs) THEN
  RAISE EXCEPTION 'failed historical link call left side effects';
 END IF;
 RAISE NOTICE 'PR359_SHARE_LINK_LOCK_SIGNATURE_CANDIDATE_PASS';
END $lock_candidate$;
ALTER TABLE public.notification_messages ADD CONSTRAINT candidate_queue_failure CHECK(recipient IS DISTINCT FROM 'fixture-failure');

-- Do not use MAX(event_id) or created_at as an acknowledged watermark.
-- Durable unqueued events remain discoverable even if an earlier transaction
-- becomes visible later. Cancellation/refund rows are not fresh send candidates.
CREATE FUNCTION pg_temp.pending_completions(t bigint,s bigint,a bigint)
RETURNS TABLE(payment_id bigint) LANGUAGE sql AS $$
 SELECT e.payment_id FROM pg_temp.candidate_completions e
 JOIN pg_temp.candidate_payments p ON p.id=e.payment_id AND p.tenant_id=e.tenant_id AND p.site_id=e.site_id
 WHERE e.tenant_id=t AND e.site_id=s AND p.status='completed'
 AND NOT EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.tenant_id=t
 AND m.operation_key=format('automation:%s:payment:%s',a,e.payment_id))
 ORDER BY e.payment_id
$$;

-- Candidate atomic composition using the real queue table and link RPC.
-- No raw token or production renderer; payload is fixture metadata only.
CREATE FUNCTION pg_temp.queue_completion(t bigint,s bigint,a bigint,o text,n bigint,pid bigint,
 recipient_value text,hash_value text)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE payment record; m record; key_value text; link_id bigint; message_id bigint; template_value bigint;
BEGIN
 PERFORM pg_temp.require_attempt(t,s,a,o,n);
 SELECT p.* INTO STRICT payment FROM pg_temp.candidate_payments p
 JOIN pg_temp.candidate_completions e ON e.payment_id=p.id AND e.tenant_id=p.tenant_id AND e.site_id=p.site_id
 WHERE p.id=pid AND p.tenant_id=t AND p.site_id=s FOR SHARE OF p;
 PERFORM 1 FROM public.subscribers x WHERE x.id=payment.subscriber_id AND x.tenant_id=t AND x.site_id=s;
 IF NOT FOUND THEN RAISE EXCEPTION 'CANDIDATE_SUBSCRIBER_SCOPE'; END IF;
 SELECT x.template_id INTO STRICT template_value FROM public.powerhub_message_automations x
 WHERE x.id=a AND x.tenant_id=t AND x.site_id=s;
 key_value:=format('automation:%s:payment:%s',a,pid);
 SELECT * INTO m FROM public.notification_messages x WHERE x.tenant_id=t AND x.operation_key=key_value FOR UPDATE;
 IF FOUND THEN
  IF m.subscriber_id IS DISTINCT FROM payment.subscriber_id OR m.invoice_id IS DISTINCT FROM payment.invoice_id
  OR m.automation_id IS DISTINCT FROM a OR m.event_type IS DISTINCT FROM 'payment_received'
  THEN RAISE EXCEPTION 'CANDIDATE_OPERATION_MISMATCH'; END IF;
  RETURN m.id;
 END IF;
 IF payment.status<>'completed' THEN RAISE EXCEPTION 'CANDIDATE_PAYMENT_NOT_COMPLETED'; END IF;
 IF payment.invoice_id IS NOT NULL THEN
  PERFORM 1 FROM public.invoices x WHERE x.id=payment.invoice_id AND x.tenant_id=t AND x.site_id=s AND x.subscriber_id=payment.subscriber_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'CANDIDATE_INVOICE_SCOPE'; END IF;
  SELECT share_link_id INTO STRICT link_id FROM public.powerhub_create_invoice_share_link(t,s,1,payment.invoice_id,hash_value,'fixture',NULL);
 END IF;
 INSERT INTO public.notification_messages(tenant_id,invoice_id,subscriber_id,channel,event_type,recipient,status,scheduled_at,
 send_type,schedule_type,template_id,automation_id,payload,operation_key)
 VALUES(t,payment.invoice_id,payment.subscriber_id,'sms','payment_received',recipient_value,'pending',clock_timestamp(),
 'automatic','none',template_value,a,jsonb_build_object('fixturePaymentId',pid,'fixtureLinkId',link_id),key_value)
 RETURNING id INTO message_id;
 RETURN message_id;
END $$;

DO $verify$
DECLARE a bigint; tpl bigint; n1 bigint; n2 bigint; mid bigint; before_links bigint; before_audit bigint;
BEGIN
 SELECT id INTO STRICT tpl FROM public.powerhub_message_templates WHERE tenant_id=10 AND event_type='invoice_issued' LIMIT 1;
 INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type)
 VALUES(10,20,tpl,'PR359 completion candidate','payment_received','automatic') RETURNING id INTO a;
 IF EXISTS(SELECT 1 FROM pg_temp.pending_completions(10,20,a)) THEN RAISE EXCEPTION 'historical dispatch candidate'; END IF;
 UPDATE pg_temp.candidate_payments SET status='completed' WHERE id=2;
 UPDATE pg_temp.candidate_payments SET status='completed' WHERE id=2;
 INSERT INTO pg_temp.candidate_payments VALUES(3,10,20,101,502,now(),now(),'completed'),
 (4,10,20,101,NULL,now(),now(),'completed'),(5,10,20,101,502,now(),now(),'completed');
 UPDATE pg_temp.candidate_payments SET status='refunded' WHERE id=5;
 IF (SELECT array_agg(payment_id ORDER BY payment_id) FROM pg_temp.pending_completions(10,20,a)) IS DISTINCT FROM ARRAY[2,3,4]::bigint[]
 OR (SELECT count(*) FROM pg_temp.candidate_completions WHERE payment_id=2)<>1
 THEN RAISE EXCEPTION 'completion capture or refund exclusion mismatch'; END IF;
 RAISE NOTICE 'PR359_PAYMENT_COMPLETION_JOURNAL_CANDIDATE_PASS';
 n1:=pg_temp.claim_attempt(10,20,a,'occ');
 IF n1 IS DISTINCT FROM 1 OR pg_temp.claim_attempt(10,20,a,'occ') IS NOT NULL
 OR pg_temp.claim_attempt(10,20,a,'other') IS NOT NULL THEN RAISE EXCEPTION 'claim exclusivity mismatch'; END IF;
 PERFORM pg_temp.touch_attempt(10,20,a,'occ',n1);
 -- Simulated lease expiry in this isolated fixture, not a production call.
 UPDATE pg_temp.candidate_runs SET lease_until=clock_timestamp()-interval '1 second' WHERE automation_id=a;
 n2:=pg_temp.claim_attempt(10,20,a,'occ');
 IF n2 IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'attempt generation mismatch'; END IF;
 BEGIN PERFORM pg_temp.touch_attempt(10,20,a,'occ',n1); RAISE EXCEPTION 'stale touch accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'CANDIDATE_ATTEMPT_LOST' THEN RAISE; END IF; END;
 BEGIN PERFORM pg_temp.queue_completion(10,20,a,'occ',n1,2,'fixture',repeat('a',64)); RAISE EXCEPTION 'stale queue accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'CANDIDATE_ATTEMPT_LOST' THEN RAISE; END IF; END;
 BEGIN PERFORM pg_temp.finish_attempt(10,20,a,'occ',n1); RAISE EXCEPTION 'stale finish accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'CANDIDATE_ATTEMPT_LOST' THEN RAISE; END IF; END;
 SELECT count(*) INTO before_links FROM public.invoice_share_links;
 SELECT count(*) INTO before_audit FROM public.audit_logs;
 BEGIN PERFORM pg_temp.queue_completion(10,20,a,'occ',n2,2,'fixture-failure',repeat('a',64)); RAISE EXCEPTION 'queue failure not exercised';
 EXCEPTION WHEN check_violation THEN NULL; END;
 IF (SELECT count(*) FROM public.invoice_share_links)<>before_links OR (SELECT count(*) FROM public.audit_logs)<>before_audit
 THEN RAISE EXCEPTION 'queue failure left persistent side effects'; END IF;
 mid:=pg_temp.queue_completion(10,20,a,'occ',n2,2,'fixture',repeat('a',64));
 IF pg_temp.queue_completion(10,20,a,'occ',n2,2,'different fixture',repeat('b',64)) IS DISTINCT FROM mid
 OR (SELECT count(*) FROM public.invoice_share_links)<>before_links+1
 OR (SELECT count(*) FROM public.audit_logs)<>before_audit+1
 THEN RAISE EXCEPTION 'replay changed durable effects'; END IF;
 IF (SELECT recipient FROM public.notification_messages WHERE id=mid) IS DISTINCT FROM 'fixture'
 THEN RAISE EXCEPTION 'historical message overwritten'; END IF;
 PERFORM pg_temp.queue_completion(10,20,a,'occ',n2,4,'fixture',NULL);
 IF (SELECT count(*) FROM public.invoice_share_links)<>before_links+1
 OR (SELECT array_agg(payment_id ORDER BY payment_id) FROM pg_temp.pending_completions(10,20,a)) IS DISTINCT FROM ARRAY[3]::bigint[]
 THEN RAISE EXCEPTION 'unallocated payment or pending selection mismatch'; END IF;
 PERFORM pg_temp.finish_attempt(10,20,a,'occ',n2);
 IF pg_temp.claim_attempt(10,20,a,'occ') IS NOT NULL THEN RAISE EXCEPTION 'completed run reclaimed'; END IF;
 RAISE NOTICE 'PR359_PAYMENT_ATOMIC_LINK_QUEUE_CANDIDATE_PASS';
 RAISE NOTICE 'PR359_PRODUCER_ATTEMPT_FENCING_CANDIDATE_PASS';
END $verify$;
ROLLBACK;
\echo PR359_PAYMENT_COMPLETION_ATOMIC_QUEUE_FIXTURE_ROLLED_BACK
\echo PR359_PAYMENT_RUNTIME_INTEGRATION_APPROVED=FALSE
