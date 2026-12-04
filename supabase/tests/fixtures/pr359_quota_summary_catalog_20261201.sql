-- Test-only actual Staging catalog capture; not a migration.
DO $guard$ BEGIN IF current_database()<>'maintenance_phase_c_test' THEN RAISE EXCEPTION 'disposable quota fixture only'; END IF; END $guard$;
CREATE OR REPLACE FUNCTION public.powerhub_subscriber_quota_summary(p_tenant_id bigint)
 RETURNS TABLE(package_code text, current_count integer, quota_limit integer)
 LANGUAGE sql
 SET search_path TO 'public', 'pg_temp'
AS $function$
  select
    (
      select ts.package_code::text
      from public.tenant_subscriptions ts
      where ts.tenant_id = p_tenant_id
      order by ts.ends_at desc nulls last, ts.id desc
      limit 1
    ) as package_code,
    (
      select count(*)::integer
      from public.subscribers s
      where s.tenant_id = p_tenant_id
    ) as current_count,
    public.powerhub_effective_tenant_quota(
      p_tenant_id,
      'subscribers',
      now()
    ) as quota_limit;
$function$;
REVOKE ALL ON FUNCTION public.powerhub_subscriber_quota_summary(bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_subscriber_quota_summary(bigint) TO service_role;
