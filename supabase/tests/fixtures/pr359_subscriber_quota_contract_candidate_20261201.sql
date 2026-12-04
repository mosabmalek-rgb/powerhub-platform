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
