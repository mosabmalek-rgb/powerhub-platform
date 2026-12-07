-- REVIEW CANDIDATE ONLY. Not a Supabase migration; never apply to a hosted target.
-- Based on repository schema at 30c7602e83a29b5de1002665d99f2af4aac5f63b; live catalog and writer review outstanding.
-- This file is intended to be evaluated against a disposable full-schema database.
-- No historical event backfill; cutover/drain and activation policy require approval.
BEGIN;
DO $guard$ BEGIN IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable full-schema integration draft only'; END IF; END $guard$;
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
 IF NEW.status IS DISTINCT FROM 'completed' THEN RETURN NEW; END IF;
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
   AND p_after_payment_id>=0 AND p_occurrence_key IS NOT NULL AND btrim(p_occurrence_key)<>''
   AND p.id>p_after_payment_id
   AND NOT EXISTS(
     SELECT 1 FROM public.notification_messages m
     WHERE m.tenant_id=p_tenant_id
       AND m.operation_key=format('automation:%s:payment:%s',p_automation_id,p.id)
       AND m.subscriber_id=p.subscriber_id
       AND m.automation_id=p_automation_id AND m.channel='sms' AND m.event_type='payment_received'
       AND m.payload->>'occurrenceKey' IS NOT NULL AND btrim(m.payload->>'occurrenceKey')<>''
       AND m.payload->>'occurrenceKey' IS DISTINCT FROM p_occurrence_key
   )
 ORDER BY p.id LIMIT 500;
$function$;
REVOKE ALL ON FUNCTION public.powerhub_payment_completion_page_v2(bigint,bigint,bigint,text,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_payment_completion_page_v2(bigint,bigint,bigint,text,bigint) TO service_role;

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
 -- Finalizing a disabled automation is allowed only by its current attempt,
 -- matching the legacy failure-finalization behavior.
 UPDATE public.powerhub_message_automation_runs SET status=p_status,requested=p_requested,
 queued=p_queued,skipped=p_skipped,failed=p_failed,error=nullif(left(coalesce(p_error,''),2000),''),
 finished_at=clock_timestamp(),lease_until=NULL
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

COMMIT;
