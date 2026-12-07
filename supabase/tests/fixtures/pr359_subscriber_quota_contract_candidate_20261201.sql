-- Disposable-only candidate. Manual and unlimited override catalog capacity;
-- inherit uses catalog plus active approved subscriber add-ons. Eligibility
-- remains a separate gate. No release migration is implied by this fixture.
DO $guard$ BEGIN IF current_database()<>'maintenance_phase_c_test' THEN RAISE EXCEPTION 'disposable subscriber quota candidate only'; END IF; END $guard$;
CREATE OR REPLACE FUNCTION public.pr359_subscriber_quota_contract_candidate(p_tenant_id bigint)
RETURNS TABLE (eligible boolean, enabled boolean, active_count integer, effective_limit integer, limit_source text)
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
REVOKE ALL ON FUNCTION public.pr359_subscriber_quota_contract_candidate(bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.pr359_subscriber_quota_contract_candidate(bigint) TO service_role;

-- Test the actual catalog resolver at precise entitlement boundaries before
-- the caller's existing inherit/manual/unlimited candidate tests. All synthetic
-- rows are removed by an inner subtransaction, including on assertion failure.
DO $verify$ DECLARE
  at_time timestamptz := now();
  baseline integer;
  foreign_baseline integer;
  c_before record;
  c_after record;
BEGIN
  baseline := public.powerhub_effective_tenant_quota(10,'subscribers',at_time);
  foreign_baseline := public.powerhub_effective_tenant_quota(20,'subscribers',at_time);
  SELECT * INTO STRICT c_before FROM public.pr359_subscriber_quota_contract_candidate(10);
  IF baseline IS NULL OR foreign_baseline IS NULL OR c_before.effective_limit IS DISTINCT FROM baseline
    OR c_before.limit_source IS DISTINCT FROM 'catalog_and_approved_addons'
  THEN RAISE EXCEPTION 'unexpected entitlement fixture baseline'; END IF;
  BEGIN
    INSERT INTO public.tenant_addon_requests(id,tenant_id,addon_code,quantity,status,starts_at,ends_at)
    VALUES
      (390084,10,'subscribers50',2,'approved',at_time,at_time+interval '1 day'),
      (390085,10,'subscribers50',1,'approved',at_time-interval '1 day',at_time),
      (390086,10,'subscribers50',1,'approved',at_time+interval '1 day',at_time+interval '2 days'),
      (390087,10,'subscribers50',1,'rejected',at_time-interval '1 day',at_time+interval '1 day'),
      (390088,20,'subscribers50',1,'approved',at_time-interval '1 day',at_time+interval '1 day'),
      (390089,10,'branch',1,'approved',at_time-interval '1 day',at_time+interval '1 day');
    IF public.powerhub_effective_tenant_quota(10,'subscribers',at_time) IS DISTINCT FROM baseline+100
      OR public.powerhub_effective_tenant_quota(20,'subscribers',at_time) IS DISTINCT FROM foreign_baseline+50
    THEN RAISE EXCEPTION 'entitlement time/resource/tenant scope mismatch'; END IF;
    SELECT * INTO STRICT c_after FROM public.pr359_subscriber_quota_contract_candidate(10);
    IF c_after.effective_limit IS DISTINCT FROM baseline+100
      OR c_after.active_count IS DISTINCT FROM c_before.active_count
      OR c_after.eligible IS DISTINCT FROM c_before.eligible
      OR c_after.enabled IS DISTINCT FROM c_before.enabled
    THEN RAISE EXCEPTION 'candidate did not preserve quota count and eligibility'; END IF;
    UPDATE public.tenant_addon_requests SET ends_at=at_time WHERE id=390084;
    SELECT * INTO STRICT c_after FROM public.pr359_subscriber_quota_contract_candidate(10);
    IF c_after.effective_limit IS DISTINCT FROM baseline
    THEN RAISE EXCEPTION 'expired entitlement still contributes capacity'; END IF;
    UPDATE public.tenant_addon_requests SET starts_at=at_time,ends_at=at_time+interval '1 day' WHERE id=390086;
    SELECT * INTO STRICT c_after FROM public.pr359_subscriber_quota_contract_candidate(10);
    IF c_after.effective_limit IS DISTINCT FROM baseline+50
    THEN RAISE EXCEPTION 'entitlement not effective at inclusive start'; END IF;
    RAISE EXCEPTION 'PR359_RESTORE_ENTITLEMENT_BOUNDARY_FIXTURE' USING ERRCODE='P3591';
  EXCEPTION WHEN SQLSTATE 'P3591' THEN
    IF SQLERRM <> 'PR359_RESTORE_ENTITLEMENT_BOUNDARY_FIXTURE' THEN RAISE; END IF;
  END;
  SELECT * INTO STRICT c_after FROM public.pr359_subscriber_quota_contract_candidate(10);
  IF row_to_json(c_after)::jsonb IS DISTINCT FROM row_to_json(c_before)::jsonb
    OR public.powerhub_effective_tenant_quota(20,'subscribers',at_time) IS DISTINCT FROM foreign_baseline
    OR EXISTS(SELECT 1 FROM public.tenant_addon_requests WHERE id BETWEEN 390084 AND 390089)
  THEN RAISE EXCEPTION 'entitlement boundary fixture did not restore state'; END IF;
  RAISE NOTICE 'PR359_SUBSCRIBER_QUOTA_ENTITLEMENT_BOUNDARY_CANDIDATE_PASS';
END $verify$;


-- Delegated product contract: suspended still consumes capacity; archived
-- does not. This exercises the candidate's count only, not lifecycle RPC
-- authorization, mutation replay, or concurrent restore behavior.
DO $verify$ DECLARE
  subscriber_id bigint;
  original_row jsonb;
  original_contract record;
  observed record;
BEGIN
  SELECT s.id,to_jsonb(s) INTO STRICT subscriber_id,original_row
  FROM public.subscribers s
  WHERE s.tenant_id=10 AND s.archived_at IS NULL AND s.service_status='active'
  ORDER BY s.id LIMIT 1;
  SELECT * INTO STRICT original_contract FROM public.pr359_subscriber_quota_contract_candidate(10);
  IF original_contract.active_count < 1 THEN RAISE EXCEPTION 'invalid lifecycle fixture baseline'; END IF;
  BEGIN
    UPDATE public.subscribers SET service_status='suspended' WHERE id=subscriber_id AND tenant_id=10;
    SELECT * INTO STRICT observed FROM public.pr359_subscriber_quota_contract_candidate(10);
    IF observed.active_count IS DISTINCT FROM original_contract.active_count
      OR observed.effective_limit IS DISTINCT FROM original_contract.effective_limit
    THEN RAISE EXCEPTION 'suspended subscriber must consume quota'; END IF;
    UPDATE public.subscribers SET archived_at=now() WHERE id=subscriber_id AND tenant_id=10;
    SELECT * INTO STRICT observed FROM public.pr359_subscriber_quota_contract_candidate(10);
    IF observed.active_count IS DISTINCT FROM original_contract.active_count-1
      OR observed.effective_limit IS DISTINCT FROM original_contract.effective_limit
    THEN RAISE EXCEPTION 'archived subscriber must not consume quota'; END IF;
    UPDATE public.subscribers SET archived_at=NULL,service_status='active' WHERE id=subscriber_id AND tenant_id=10;
    SELECT * INTO STRICT observed FROM public.pr359_subscriber_quota_contract_candidate(10);
    IF row_to_json(observed)::jsonb IS DISTINCT FROM row_to_json(original_contract)::jsonb
    THEN RAISE EXCEPTION 'restored subscriber must consume quota again'; END IF;
    RAISE EXCEPTION 'PR359_RESTORE_QUOTA_LIFECYCLE_FIXTURE' USING ERRCODE='P3591';
  EXCEPTION WHEN SQLSTATE 'P3591' THEN
    IF SQLERRM <> 'PR359_RESTORE_QUOTA_LIFECYCLE_FIXTURE' THEN RAISE; END IF;
  END;
  IF (SELECT to_jsonb(s) FROM public.subscribers s WHERE s.id=subscriber_id AND s.tenant_id=10)
    IS DISTINCT FROM original_row THEN RAISE EXCEPTION 'lifecycle fixture did not restore source row'; END IF;
  SELECT * INTO STRICT observed FROM public.pr359_subscriber_quota_contract_candidate(10);
  IF row_to_json(observed)::jsonb IS DISTINCT FROM row_to_json(original_contract)::jsonb
  THEN RAISE EXCEPTION 'lifecycle fixture did not restore quota contract'; END IF;
  RAISE NOTICE 'PR359_SUBSCRIBER_QUOTA_LIFECYCLE_COUNT_CANDIDATE_PASS';
END $verify$;

-- Read-side candidate for the very same resolver consumed by the disposable
-- leaf writers. Nullable limit/remaining are deliberate, never numeric sentinels.
CREATE OR REPLACE FUNCTION public.pr359_subscriber_quota_summary_candidate(p_tenant_id bigint)
RETURNS TABLE (eligible boolean,enabled boolean,current_count integer,quota_limit integer,remaining integer,limit_source text,can_create boolean)
LANGUAGE sql SECURITY INVOKER SET search_path=public,pg_temp AS $function$
 SELECT q.eligible,q.enabled,q.active_count,q.effective_limit,
   CASE WHEN q.effective_limit IS NULL THEN NULL ELSE greatest(0,q.effective_limit-q.active_count) END,
   q.limit_source,
   q.eligible AND q.enabled AND (q.effective_limit IS NULL OR q.active_count<q.effective_limit)
 FROM public.pr359_subscriber_quota_contract_candidate(p_tenant_id) q;
$function$;
REVOKE ALL ON FUNCTION public.pr359_subscriber_quota_summary_candidate(bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.pr359_subscriber_quota_summary_candidate(bigint) TO service_role;
