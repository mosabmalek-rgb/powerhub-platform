#!/usr/bin/env bash
# Independent acceptance of ordinary subscriber admission at the final quota slot.
cba_quota_race() (
  set -euo pipefail
  [[ "$kind" == historical-candidate && "$clone" == pr359_runtime_integration_test ]] || exit 2
  [[ "$GITHUB_ACTIONS" == true && "$GITHUB_REF" == refs/heads/test/cba-runtime-integration-20261207 ]] || exit 2
  work="$(mktemp -d)" || exit 1
  first_pid=
  trap 'if [[ -n "$first_pid" ]]; then wait "$first_pid" || :; fi; rm -rf "$work"' EXIT
  sql < supabase/tests/pr359_cba_composed_quota_race_fixture.sql || exit 1
  sql -qAt <<'SQL' || exit 1
SET ROLE service_role;
DO $seed$
DECLARE tenant bigint; site bigint; actor bigint; p record;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-manual-two';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-race-writer@example.invalid';
 SELECT * INTO STRICT p FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A initial subscriber','0000000191',NULL,NULL,'residential',gen_random_uuid(),9999);
 IF p.subscriber_id IS NULL OR p.replayed THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_SEED_FAILED'; END IF;
END $seed$;
SQL
  sql -qAt >"$work/first" 2>&1 <<'SQL' &
BEGIN;
SET LOCAL statement_timeout='40s';
SET LOCAL ROLE service_role;
DO $first$
DECLARE tenant bigint; site bigint; actor bigint; p record;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-manual-two';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-race-writer@example.invalid';
 SELECT * INTO STRICT p FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A final subscriber','0000000192',NULL,NULL,'residential',gen_random_uuid(),9999);
 IF p.subscriber_id IS NULL OR p.replayed THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_FIRST_FAILED'; END IF;
END $first$;
SET LOCAL application_name='cba_quota_race_first';
SELECT pg_sleep(12);
COMMIT;
SQL
  first_pid=$!
  ready=false
  for i in $(seq 1 100); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_quota_race_first' AND state='active' AND wait_event='PgSleep');" </dev/null)" == t ]]; then
      ready=true; break
    fi
    if ! kill -0 "$first_pid" 2>/dev/null; then cat "$work/first" >&2; exit 1; fi
    sleep 0.1
  done
  [[ "$ready" == true ]] || exit 1
  sql -qAt <<'SQL' || exit 1
BEGIN;
SET LOCAL statement_timeout='40s';
SET LOCAL ROLE service_role;
DO $second$
DECLARE tenant bigint; site bigint; actor bigint;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-manual-two';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-race-writer@example.invalid';
 BEGIN
  PERFORM public.powerhub_create_subscriber_with_opening_reading(tenant,site,actor,'CB-A blocked opening','0000000193',NULL,NULL,'residential',gen_random_uuid(),9999,10,now(),NULL,NULL,true);
  RAISE EXCEPTION 'CB_A_QUOTA_RACE_ADMISSION_EXCEEDED';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END;
END $second$;
COMMIT;
SQL
  if ! wait "$first_pid"; then first_pid=; cat "$work/first" >&2; exit 1; fi
  first_pid=
  sql -qAt <<'SQL' || exit 1
SET ROLE service_role;
DO $verify$
DECLARE tenant bigint; q record;
BEGIN
 SELECT id INTO STRICT tenant FROM public.tenants WHERE slug='cba-quota-race-fixture-manual-two';
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF ROW(q.current_count,q.quota_limit,q.remaining,q.can_create) IS DISTINCT FROM ROW(2,2,0,false)
 OR EXISTS(SELECT 1 FROM public.subscribers WHERE tenant_id=tenant AND phone='0000000193')
 OR EXISTS(SELECT 1 FROM public.meter_readings WHERE tenant_id=tenant)
 OR EXISTS(SELECT 1 FROM public.invoices WHERE tenant_id=tenant)
 THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_FINAL_STATE_MISMATCH'; END IF;
END $verify$;
SQL
  echo 'PR359_CBA_COMPOSED_A1_PLAIN_OPENING_QUOTA_RACE_PASS; independent sessions, plain writer first, opening writer denied at capacity'
)
