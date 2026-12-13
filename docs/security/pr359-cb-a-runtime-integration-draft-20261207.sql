-- REVIEW CANDIDATE ONLY. Not a Supabase migration; never apply to a hosted target.
-- Based on repository schema at 30c7602e83a29b5de1002665d99f2af4aac5f63b; live catalog and writer review outstanding.
-- This file is intended to be evaluated against a disposable full-schema database.
-- No historical event backfill; cutover/drain and activation policy require approval.
BEGIN;
DO $guard$ BEGIN IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable full-schema integration draft only'; END IF; END $guard$;
-- Fail early on source-catalog gaps; do not fabricate or skip an absent writer.
DO $preflight$
BEGIN
 IF to_regprocedure('public.powerhub_create_subscriber_with_offline_number(bigint,bigint,bigint,uuid,uuid,text,text,text,text,text,text,uuid)') IS NULL THEN
   RAISE EXCEPTION 'CB_A_OFFLINE_NUMBER_WRITER_PREREQUISITE_MISSING';
 END IF;
 IF to_regprocedure('public.powerhub_change_subscriber_lifecycle(bigint,bigint,bigint,bigint,text,uuid)') IS NULL THEN
   RAISE EXCEPTION 'CB_A_LIFECYCLE_WRITER_PREREQUISITE_MISSING';
 END IF;
END $preflight$;

CREATE FUNCTION public.powerhub_subscriber_quota_contract_v2(p_tenant_id bigint)
RETURNS TABLE(eligible boolean,enabled boolean,active_count integer,effective_limit integer,limit_source text)
LANGUAGE sql SECURITY INVOKER SET search_path=public,pg_temp AS $function$
 SELECT coalesce(p.eligible,false),coalesce(p.enabled,false),
   (SELECT count(*)::integer FROM public.subscribers s WHERE s.tenant_id=p_tenant_id AND s.archived_at IS NULL),
   CASE WHEN p.effective_limit_mode='unlimited' THEN NULL
        WHEN p.effective_limit_mode='manual' THEN p.effective_limit
        ELSE public.powerhub_effective_tenant_quota(p_tenant_id,'subscribers') END,
   CASE WHEN p.effective_limit_mode='unlimited' THEN 'unlimited'
        WHEN p.effective_limit_mode='manual' THEN 'manual'
        ELSE 'catalog_and_approved_addons' END
 FROM public.powerhub_resolve_tenant_feature_policy(p_tenant_id,'subscriber_management') p;
$function$;
REVOKE ALL ON FUNCTION public.powerhub_subscriber_quota_contract_v2(bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_subscriber_quota_contract_v2(bigint) TO service_role;
CREATE FUNCTION public.powerhub_subscriber_quota_summary_v2(p_tenant_id bigint)
RETURNS TABLE(eligible boolean,enabled boolean,current_count integer,quota_limit integer,remaining integer,limit_source text,can_create boolean)
LANGUAGE sql SECURITY INVOKER SET search_path=public,pg_temp AS $function$
 SELECT q.eligible,q.enabled,q.active_count,q.effective_limit,
   CASE WHEN q.effective_limit IS NULL THEN NULL ELSE greatest(0,q.effective_limit-q.active_count) END,
   q.limit_source,
   q.eligible AND q.enabled AND (q.effective_limit IS NULL OR q.active_count<q.effective_limit)
 FROM public.powerhub_subscriber_quota_contract_v2(p_tenant_id) q;
$function$;
REVOKE ALL ON FUNCTION public.powerhub_subscriber_quota_summary_v2(bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_subscriber_quota_summary_v2(bigint) TO service_role;

-- The candidate queue must durably persist the payment identity used by
-- the server readback. Do not backfill or silently adopt historical rows.
ALTER TABLE public.notification_messages ADD COLUMN IF NOT EXISTS payment_id bigint;
-- Event identity is the first observed completion after installation. Retain the
-- journal identity if the source is deleted; deletion/retention policy remains
-- a review decision. Source identity and scope are rechecked on every read.
CREATE TABLE public.powerhub_payment_completion_events_v2(
 payment_id bigint PRIMARY KEY,
 tenant_id bigint NOT NULL,
 site_id bigint NOT NULL,
 observed_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TABLE public.powerhub_payment_completion_targets_v2(
 payment_id bigint NOT NULL REFERENCES public.powerhub_payment_completion_events_v2(payment_id),
 tenant_id bigint NOT NULL,
 site_id bigint NOT NULL,
 automation_id bigint NOT NULL,
 PRIMARY KEY(payment_id,automation_id)
);
CREATE INDEX powerhub_payment_completion_targets_v2_page_idx
 ON public.powerhub_payment_completion_targets_v2(tenant_id,site_id,automation_id,payment_id);
ALTER TABLE public.powerhub_payment_completion_events_v2 ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.powerhub_payment_completion_targets_v2 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.powerhub_payment_completion_events_v2,public.powerhub_payment_completion_targets_v2 FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT ON TABLE public.powerhub_payment_completion_events_v2,public.powerhub_payment_completion_targets_v2 TO service_role;
-- Provisional eligibility policy: snapshot enabled, nonarchived automatic or
-- scheduled payment automations at the first completion. A later-created
-- automation cannot retrospectively see the event. Re-enabling a previously
-- eligible automation can resume outstanding events, subject to current state.
-- SECURITY INVOKER intentionally preserves source-writer privilege boundaries.
-- Verify every actual writer role can capture, without introducing broader grants.
CREATE FUNCTION public.powerhub_capture_payment_completion_v2()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,pg_temp AS $function$
DECLARE inserted_id bigint;
BEGIN
 -- A refundable-deposit payout is an outgoing movement, not a payment received.
 IF NEW.status IS DISTINCT FROM 'completed' OR NEW.payment_purpose='security_deposit_refund' THEN RETURN NEW; END IF;
 IF TG_OP='UPDATE' THEN
  IF OLD.status IS NOT DISTINCT FROM 'completed' THEN RETURN NEW; END IF;
 END IF;
 INSERT INTO public.powerhub_payment_completion_events_v2(payment_id,tenant_id,site_id)
 VALUES(NEW.id,NEW.tenant_id,NEW.site_id)
 ON CONFLICT(payment_id) DO NOTHING RETURNING payment_id INTO inserted_id;
 IF inserted_id IS NOT NULL THEN
  INSERT INTO public.powerhub_payment_completion_targets_v2(payment_id,tenant_id,site_id,automation_id)
  SELECT NEW.id,NEW.tenant_id,NEW.site_id,a.id FROM public.powerhub_message_automations a
  WHERE a.tenant_id=NEW.tenant_id AND a.site_id=NEW.site_id
    AND a.enabled AND a.archived_at IS NULL AND a.event_type='payment_received'
    AND a.send_type IN ('automatic','scheduled');
 END IF;
 RETURN NEW;
END $function$;
REVOKE ALL ON FUNCTION public.powerhub_capture_payment_completion_v2() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_capture_payment_completion_v2() TO service_role;
CREATE TRIGGER powerhub_capture_payment_completion_v2
 AFTER INSERT OR UPDATE OF status ON public.payments
 FOR EACH ROW EXECUTE FUNCTION public.powerhub_capture_payment_completion_v2();

-- Each run starts at zero; a transaction becoming visible after a page cursor
-- has advanced remains discoverable in a subsequent occurrence. Preserve
-- same-occurrence already-queued rows for existing run accounting and replay.
CREATE FUNCTION public.powerhub_payment_completion_page_v2(
 p_tenant_id bigint,p_site_id bigint,p_automation_id bigint,
 p_occurrence_key text,p_after_payment_id bigint
) RETURNS TABLE(id bigint,subscriber_id bigint,invoice_id bigint,amount numeric,paid_at timestamptz)
LANGUAGE sql SECURITY INVOKER SET search_path=public,pg_temp AS $function$
 SELECT p.id,p.subscriber_id,p.invoice_id,p.amount,p.paid_at
 FROM public.powerhub_payment_completion_targets_v2 t
 JOIN public.powerhub_payment_completion_events_v2 e
   ON e.payment_id=t.payment_id AND e.tenant_id=t.tenant_id AND e.site_id=t.site_id
 JOIN public.payments p
   ON p.id=e.payment_id AND p.tenant_id=e.tenant_id AND p.site_id=e.site_id
 JOIN public.powerhub_message_automations a
   ON a.id=t.automation_id AND a.tenant_id=t.tenant_id AND a.site_id=t.site_id
 WHERE t.tenant_id=p_tenant_id AND t.site_id=p_site_id AND t.automation_id=p_automation_id
   AND a.enabled AND a.archived_at IS NULL AND a.event_type='payment_received'
   AND a.send_type IN ('automatic','scheduled') AND p.status='completed'
   AND p.payment_purpose IS DISTINCT FROM 'security_deposit_refund'
   AND p_after_payment_id>=0 AND p_occurrence_key IS NOT NULL AND btrim(p_occurrence_key)<>''
   AND p.id>p_after_payment_id
   AND NOT EXISTS(
     SELECT 1 FROM public.notification_messages m
     WHERE m.tenant_id=p_tenant_id
       AND m.operation_key=format('automation:%s:payment:%s',p_automation_id,p.id)
       AND m.subscriber_id=p.subscriber_id AND m.invoice_id IS NOT DISTINCT FROM p.invoice_id
       AND m.payment_id=p.id
       AND m.id>0 AND m.payload->>'operationKey'=m.operation_key
       AND m.payload->>'automationId'=p_automation_id::text
       AND jsonb_typeof(m.payload->'occurrenceKey')='string'
       AND m.automation_id=p_automation_id AND m.channel='sms' AND m.event_type='payment_received'
       AND m.payload->>'occurrenceKey' IS NOT NULL AND btrim(m.payload->>'occurrenceKey')<>''
       AND m.payload->>'occurrenceKey' IS DISTINCT FROM p_occurrence_key
   )
 ORDER BY p.id LIMIT 500;
$function$;
REVOKE ALL ON FUNCTION public.powerhub_payment_completion_page_v2(bigint,bigint,bigint,text,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_payment_completion_page_v2(bigint,bigint,bigint,text,bigint) TO service_role;

-- Subscriber creation retains the inclusive activation floor. Suppress only
-- fully identified prior-occurrence messages; late commits remain discoverable
-- from zero on each run. No timestamp watermark or historical backfill.
CREATE FUNCTION public.powerhub_subscriber_creation_page_v2(
 p_tenant_id bigint,p_site_id bigint,p_automation_id bigint,p_occurrence_key text,
 p_activation_floor timestamptz,p_after_subscriber_id bigint
) RETURNS TABLE(id bigint,full_name text,subscriber_no text,phone text)
LANGUAGE sql SECURITY INVOKER SET search_path=public,pg_temp AS $function$
 SELECT s.id,s.full_name::text,s.subscriber_no::text,s.phone::text
 FROM public.subscribers s
 JOIN public.powerhub_message_automations a ON a.id=p_automation_id
  AND a.tenant_id=s.tenant_id AND a.site_id=s.site_id
 WHERE s.tenant_id=p_tenant_id AND s.site_id=p_site_id AND s.archived_at IS NULL
  AND a.enabled AND a.archived_at IS NULL AND a.event_type='subscriber_created'
  AND a.send_type IN ('automatic','scheduled')
  AND a.created_at=p_activation_floor AND s.created_at>=a.created_at
  AND p_after_subscriber_id>=0 AND s.id>p_after_subscriber_id
  AND coalesce(btrim(p_occurrence_key),'')<>''
  AND (CASE WHEN jsonb_typeof(a.audience->'subscriberIds')='array'
    THEN jsonb_array_length(a.audience->'subscriberIds')=0 OR EXISTS(
      SELECT 1 FROM jsonb_array_elements_text(a.audience->'subscriberIds') AS e(x)
      WHERE x=s.id::text)
    ELSE true END)
  AND (nullif(a.audience->>'serviceStatus','') IS NULL
    OR s.service_status::text=a.audience->>'serviceStatus')
  AND NOT EXISTS(
    SELECT 1 FROM public.notification_messages m
    WHERE m.tenant_id=p_tenant_id AND m.automation_id=a.id
     AND m.operation_key=format('automation:%s:subscriber:%s',a.id,s.id)
     AND m.subscriber_id=s.id AND m.invoice_id IS NULL AND m.payment_id IS NULL
     AND m.id>0 AND m.channel='sms' AND m.event_type='subscriber_reference'
     AND m.payload->>'operationKey'=m.operation_key AND m.payload->>'automationId'=a.id::text
     AND jsonb_typeof(m.payload->'occurrenceKey')='string'
     AND coalesce(btrim(m.payload->>'occurrenceKey'),'')<>''
     AND m.payload->>'occurrenceKey' IS DISTINCT FROM p_occurrence_key)
 ORDER BY s.id LIMIT 500;
$function$;
REVOKE ALL ON FUNCTION public.powerhub_subscriber_creation_page_v2(bigint,bigint,bigint,text,timestamptz,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_subscriber_creation_page_v2(bigint,bigint,bigint,text,timestamptz,bigint) TO service_role;

-- Draft coordinated cutover: drain legacy workers before any v2 activation.
-- UUID is generated once per claim request and is not a message operation key.
ALTER TABLE public.powerhub_message_automation_runs ADD COLUMN producer_attempt_id uuid;
CREATE FUNCTION public.powerhub_claim_unified_automation_run_v2(
 p_tenant_id bigint,p_site_id bigint,p_automation_id bigint,p_occurrence_key text,p_attempt_id uuid
) RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,pg_temp AS $fn$
DECLARE v_id bigint;
BEGIN
 IF p_attempt_id IS NULL OR coalesce(btrim(p_occurrence_key),'')='' THEN RAISE EXCEPTION 'INVALID_AUTOMATION_ATTEMPT'; END IF;
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_tenant_id::text||':'||p_automation_id::text,0));
 PERFORM 1 FROM public.powerhub_message_automations a
 WHERE a.id=p_automation_id AND a.tenant_id=p_tenant_id AND a.site_id=p_site_id
 AND a.enabled AND a.archived_at IS NULL FOR SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION 'AUTOMATION_NOT_ACTIVE'; END IF;
 -- An expired legacy lease is not evidence that a legacy producer drained.
 -- Do not adopt or skip past unclassified historical processing runs.
 IF EXISTS(SELECT 1 FROM public.powerhub_message_automation_runs r
 WHERE r.tenant_id=p_tenant_id AND r.site_id=p_site_id AND r.automation_id=p_automation_id
 AND r.status='processing' AND r.producer_attempt_id IS NULL) THEN RETURN false; END IF;
 IF EXISTS(SELECT 1 FROM public.powerhub_message_automation_runs r
 WHERE r.tenant_id=p_tenant_id AND r.automation_id=p_automation_id
 AND r.occurrence_key<>p_occurrence_key AND r.status='processing' AND r.lease_until>clock_timestamp()) THEN RETURN false; END IF;
 INSERT INTO public.powerhub_message_automation_runs AS r
 (tenant_id,site_id,automation_id,occurrence_key,status,lease_until,producer_attempt_id)
 VALUES(p_tenant_id,p_site_id,p_automation_id,p_occurrence_key,'processing',clock_timestamp()+interval '15 minutes',p_attempt_id)
 ON CONFLICT(automation_id,occurrence_key) DO UPDATE SET
 producer_attempt_id=excluded.producer_attempt_id,started_at=clock_timestamp(),finished_at=NULL,
 lease_until=clock_timestamp()+interval '15 minutes',error=NULL
 WHERE r.tenant_id=p_tenant_id AND r.site_id=p_site_id AND r.status='processing'
 AND (r.lease_until IS NULL OR r.lease_until<=clock_timestamp())
 AND r.producer_attempt_id IS DISTINCT FROM p_attempt_id
 RETURNING id INTO v_id;
 RETURN v_id IS NOT NULL;
END $fn$;
CREATE FUNCTION public.powerhub_require_automation_attempt_v2(
 p_tenant_id bigint,p_site_id bigint,p_automation_id bigint,p_occurrence_key text,p_attempt_id uuid
) RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,pg_temp AS $fn$
BEGIN
 PERFORM 1 FROM public.powerhub_message_automations a WHERE a.id=p_automation_id
 AND a.tenant_id=p_tenant_id AND a.site_id=p_site_id AND a.enabled AND a.archived_at IS NULL FOR SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION 'AUTOMATION_NOT_ACTIVE'; END IF;
 PERFORM 1 FROM public.powerhub_message_automation_runs r WHERE r.tenant_id=p_tenant_id
 AND r.site_id=p_site_id AND r.automation_id=p_automation_id AND r.occurrence_key=p_occurrence_key
 AND r.producer_attempt_id=p_attempt_id AND r.status='processing' AND r.lease_until>clock_timestamp() FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'AUTOMATION_RUN_LEASE_LOST'; END IF;
END $fn$;
CREATE FUNCTION public.powerhub_touch_unified_automation_run_v2(
 p_tenant_id bigint,p_site_id bigint,p_automation_id bigint,p_occurrence_key text,p_attempt_id uuid
) RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,pg_temp AS $fn$
BEGIN
 PERFORM public.powerhub_require_automation_attempt_v2(p_tenant_id,p_site_id,p_automation_id,p_occurrence_key,p_attempt_id);
 UPDATE public.powerhub_message_automation_runs SET lease_until=clock_timestamp()+interval '15 minutes'
 WHERE tenant_id=p_tenant_id AND site_id=p_site_id AND automation_id=p_automation_id AND occurrence_key=p_occurrence_key
 AND producer_attempt_id=p_attempt_id AND status='processing' AND lease_until>clock_timestamp();
 RETURN FOUND;
END $fn$;
CREATE FUNCTION public.powerhub_finish_unified_automation_run_v2(
 p_tenant_id bigint,p_site_id bigint,p_automation_id bigint,p_occurrence_key text,p_attempt_id uuid,
 p_status text,p_requested integer,p_queued integer,p_skipped integer,p_failed integer,p_error text DEFAULT NULL
) RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,pg_temp AS $fn$
BEGIN
 IF p_status IS NULL OR p_status NOT IN ('completed','skipped','failed')
 OR coalesce(p_requested,-1)<0 OR coalesce(p_queued,-1)<0 OR coalesce(p_skipped,-1)<0 OR coalesce(p_failed,-1)<0
 THEN RAISE EXCEPTION 'INVALID_AUTOMATION_RUN_RESULT'; END IF;
 -- The historical run table requires a non-null lease. Finalize with an
 -- already expired timestamp, retaining the status/attempt/lease predicates.
 -- Finalizing a disabled automation is allowed only by its current attempt,
 -- matching the legacy failure-finalization behavior.
 UPDATE public.powerhub_message_automation_runs SET status=p_status,requested=p_requested,
 queued=p_queued,skipped=p_skipped,failed=p_failed,error=nullif(left(coalesce(p_error,''),2000),''),
 finished_at=clock_timestamp(),lease_until=statement_timestamp()
 WHERE tenant_id=p_tenant_id AND site_id=p_site_id AND automation_id=p_automation_id AND occurrence_key=p_occurrence_key
 AND producer_attempt_id=p_attempt_id AND status='processing' AND lease_until>clock_timestamp();
 IF NOT FOUND THEN RAISE EXCEPTION 'AUTOMATION_RUN_LEASE_LOST'; END IF;
END $fn$;
REVOKE ALL ON FUNCTION public.powerhub_claim_unified_automation_run_v2(bigint,bigint,bigint,text,uuid),
 public.powerhub_require_automation_attempt_v2(bigint,bigint,bigint,text,uuid),
 public.powerhub_touch_unified_automation_run_v2(bigint,bigint,bigint,text,uuid),
 public.powerhub_finish_unified_automation_run_v2(bigint,bigint,bigint,text,uuid,text,integer,integer,integer,integer,text)
 FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_claim_unified_automation_run_v2(bigint,bigint,bigint,text,uuid),
 public.powerhub_require_automation_attempt_v2(bigint,bigint,bigint,text,uuid),
 public.powerhub_touch_unified_automation_run_v2(bigint,bigint,bigint,text,uuid),
 public.powerhub_finish_unified_automation_run_v2(bigint,bigint,bigint,text,uuid,text,integer,integer,integer,integer,text)
 TO service_role;


-- All writes for a prepared page, including optional link and audit, occur
-- in one transaction under the currently owned run row. Legacy producers
-- must be drained before activating these RPCs. No provider calls here.
CREATE FUNCTION public.powerhub_queue_automation_page_v2(
 p_tenant_id bigint,p_site_id bigint,p_automation_id bigint,p_occurrence_key text,
 p_attempt_id uuid,p_actor_user_id bigint,p_rows jsonb
) RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path=public,pg_temp AS $fn$
DECLARE a public.powerhub_message_automations%ROWTYPE;
 r jsonb; m public.notification_messages%ROWTYPE; v_sub bigint; v_invoice bigint;
 v_payment bigint; v_key text; v_event text; v_hash text; v_preview text;
 v_link bigint; v_role text; v_phone text; v_payload jsonb; v_expected text;
BEGIN
 IF jsonb_typeof(p_rows) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'INVALID_AUTOMATION_PAGE'; END IF;
 IF jsonb_array_length(p_rows)>500 THEN RAISE EXCEPTION 'INVALID_AUTOMATION_PAGE'; END IF;
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(p_rows) AS e(x) GROUP BY x->>'operation_key' HAVING count(*)>1)
 THEN RAISE EXCEPTION 'DUPLICATE_AUTOMATION_OPERATION'; END IF;
 PERFORM public.powerhub_require_automation_attempt_v2(p_tenant_id,p_site_id,p_automation_id,p_occurrence_key,p_attempt_id);
 SELECT * INTO STRICT a FROM public.powerhub_message_automations WHERE id=p_automation_id AND tenant_id=p_tenant_id AND site_id=p_site_id;
 PERFORM 1 FROM public.powerhub_message_templates t WHERE t.id=a.template_id AND t.tenant_id=p_tenant_id AND t.is_active AND t.channel='sms' FOR SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION 'AUTOMATION_TEMPLATE_CHANGED'; END IF;
 SELECT platform_role INTO v_role FROM public.users WHERE id=p_actor_user_id AND account_status='active' AND platform_role IN ('platform_owner','platform_admin');
 IF NOT FOUND THEN RAISE EXCEPTION 'AUTOMATION_ACTOR_INVALID'; END IF;
 v_event:=CASE WHEN a.event_type='subscriber_created' THEN 'subscriber_reference' ELSE a.event_type END;
 IF a.send_type NOT IN ('automatic','scheduled') OR v_event NOT IN ('subscriber_reference','payment_received','invoice_overdue','service_alert')
 THEN RAISE EXCEPTION 'INVALID_AUTOMATION_EVENT'; END IF;
 -- Use subscriber before invoice in every page, including invoice-less
 -- events. A stable tie-breaker keeps same-source retries deterministic.
 -- Global ordering with other financial and inventory writers remains separate.
 FOR r IN SELECT x FROM jsonb_array_elements(p_rows) AS e(x)
 ORDER BY (x->>'subscriber_id')::bigint NULLS LAST,
          (x->>'invoice_id')::bigint NULLS LAST,x->>'operation_key' LOOP
  v_sub:=(r->>'subscriber_id')::bigint; v_invoice:=(r->>'invoice_id')::bigint;
  v_payment:=(r->>'payment_id')::bigint; v_key:=r->>'operation_key';
  v_payload:=r->'payload'; v_hash:=r->>'link_token_hash'; v_preview:=r->>'link_token_preview';
  IF a.event_type='payment_received' THEN
   IF v_payment IS NULL THEN RAISE EXCEPTION 'PAYMENT_ID_REQUIRED'; END IF;
   v_expected:=format('automation:%s:payment:%s',a.id,v_payment);
  ELSIF a.event_type='invoice_overdue' THEN
   IF v_invoice IS NULL THEN RAISE EXCEPTION 'INVOICE_ID_REQUIRED'; END IF;
   v_expected:=format('automation:%s:invoice:%s:%s',a.id,v_invoice,
    CASE WHEN a.send_type='automatic' AND a.schedule_type='none' THEN 'eligible' ELSE p_occurrence_key END);
  ELSIF a.event_type='service_alert' THEN
   v_expected:=format('automation:%s:subscriber:%s:occurrence:%s',a.id,v_sub,p_occurrence_key);
  ELSE v_expected:=format('automation:%s:subscriber:%s',a.id,v_sub); END IF;
  IF v_sub IS NULL OR (a.event_type<>'payment_received' AND v_payment IS NOT NULL)
   OR (a.event_type IN ('subscriber_created','service_alert') AND v_invoice IS NOT NULL)
   OR v_key IS DISTINCT FROM v_expected OR r->>'event_type' IS DISTINCT FROM v_event
   OR (r->>'template_id')::bigint IS DISTINCT FROM a.template_id
   OR jsonb_typeof(v_payload->'renderedText') IS DISTINCT FROM 'string'
   OR v_payload->>'operationKey' IS DISTINCT FROM v_key
   OR v_payload->>'occurrenceKey' IS DISTINCT FROM p_occurrence_key
   OR v_payload->>'automationId' IS DISTINCT FROM a.id::text
  THEN RAISE EXCEPTION 'INVALID_AUTOMATION_OPERATION'; END IF;
  SELECT * INTO m FROM public.notification_messages WHERE tenant_id=p_tenant_id AND operation_key=v_key FOR UPDATE;
  IF FOUND THEN
   IF m.subscriber_id IS DISTINCT FROM v_sub OR m.invoice_id IS DISTINCT FROM v_invoice
    OR m.payment_id IS DISTINCT FROM v_payment
    OR m.automation_id IS DISTINCT FROM a.id OR m.channel IS DISTINCT FROM 'sms' OR m.event_type IS DISTINCT FROM v_event
    OR m.payload->>'operationKey' IS DISTINCT FROM v_key
    OR m.payload->>'automationId' IS DISTINCT FROM a.id::text
    OR jsonb_typeof(m.payload->'occurrenceKey') IS DISTINCT FROM 'string'
    OR coalesce(btrim(m.payload->>'occurrenceKey'),'')=''
   THEN RAISE EXCEPTION 'AUTOMATION_OPERATION_MISMATCH'; END IF;
   CONTINUE; -- No new link, audit or payload rewrite on replay.
  END IF;
  SELECT s.phone INTO v_phone FROM public.subscribers s WHERE s.id=v_sub AND s.tenant_id=p_tenant_id AND s.site_id=p_site_id FOR SHARE;
  IF NOT FOUND OR coalesce(v_phone,'') IS DISTINCT FROM r->>'recipient' THEN RAISE EXCEPTION 'AUTOMATION_SUBSCRIBER_CHANGED'; END IF;
  IF v_invoice IS NOT NULL THEN
   PERFORM 1 FROM public.invoices i WHERE i.id=v_invoice AND i.tenant_id=p_tenant_id AND i.site_id=p_site_id AND i.subscriber_id=v_sub FOR SHARE;
   IF NOT FOUND THEN RAISE EXCEPTION 'AUTOMATION_INVOICE_SCOPE'; END IF;
  END IF;
  IF a.event_type='payment_received' THEN
   PERFORM 1 FROM public.payments p JOIN public.powerhub_payment_completion_targets_v2 t
   ON t.payment_id=p.id AND t.tenant_id=p.tenant_id AND t.site_id=p.site_id AND t.automation_id=a.id
   WHERE p.id=v_payment AND p.tenant_id=p_tenant_id AND p.site_id=p_site_id AND p.subscriber_id=v_sub
   AND p.invoice_id IS NOT DISTINCT FROM v_invoice AND p.status='completed'
   AND p.payment_purpose IS DISTINCT FROM 'security_deposit_refund' FOR SHARE OF p;
   IF NOT FOUND THEN RAISE EXCEPTION 'PAYMENT_COMPLETION_CHANGED'; END IF;
  END IF;
  v_link:=NULL;
  IF v_hash IS NOT NULL OR v_preview IS NOT NULL THEN
   IF v_invoice IS NULL OR coalesce(v_hash,'') !~ '^[0-9a-f]{64}$' OR coalesce(v_preview,'') !~ '^[A-Za-z0-9_-]{8}$'
   THEN RAISE EXCEPTION 'INVALID_SHARE_TOKEN'; END IF;
   -- Same link/audit semantics as 0040, with a provisional standard bigint lock.
   -- Global lock order and compatibility with other link creators are not approved.
   PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('powerhub:invoice-share:'||p_tenant_id::text||':'||v_invoice::text,0));
   PERFORM 1 FROM public.invoices WHERE id=v_invoice AND tenant_id=p_tenant_id AND site_id=p_site_id AND status NOT IN ('draft','cancelled');
   IF NOT FOUND THEN RAISE EXCEPTION 'INVOICE_NOT_SHAREABLE'; END IF;
   INSERT INTO public.invoice_share_links(tenant_id,invoice_id,token_hash,token_preview,expires_at)
   VALUES(p_tenant_id,v_invoice,v_hash,v_preview,NULL) RETURNING id INTO v_link;
   INSERT INTO public.audit_logs(tenant_id,site_id,user_id,actor_platform_role,entity_type,entity_id,action,metadata)
   VALUES(p_tenant_id,p_site_id,p_actor_user_id,v_role,'invoice_share_link',v_link::text,'create',jsonb_build_object('invoiceId',v_invoice));
  END IF;
  INSERT INTO public.notification_messages(tenant_id,subscriber_id,invoice_id,channel,event_type,recipient,status,
   scheduled_at,send_type,schedule_type,template_id,automation_id,operation_key,payload,payment_id)
  VALUES(p_tenant_id,v_sub,v_invoice,'sms',v_event,coalesce(v_phone,''),'pending',
   (r->>'scheduled_at')::timestamptz,a.send_type,a.schedule_type,a.template_id,a.id,v_key,v_payload,
   CASE WHEN a.event_type='payment_received' THEN v_payment ELSE NULL END);
 END LOOP;
 -- Refuse to commit a page after its lease expires, including all link effects.
 PERFORM public.powerhub_require_automation_attempt_v2(p_tenant_id,p_site_id,p_automation_id,p_occurrence_key,p_attempt_id);
END $fn$;
REVOKE ALL ON FUNCTION public.powerhub_queue_automation_page_v2(bigint,bigint,bigint,text,uuid,bigint,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_queue_automation_page_v2(bigint,bigint,bigint,text,uuid,bigint,jsonb) TO service_role;

-- Disposable catalog composition only: exact anchors inherited from the successful fixture.
-- Full real-schema identity/lock/replay checks are still required before release DDL.
DO $patch$ DECLARE sig regprocedure; d text; old text; replacement text; BEGIN
 FOREACH sig IN ARRAY ARRAY[
 'public.powerhub_create_subscriber(bigint,bigint,bigint,text,text,text,text,text,uuid,integer)'::regprocedure,
 'public.powerhub_create_subscriber_with_offline_number(bigint,bigint,bigint,uuid,uuid,text,text,text,text,text,text,uuid)'::regprocedure
 ] LOOP
  d:=pg_get_functiondef(sig);
  old:='  v_effective_limit integer;';
  IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'writer quota declaration anchor drift'; END IF;
  d:=replace(d,old,old||E'\n  v_quota_contract record;');
  old:=$body$  v_effective_limit := public.powerhub_effective_tenant_quota(p_tenant_id, 'subscribers');$body$;
  replacement:=$body$  select * into strict v_quota_contract from public.powerhub_subscriber_quota_contract_v2(p_tenant_id);
  if not coalesce(v_quota_contract.eligible,false) or not coalesce(v_quota_contract.enabled,false) then
    raise exception 'SUBSCRIBER_FEATURE_DISABLED' using errcode='P0001';
  end if;
  v_current_count := v_quota_contract.active_count;
  v_effective_limit := v_quota_contract.effective_limit;$body$;
  IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'writer quota resolver anchor drift'; END IF;
  EXECUTE replace(d,old,replacement);
 END LOOP;
 -- Opening and deposit compositions delegate to the existing leaf writers.
 d:=pg_get_functiondef('public.powerhub_create_subscriber_with_opening_reading(bigint,bigint,bigint,text,text,text,text,text,uuid,integer,numeric,timestamptz,text,text,boolean)'::regprocedure);
 old:='from public.powerhub_resolve_tenant_feature_policy(p_tenant_id, ''subscriber_management'')';
 IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'opening quota resolver anchor drift'; END IF;
 d:=replace(d,old,'from public.powerhub_subscriber_quota_contract_v2(p_tenant_id)');
 -- Run 48278899929: opening-restore failed before the competing session
 -- started. Historical opening writer counted archived rows independently
 -- despite reading the unified limit. Consume both values from one contract.
 old:=$body$  select count(*)::integer into v_current_count
  from public.subscribers where tenant_id = p_tenant_id;$body$;
 IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'opening quota count anchor drift'; END IF;
 EXECUTE replace(d,old,'  v_current_count := v_feature_policy.active_count;');

END $patch$;


-- Preserve deployed function definitions, privileges and unrelated behavior.
-- Abort on any unexpected anchor. This is a disposable-only composition,
-- not a release migration or proof of current hosted catalog equivalence.
DO $patch$ DECLARE d text; old text; replacement text; BEGIN
 d:=pg_get_functiondef('public.powerhub_change_subscriber_lifecycle(bigint,bigint,bigint,bigint,text,uuid)'::regprocedure);
 old:='v_before_archived timestamptz;';
 IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'lifecycle declaration drift'; END IF;
 d:=replace(d,old,old||' v_quota_contract record;');
 -- Reject NULL actions and operation-ID reuse with a different action.
 -- Match exact source anchors; no edits to the historical migration itself.
 old:=$body$if p_action not in ('suspend','activate','archive','restore')$body$;
 IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'lifecycle action validation anchor drift'; END IF;
 d:=replace(d,old,$body$if p_action is null or p_action not in ('suspend','activate','archive','restore')$body$);
 old:=$body$return query select (v_response->>'subscriberId')::bigint,v_response->>'action'$body$;
 IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'lifecycle replay action anchor drift'; END IF;
 d:=replace(d,old,$body$if v_response->>'action' is distinct from p_action then raise exception 'SUBSCRIBER_OPERATION_SCOPE_CONFLICT'; end if;
     $body$||old);

 -- The historical e41dd91c definition indents the operation lock three
 -- spaces, while the isolated fixture indents it four. Match exactly one
 -- of these two source forms, including the complete lock arguments.
 -- Preserve the existing per-operation lock and its branch.
 old:=$body$ if p_client_operation_id is not null then
   perform pg_advisory_xact_lock(hashtext('subscriber-lifecycle:'||p_user_id||':'||p_client_operation_id));$body$;
 IF strpos(d,old)=0 THEN
  old:=$body$ if p_client_operation_id is not null then
    perform pg_advisory_xact_lock(hashtext('subscriber-lifecycle:'$body$;
 END IF;
 IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'lifecycle lock anchor drift'; END IF;
 d:=replace(d,old,$body$ perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('powerhub:company-account-delta-tenant:'||p_tenant_id::text,0));
 perform pg_advisory_xact_lock(p_tenant_id);
$body$||old);
 old:=$body$    select count(*)::integer into v_count from public.subscribers where tenant_id=p_tenant_id and archived_at is null and id<>p_subscriber_id;
    v_limit:=public.powerhub_effective_tenant_quota(p_tenant_id,'subscribers');
    if v_count>=v_limit then raise exception 'SUBSCRIBER_QUOTA_REACHED'; end if;$body$;
 IF strpos(d,old)=0 THEN
  old:=$body$   select count(*)::integer into v_count from public.subscribers where tenant_id=p_tenant_id and archived_at is null and id<>p_subscriber_id;
   v_limit:=public.powerhub_effective_tenant_quota(p_tenant_id,'subscribers');
   if v_count>=v_limit then raise exception 'SUBSCRIBER_QUOTA_REACHED'; end if;$body$;
 END IF;
 replacement:=$body$    select * into strict v_quota_contract from public.powerhub_subscriber_quota_contract_v2(p_tenant_id);
    if not coalesce(v_quota_contract.eligible,false) or not coalesce(v_quota_contract.enabled,false) then raise exception 'SUBSCRIBER_FEATURE_DISABLED'; end if;
    v_count:=v_quota_contract.active_count;
    v_limit:=v_quota_contract.effective_limit;
    if v_limit is not null and v_count>=v_limit then raise exception 'SUBSCRIBER_QUOTA_REACHED'; end if;$body$;
 IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'lifecycle quota anchor drift'; END IF;
 EXECUTE replace(d,old,replacement);

 d:=pg_get_functiondef('public.powerhub_bulk_upsert_subscribers(bigint,bigint,bigint,jsonb,boolean,integer,text,text)'::regprocedure);
 old:=$body$  perform pg_advisory_xact_lock(hashtextextended('subscriber-bulk-operation:'$body$;
 IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'bulk operation lock anchor drift'; END IF;
 d:=replace(d,old,$body$  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('powerhub:company-account-delta-tenant:'||p_tenant_id::text,0));
  perform pg_advisory_xact_lock(p_tenant_id);
$body$||old);
 old:='from public.powerhub_resolve_tenant_feature_policy(p_tenant_id, ''subscriber_management'')';
 IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'bulk quota resolver anchor drift'; END IF;
 d:=replace(d,old,'from public.powerhub_subscriber_quota_contract_v2(p_tenant_id)');
 -- Keep the existing archived identity matching/rejection semantics. The
 -- count anchor must be verified against the actual full schema.
 old:='select count(*)::int into cnt from public.subscribers where tenant_id=p_tenant_id and archived_at is null;';
 -- 62c8f788 historical bulk definition counts every tenant row. The
 -- same canonical quota contract must replace that count as well.
 IF strpos(d,old)=0 THEN
  old:='select count(*)::int into cnt from public.subscribers where tenant_id=p_tenant_id;';
 END IF;
 IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'bulk nonarchived count anchor drift'; END IF;
 EXECUTE replace(d,old,'cnt:=v_feature_policy.active_count;');
END $patch$;


-- Actual writer run 48157089465: PostgreSQL has no (bigint,bigint)
-- advisory-lock overload. Preserve the exact pinned historical trigger
-- body, tenant-wide serialization, duplicate policy, owner and privileges.
-- This is a local candidate correction, not global lock-order acceptance.
DO $phone_guard$
DECLARE fn regprocedure:=to_regprocedure('public.powerhub_guard_subscriber_phone_unique()');
 old_body text:=$phone_source$
begin
  perform pg_advisory_xact_lock(new.tenant_id, hashtext('powerhub-subscriber-phone')::bigint);

  if exists (
    select 1
    from public.subscribers s
    where s.tenant_id = new.tenant_id
      and s.phone = new.phone
      and s.id <> coalesce(new.id, 0)
  ) then
    raise exception 'DUPLICATE_SUBSCRIBER_PHONE' using errcode = 'P0001';
  end if;

  return new;
end;
$phone_source$;
 new_body text; definition text; before_meta jsonb; after_meta jsonb;
 before_trigger jsonb; after_trigger jsonb;
BEGIN
 IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_PHONE_GUARD_MISSING'; END IF;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT before_meta FROM pg_proc p
 WHERE p.oid=fn AND p.prosrc=old_body AND NOT p.prosecdef
 AND pg_get_userbyid(p.proowner)='postgres'
 AND p.proconfig=ARRAY['search_path=public, pg_temp'];
 SELECT to_jsonb(t) INTO STRICT before_trigger FROM pg_trigger t
 WHERE t.tgrelid='public.subscribers'::regclass
 AND t.tgname='powerhub_guard_subscriber_phone_unique' AND t.tgfoid=fn
 AND t.tgtype=23 AND t.tgenabled='O' AND NOT t.tgisinternal;
 IF NOT has_function_privilege('service_role',fn,'EXECUTE')
 OR has_function_privilege('anon',fn,'EXECUTE')
 OR has_function_privilege('authenticated',fn,'EXECUTE')
 OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
 WHERE p.oid=fn AND a.grantee=0 AND a.privilege_type='EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_PHONE_GUARD_ACL_MISMATCH'; END IF;
 new_body:=replace(old_body,$lock$pg_advisory_xact_lock(new.tenant_id, hashtext('powerhub-subscriber-phone')::bigint)$lock$,$lock$pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('powerhub-subscriber-phone:'||new.tenant_id::text,0))$lock$);
 definition:=pg_get_functiondef(fn);
 IF (length(definition)-length(replace(definition,old_body,'')))/length(old_body)<>1
 THEN RAISE EXCEPTION 'CB_A_PHONE_GUARD_BODY_ANCHOR_DRIFT'; END IF;
 EXECUTE replace(definition,old_body,new_body);
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_meta FROM pg_proc p WHERE p.oid=fn AND p.prosrc=new_body;
 SELECT to_jsonb(t) INTO STRICT after_trigger FROM pg_trigger t
 WHERE t.tgrelid='public.subscribers'::regclass AND t.tgname='powerhub_guard_subscriber_phone_unique';
 IF after_meta IS DISTINCT FROM before_meta OR after_trigger IS DISTINCT FROM before_trigger
 THEN RAISE EXCEPTION 'CB_A_PHONE_GUARD_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_PHONE_GUARD_LOCK_CANDIDATE_PASS; owner ACL and trigger unchanged';
END $phone_guard$;

COMMIT;
