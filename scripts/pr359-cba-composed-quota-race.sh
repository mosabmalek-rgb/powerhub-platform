#!/usr/bin/env bash
# Independent acceptance of ordinary subscriber admission at the final quota slot.
# Keep psql's stdin open after the first writer finishes its SQL. The host
# observer releases the transaction only after it sees the competing backend
# blocked by this exact writer. No extra database locks, roles or tables.
cba_quota_hold_until_observed() {
  local gate_dir="$1"
  {
    cat
    local deadline=$((SECONDS+30))
    while [[ ! -e "$gate_dir/release" && ! -e "$gate_dir/abort" && "$SECONDS" -lt "$deadline" ]]; do sleep .05; done
    if [[ -f "$gate_dir/release" && ! -e "$gate_dir/abort" ]]; then
      printf 'COMMIT;\n'
    else
      printf 'ROLLBACK;\n'
      echo PR359_CBA_QUOTA_RELEASE_NOT_OBSERVED >&2
      return 1
    fi
  } | sql -qAt
}

cba_quota_race() (
  set -euo pipefail
  [[ "$kind" == historical-candidate && "$clone" == pr359_runtime_integration_test ]] || exit 2
  [[ "$GITHUB_ACTIONS" == true && "$GITHUB_REF" == refs/heads/test/cba-runtime-integration-20261207 ]] || exit 2
  work="$(mktemp -d)" || exit 1
  first_pid= second_pid=
  trap ': >"$work/abort"; if [[ -n "$first_pid" ]]; then wait "$first_pid" || :; fi; if [[ -n "$second_pid" ]]; then wait "$second_pid" || :; fi; rm -rf "$work"' EXIT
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
  cba_quota_hold_until_observed "$work" >"$work/first" 2>&1 <<'SQL' &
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
SET LOCAL idle_in_transaction_session_timeout='35s';
SQL
  first_pid=$!
  ready=false
  for i in $(seq 1 100); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_quota_race_first' AND state='idle in transaction' AND wait_event='ClientRead');" </dev/null)" == t ]]; then
      ready=true; break
    fi
    if ! kill -0 "$first_pid" 2>/dev/null; then cat "$work/first" >&2; exit 1; fi
    sleep 0.1
  done
  [[ "$ready" == true ]] || exit 1
  sql -qAt >"$work/second" 2>&1 <<'SQL' &
BEGIN;
SET LOCAL statement_timeout='45s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_quota_race_second';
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
  second_pid=$!
  blocked=false
  for i in $(seq 1 100); do
    if [[ "$(sql -qAt -c "/* CBA_QUOTA_RACE_BLOCKED */ SELECT EXISTS(
      SELECT 1 FROM pg_stat_activity a JOIN pg_stat_activity b ON b.pid=ANY(pg_blocking_pids(a.pid))
      WHERE a.datname=current_database() AND b.datname=current_database()
        AND a.application_name='cba_quota_race_second' AND b.application_name='cba_quota_race_first'
        AND a.wait_event_type='Lock' AND a.wait_event='advisory');" </dev/null)" == t ]]; then
      blocked=true; break
    fi
    if ! kill -0 "$second_pid" 2>/dev/null; then cat "$work/second" >&2; exit 1; fi
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { echo PR359_CBA_QUOTA_RACE_BLOCK_NOT_OBSERVED >&2; exit 1; }
  : >"$work/release"
  if ! wait "$first_pid"; then first_pid=; cat "$work/first" >&2; exit 1; fi
  first_pid=
  if ! wait "$second_pid"; then second_pid=; cat "$work/second" >&2; exit 1; fi
  second_pid=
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
  echo 'PR359_CBA_COMPOSED_A1_PLAIN_OPENING_QUOTA_RACE_PASS; observed advisory contention; plain writer first, opening writer denied at capacity'
)

cba_quota_race_reverse() (
  set -euo pipefail
  [[ "$kind" == historical-candidate && "$clone" == pr359_runtime_integration_test ]] || exit 2
  [[ "$GITHUB_ACTIONS" == true && "$GITHUB_REF" == refs/heads/test/cba-runtime-integration-20261207 ]] || exit 2
  work="$(mktemp -d)" || exit 1
  first_pid= second_pid=
  trap ': >"$work/abort"; if [[ -n "$first_pid" ]]; then wait "$first_pid" || :; fi; if [[ -n "$second_pid" ]]; then wait "$second_pid" || :; fi; rm -rf "$work"' EXIT
  sql -qAt <<'SQL' || exit 1
SET ROLE service_role;
DO $seed$
DECLARE tenant bigint; site bigint; actor bigint; p record;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-reverse-two';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-race-writer@example.invalid';
 SELECT * INTO STRICT p FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A initial subscriber','0000000194',NULL,NULL,'residential',gen_random_uuid(),9999);
 IF p.subscriber_id IS NULL OR p.replayed THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_SEED_FAILED'; END IF;
END $seed$;
SQL
  cba_quota_hold_until_observed "$work" >"$work/first" 2>&1 <<'SQL' &
BEGIN;
SET LOCAL statement_timeout='40s';
SET LOCAL ROLE service_role;
DO $first$
DECLARE tenant bigint; site bigint; actor bigint; p record;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-reverse-two';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-race-writer@example.invalid';
 SELECT * INTO STRICT p FROM public.powerhub_create_subscriber_with_opening_reading(tenant,site,actor,'CB-A final opening subscriber','0000000195',NULL,NULL,'residential',gen_random_uuid(),9999,10,now(),NULL,NULL,true);
 IF p.subscriber_id IS NULL OR p.replayed OR p.opening_reading_id IS NULL OR p.opening_reading_status IS DISTINCT FROM 'approved' THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_FIRST_FAILED'; END IF;
END $first$;
SET LOCAL application_name='cba_quota_race_first';
SET LOCAL idle_in_transaction_session_timeout='35s';
SQL
  first_pid=$!
  ready=false
  for i in $(seq 1 100); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_quota_race_first' AND state='idle in transaction' AND wait_event='ClientRead');" </dev/null)" == t ]]; then
      ready=true; break
    fi
    if ! kill -0 "$first_pid" 2>/dev/null; then cat "$work/first" >&2; exit 1; fi
    sleep 0.1
  done
  [[ "$ready" == true ]] || exit 1
  sql -qAt >"$work/second" 2>&1 <<'SQL' &
BEGIN;
SET LOCAL statement_timeout='45s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_quota_race_second';
DO $second$
DECLARE tenant bigint; site bigint; actor bigint;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-reverse-two';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-race-writer@example.invalid';
 BEGIN
  PERFORM public.powerhub_create_subscriber(tenant,site,actor,'CB-A blocked plain subscriber','0000000196',NULL,NULL,'residential',gen_random_uuid(),9999);
  RAISE EXCEPTION 'CB_A_QUOTA_RACE_ADMISSION_EXCEEDED';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END;
END $second$;
COMMIT;
SQL
  second_pid=$!
  blocked=false
  for i in $(seq 1 100); do
    if [[ "$(sql -qAt -c "/* CBA_QUOTA_RACE_BLOCKED */ SELECT EXISTS(
      SELECT 1 FROM pg_stat_activity a JOIN pg_stat_activity b ON b.pid=ANY(pg_blocking_pids(a.pid))
      WHERE a.datname=current_database() AND b.datname=current_database()
        AND a.application_name='cba_quota_race_second' AND b.application_name='cba_quota_race_first'
        AND a.wait_event_type='Lock' AND a.wait_event='advisory');" </dev/null)" == t ]]; then
      blocked=true; break
    fi
    if ! kill -0 "$second_pid" 2>/dev/null; then cat "$work/second" >&2; exit 1; fi
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { echo PR359_CBA_QUOTA_RACE_BLOCK_NOT_OBSERVED >&2; exit 1; }
  : >"$work/release"
  if ! wait "$first_pid"; then first_pid=; cat "$work/first" >&2; exit 1; fi
  first_pid=
  if ! wait "$second_pid"; then second_pid=; cat "$work/second" >&2; exit 1; fi
  second_pid=
  sql -qAt <<'SQL' || exit 1
SET ROLE service_role;
DO $verify$
DECLARE tenant bigint; q record;
BEGIN
 SELECT id INTO STRICT tenant FROM public.tenants WHERE slug='cba-quota-race-fixture-reverse-two';
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF ROW(q.current_count,q.quota_limit,q.remaining,q.can_create) IS DISTINCT FROM ROW(2,2,0,false)
 OR EXISTS(SELECT 1 FROM public.subscribers WHERE tenant_id=tenant AND phone='0000000196')
 OR (SELECT count(*) FROM public.meter_readings m WHERE m.tenant_id=tenant)<>1
 OR NOT EXISTS(SELECT 1 FROM public.meter_readings m JOIN public.subscribers s ON s.id=m.subscriber_id AND s.tenant_id=m.tenant_id WHERE m.tenant_id=tenant AND s.phone='0000000195' AND m.is_opening_baseline AND m.status='approved' AND m.reading_value=10 AND m.consumption_kwh=0)
 OR EXISTS(SELECT 1 FROM public.invoices WHERE tenant_id=tenant)
 THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_FINAL_STATE_MISMATCH'; END IF;
END $verify$;
SQL
  echo 'PR359_CBA_COMPOSED_A1_OPENING_PLAIN_QUOTA_RACE_PASS; observed advisory contention; opening writer first, plain writer denied at capacity'
)


cba_quota_race_offline_deposit() (
  set -euo pipefail
  [[ "$kind" == historical-candidate && "$clone" == pr359_runtime_integration_test ]] || exit 2
  [[ "$GITHUB_ACTIONS" == true && "$GITHUB_REF" == refs/heads/test/cba-runtime-integration-20261207 ]] || exit 2
  work="$(mktemp -d)" || exit 1
  first_pid= second_pid=
  trap ': >"$work/abort"; if [[ -n "$first_pid" ]]; then wait "$first_pid" || :; fi; if [[ -n "$second_pid" ]]; then wait "$second_pid" || :; fi; rm -rf "$work"' EXIT
  sql -qAt <<'SQL' || exit 1
DO $account$
DECLARE tenant bigint; site bigint; account bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable mixed race only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-offline-deposit';
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active) VALUES(tenant,'CB-A mixed race cash','cash',0,'#64748b',true) RETURNING id INTO account;
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(tenant,account,site);
END $account$;
SET ROLE service_role;
DO $seed$
DECLARE tenant bigint; site bigint; actor bigint; p record;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-offline-deposit';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-race-writer@example.invalid';
 SELECT * INTO STRICT p FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A initial subscriber','0000000191',NULL,NULL,'residential',gen_random_uuid(),9999);
 IF p.subscriber_id IS NULL OR p.replayed THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_SEED_FAILED'; END IF;
 PERFORM public.powerhub_reserve_offline_number_grant(tenant,site,actor,gen_random_uuid(),gen_random_uuid(),'subscriber','global',2,2880);
END $seed$;
SQL
  cba_quota_hold_until_observed "$work" >"$work/first" 2>&1 <<'SQL' &
BEGIN;
SET LOCAL statement_timeout='40s';
SET LOCAL ROLE service_role;
DO $first$
DECLARE tenant bigint; site bigint; actor bigint; p record; g record; account bigint; archived_id bigint; r record;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-offline-deposit';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-race-writer@example.invalid';
 SELECT og.id,og.device_id,og.reserved_values[1]::text number_value INTO STRICT g FROM public.powerhub_offline_number_grants og WHERE og.tenant_id=tenant AND og.site_id=site AND og.user_id=actor;
 SELECT * INTO STRICT r FROM public.powerhub_create_subscriber_with_offline_number(tenant,site,actor,g.device_id,g.id,g.number_value,'CB-A mixed offline','0000000192',NULL,NULL,'residential',gen_random_uuid());
 IF r.replayed IS DISTINCT FROM false OR r.subscriber_id IS NULL THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_FIRST_FAILED'; END IF;
END $first$;
SET LOCAL application_name='cba_quota_race_first';
SET LOCAL idle_in_transaction_session_timeout='35s';
SQL
  first_pid=$!
  ready=false
  for i in $(seq 1 100); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_quota_race_first' AND state='idle in transaction' AND wait_event='ClientRead');" </dev/null)" == t ]]; then
      ready=true; break
    fi
    if ! kill -0 "$first_pid" 2>/dev/null; then cat "$work/first" >&2; exit 1; fi
    sleep 0.1
  done
  [[ "$ready" == true ]] || exit 1
  sql -qAt >"$work/second" 2>&1 <<'SQL' &
BEGIN;
SET LOCAL statement_timeout='45s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_quota_race_second';
DO $second$
DECLARE tenant bigint; site bigint; actor bigint; g record; account bigint; archived_id bigint; r record;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-offline-deposit';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-race-writer@example.invalid';
 SELECT a.id INTO STRICT account FROM public.company_accounts a WHERE a.tenant_id=tenant AND a.name='CB-A mixed race cash';
 BEGIN
  PERFORM public.powerhub_create_subscriber_with_security_deposit(tenant,site,actor,'CB-A mixed deposit','0000000193',NULL,NULL,'residential',gen_random_uuid(),9999,NULL,NULL,NULL,NULL,false,NULL,NULL,NULL,75,account,'cash','CBA-'||gen_random_uuid()::text,NULL,gen_random_uuid());
  RAISE EXCEPTION 'CB_A_QUOTA_RACE_ADMISSION_EXCEEDED';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END;
END $second$;
COMMIT;
SQL
  second_pid=$!
  blocked=false
  for i in $(seq 1 100); do
    if [[ "$(sql -qAt -c "/* CBA_QUOTA_RACE_BLOCKED */ SELECT EXISTS(
      SELECT 1 FROM pg_stat_activity a JOIN pg_stat_activity b ON b.pid=ANY(pg_blocking_pids(a.pid))
      WHERE a.datname=current_database() AND b.datname=current_database()
        AND a.application_name='cba_quota_race_second' AND b.application_name='cba_quota_race_first'
        AND a.wait_event_type='Lock' AND a.wait_event='advisory');" </dev/null)" == t ]]; then
      blocked=true; break
    fi
    if ! kill -0 "$second_pid" 2>/dev/null; then cat "$work/second" >&2; exit 1; fi
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { echo PR359_CBA_QUOTA_RACE_BLOCK_NOT_OBSERVED >&2; exit 1; }
  : >"$work/release"
  if ! wait "$first_pid"; then first_pid=; cat "$work/first" >&2; exit 1; fi
  first_pid=
  if ! wait "$second_pid"; then second_pid=; cat "$work/second" >&2; exit 1; fi
  second_pid=
  sql -qAt <<'SQL' || exit 1
SET ROLE service_role;
DO $verify$
DECLARE tenant bigint; q record;
BEGIN
 SELECT id INTO STRICT tenant FROM public.tenants WHERE slug='cba-quota-race-fixture-offline-deposit';
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF ROW(q.current_count,q.quota_limit,q.remaining,q.can_create) IS DISTINCT FROM ROW(2,2,0,false)
 OR EXISTS(SELECT 1 FROM public.subscribers WHERE tenant_id=tenant AND phone='0000000193')
 OR EXISTS(SELECT 1 FROM public.meter_readings WHERE tenant_id=tenant)
 OR EXISTS(SELECT 1 FROM public.invoices WHERE tenant_id=tenant)
 OR (SELECT count(*) FROM public.powerhub_offline_number_claims c WHERE c.tenant_id=tenant)<>1
 OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant)<>0
 OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant)<>0
 OR (SELECT count(*) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant)<>0
 THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_FINAL_STATE_MISMATCH'; END IF;
END $verify$;
SQL
  echo 'PR359_CBA_COMPOSED_A1_OFFLINE_DEPOSIT_QUOTA_RACE_PASS; observed advisory contention'
)

cba_quota_race_deposit_offline() (
  set -euo pipefail
  [[ "$kind" == historical-candidate && "$clone" == pr359_runtime_integration_test ]] || exit 2
  [[ "$GITHUB_ACTIONS" == true && "$GITHUB_REF" == refs/heads/test/cba-runtime-integration-20261207 ]] || exit 2
  work="$(mktemp -d)" || exit 1
  first_pid= second_pid=
  trap ': >"$work/abort"; if [[ -n "$first_pid" ]]; then wait "$first_pid" || :; fi; if [[ -n "$second_pid" ]]; then wait "$second_pid" || :; fi; rm -rf "$work"' EXIT
  sql -qAt <<'SQL' || exit 1
DO $account$
DECLARE tenant bigint; site bigint; account bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable mixed race only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-deposit-offline';
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active) VALUES(tenant,'CB-A mixed race cash','cash',0,'#64748b',true) RETURNING id INTO account;
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(tenant,account,site);
END $account$;
SET ROLE service_role;
DO $seed$
DECLARE tenant bigint; site bigint; actor bigint; p record;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-deposit-offline';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-race-writer@example.invalid';
 SELECT * INTO STRICT p FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A initial subscriber','0000000191',NULL,NULL,'residential',gen_random_uuid(),9999);
 IF p.subscriber_id IS NULL OR p.replayed THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_SEED_FAILED'; END IF;
 PERFORM public.powerhub_reserve_offline_number_grant(tenant,site,actor,gen_random_uuid(),gen_random_uuid(),'subscriber','global',2,2880);
END $seed$;
SQL
  cba_quota_hold_until_observed "$work" >"$work/first" 2>&1 <<'SQL' &
BEGIN;
SET LOCAL statement_timeout='40s';
SET LOCAL ROLE service_role;
DO $first$
DECLARE tenant bigint; site bigint; actor bigint; p record; g record; account bigint; archived_id bigint; r record;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-deposit-offline';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-race-writer@example.invalid';
 SELECT a.id INTO STRICT account FROM public.company_accounts a WHERE a.tenant_id=tenant AND a.name='CB-A mixed race cash';
 SELECT * INTO STRICT r FROM public.powerhub_create_subscriber_with_security_deposit(tenant,site,actor,'CB-A mixed deposit','0000000192',NULL,NULL,'residential',gen_random_uuid(),9999,NULL,NULL,NULL,NULL,false,NULL,NULL,NULL,75,account,'cash','CBA-'||gen_random_uuid()::text,NULL,gen_random_uuid());
 IF r.replayed IS DISTINCT FROM false OR r.subscriber_id IS NULL OR r.security_deposit_payment_id IS NULL THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_FIRST_FAILED'; END IF;
END $first$;
SET LOCAL application_name='cba_quota_race_first';
SET LOCAL idle_in_transaction_session_timeout='35s';
SQL
  first_pid=$!
  ready=false
  for i in $(seq 1 100); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_quota_race_first' AND state='idle in transaction' AND wait_event='ClientRead');" </dev/null)" == t ]]; then
      ready=true; break
    fi
    if ! kill -0 "$first_pid" 2>/dev/null; then cat "$work/first" >&2; exit 1; fi
    sleep 0.1
  done
  [[ "$ready" == true ]] || exit 1
  sql -qAt >"$work/second" 2>&1 <<'SQL' &
BEGIN;
SET LOCAL statement_timeout='45s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_quota_race_second';
DO $second$
DECLARE tenant bigint; site bigint; actor bigint; g record; account bigint; archived_id bigint; r record;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-deposit-offline';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-race-writer@example.invalid';
 SELECT og.id,og.device_id,og.reserved_values[1]::text number_value INTO STRICT g FROM public.powerhub_offline_number_grants og WHERE og.tenant_id=tenant AND og.site_id=site AND og.user_id=actor;
 BEGIN
  PERFORM public.powerhub_create_subscriber_with_offline_number(tenant,site,actor,g.device_id,g.id,g.number_value,'CB-A mixed offline','0000000193',NULL,NULL,'residential',gen_random_uuid());
  RAISE EXCEPTION 'CB_A_QUOTA_RACE_ADMISSION_EXCEEDED';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END;
END $second$;
COMMIT;
SQL
  second_pid=$!
  blocked=false
  for i in $(seq 1 100); do
    if [[ "$(sql -qAt -c "/* CBA_QUOTA_RACE_BLOCKED */ SELECT EXISTS(
      SELECT 1 FROM pg_stat_activity a JOIN pg_stat_activity b ON b.pid=ANY(pg_blocking_pids(a.pid))
      WHERE a.datname=current_database() AND b.datname=current_database()
        AND a.application_name='cba_quota_race_second' AND b.application_name='cba_quota_race_first'
        AND a.wait_event_type='Lock' AND a.wait_event='advisory');" </dev/null)" == t ]]; then
      blocked=true; break
    fi
    if ! kill -0 "$second_pid" 2>/dev/null; then cat "$work/second" >&2; exit 1; fi
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { echo PR359_CBA_QUOTA_RACE_BLOCK_NOT_OBSERVED >&2; exit 1; }
  : >"$work/release"
  if ! wait "$first_pid"; then first_pid=; cat "$work/first" >&2; exit 1; fi
  first_pid=
  if ! wait "$second_pid"; then second_pid=; cat "$work/second" >&2; exit 1; fi
  second_pid=
  sql -qAt <<'SQL' || exit 1
SET ROLE service_role;
DO $verify$
DECLARE tenant bigint; q record;
BEGIN
 SELECT id INTO STRICT tenant FROM public.tenants WHERE slug='cba-quota-race-fixture-deposit-offline';
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF ROW(q.current_count,q.quota_limit,q.remaining,q.can_create) IS DISTINCT FROM ROW(2,2,0,false)
 OR EXISTS(SELECT 1 FROM public.subscribers WHERE tenant_id=tenant AND phone='0000000193')
 OR EXISTS(SELECT 1 FROM public.meter_readings WHERE tenant_id=tenant)
 OR EXISTS(SELECT 1 FROM public.invoices WHERE tenant_id=tenant)
 OR (SELECT count(*) FROM public.powerhub_offline_number_claims c WHERE c.tenant_id=tenant)<>0
 OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant)<>1
 OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant)<>1
 OR (SELECT count(*) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant)<>1
 OR NOT EXISTS(SELECT 1 FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant AND l.balance_type='security_deposit' AND l.entry_type='receipt' AND l.direction='credit' AND l.amount=75)
 THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_FINAL_STATE_MISMATCH'; END IF;
END $verify$;
SQL
  echo 'PR359_CBA_COMPOSED_A1_DEPOSIT_OFFLINE_QUOTA_RACE_PASS; observed advisory contention'
)

cba_quota_race_restore_bulk() (
  set -euo pipefail
  [[ "$kind" == historical-candidate && "$clone" == pr359_runtime_integration_test ]] || exit 2
  [[ "$GITHUB_ACTIONS" == true && "$GITHUB_REF" == refs/heads/test/cba-runtime-integration-20261207 ]] || exit 2
  work="$(mktemp -d)" || exit 1
  first_pid= second_pid=
  trap ': >"$work/abort"; if [[ -n "$first_pid" ]]; then wait "$first_pid" || :; fi; if [[ -n "$second_pid" ]]; then wait "$second_pid" || :; fi; rm -rf "$work"' EXIT
  sql -qAt <<'SQL' || exit 1
SET ROLE service_role;
DO $seed$
DECLARE tenant bigint; site bigint; actor bigint; p record;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-restore-bulk';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-race-writer@example.invalid';
 SELECT * INTO STRICT p FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A initial subscriber','0000000191',NULL,NULL,'residential',gen_random_uuid(),9999);
 IF p.subscriber_id IS NULL OR p.replayed THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_SEED_FAILED'; END IF;
 SELECT * INTO STRICT p FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A archived seed','0000000199',NULL,NULL,'residential',gen_random_uuid(),9999);
 PERFORM public.powerhub_change_subscriber_lifecycle(tenant,site,actor,p.subscriber_id,'archive',gen_random_uuid());
END $seed$;
SQL
  cba_quota_hold_until_observed "$work" >"$work/first" 2>&1 <<'SQL' &
BEGIN;
SET LOCAL statement_timeout='40s';
SET LOCAL ROLE service_role;
DO $first$
DECLARE tenant bigint; site bigint; actor bigint; p record; g record; account bigint; archived_id bigint; r record;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-restore-bulk';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-race-writer@example.invalid';
 SELECT s.id INTO STRICT archived_id FROM public.subscribers s WHERE s.tenant_id=tenant AND s.phone='0000000199';
 SELECT * INTO STRICT r FROM public.powerhub_change_subscriber_lifecycle(tenant,site,actor,archived_id,'restore',gen_random_uuid());
 IF r.replayed IS DISTINCT FROM false OR r.archived_at IS NOT NULL THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_FIRST_FAILED'; END IF;
END $first$;
SET LOCAL application_name='cba_quota_race_first';
SET LOCAL idle_in_transaction_session_timeout='35s';
SQL
  first_pid=$!
  ready=false
  for i in $(seq 1 100); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_quota_race_first' AND state='idle in transaction' AND wait_event='ClientRead');" </dev/null)" == t ]]; then
      ready=true; break
    fi
    if ! kill -0 "$first_pid" 2>/dev/null; then cat "$work/first" >&2; exit 1; fi
    sleep 0.1
  done
  [[ "$ready" == true ]] || exit 1
  sql -qAt >"$work/second" 2>&1 <<'SQL' &
BEGIN;
SET LOCAL statement_timeout='45s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_quota_race_second';
DO $second$
DECLARE tenant bigint; site bigint; actor bigint; g record; account bigint; archived_id bigint; r record;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-restore-bulk';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-race-writer@example.invalid';

 SELECT * INTO STRICT r FROM public.powerhub_bulk_upsert_subscribers(tenant,site,actor,'[{"sourceRow":2,"fullName":"CB-A mixed bulk","phone":"0000000193","subscriptionType":"residential"}]'::jsonb,false,9999,gen_random_uuid()::text,'cba-mixed-bulk-v1');
 IF r.replayed IS DISTINCT FROM false OR jsonb_array_length(r.created)<>0 OR jsonb_array_length(r.updated)<>0 OR jsonb_array_length(r.failed)<>1 THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_BULK_DENIAL_MISMATCH'; END IF;
END $second$;
COMMIT;
SQL
  second_pid=$!
  blocked=false
  for i in $(seq 1 100); do
    if [[ "$(sql -qAt -c "/* CBA_QUOTA_RACE_BLOCKED */ SELECT EXISTS(
      SELECT 1 FROM pg_stat_activity a JOIN pg_stat_activity b ON b.pid=ANY(pg_blocking_pids(a.pid))
      WHERE a.datname=current_database() AND b.datname=current_database()
        AND a.application_name='cba_quota_race_second' AND b.application_name='cba_quota_race_first'
        AND a.wait_event_type='Lock' AND a.wait_event='advisory');" </dev/null)" == t ]]; then
      blocked=true; break
    fi
    if ! kill -0 "$second_pid" 2>/dev/null; then cat "$work/second" >&2; exit 1; fi
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { echo PR359_CBA_QUOTA_RACE_BLOCK_NOT_OBSERVED >&2; exit 1; }
  : >"$work/release"
  if ! wait "$first_pid"; then first_pid=; cat "$work/first" >&2; exit 1; fi
  first_pid=
  if ! wait "$second_pid"; then second_pid=; cat "$work/second" >&2; exit 1; fi
  second_pid=
  sql -qAt <<'SQL' || exit 1
SET ROLE service_role;
DO $verify$
DECLARE tenant bigint; q record;
BEGIN
 SELECT id INTO STRICT tenant FROM public.tenants WHERE slug='cba-quota-race-fixture-restore-bulk';
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF ROW(q.current_count,q.quota_limit,q.remaining,q.can_create) IS DISTINCT FROM ROW(2,2,0,false)
 OR EXISTS(SELECT 1 FROM public.subscribers WHERE tenant_id=tenant AND phone='0000000193')
 OR EXISTS(SELECT 1 FROM public.meter_readings WHERE tenant_id=tenant)
 OR EXISTS(SELECT 1 FROM public.invoices WHERE tenant_id=tenant)
 OR NOT EXISTS(SELECT 1 FROM public.subscribers s WHERE s.tenant_id=tenant AND s.phone='0000000199' AND s.archived_at IS NULL)
 THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_FINAL_STATE_MISMATCH'; END IF;
END $verify$;
SQL
  echo 'PR359_CBA_COMPOSED_A1_RESTORE_BULK_QUOTA_RACE_PASS; observed advisory contention'
)

cba_quota_race_bulk_restore() (
  set -euo pipefail
  [[ "$kind" == historical-candidate && "$clone" == pr359_runtime_integration_test ]] || exit 2
  [[ "$GITHUB_ACTIONS" == true && "$GITHUB_REF" == refs/heads/test/cba-runtime-integration-20261207 ]] || exit 2
  work="$(mktemp -d)" || exit 1
  first_pid= second_pid=
  trap ': >"$work/abort"; if [[ -n "$first_pid" ]]; then wait "$first_pid" || :; fi; if [[ -n "$second_pid" ]]; then wait "$second_pid" || :; fi; rm -rf "$work"' EXIT
  sql -qAt <<'SQL' || exit 1
SET ROLE service_role;
DO $seed$
DECLARE tenant bigint; site bigint; actor bigint; p record;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-bulk-restore';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-race-writer@example.invalid';
 SELECT * INTO STRICT p FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A initial subscriber','0000000191',NULL,NULL,'residential',gen_random_uuid(),9999);
 IF p.subscriber_id IS NULL OR p.replayed THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_SEED_FAILED'; END IF;
 SELECT * INTO STRICT p FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A archived seed','0000000199',NULL,NULL,'residential',gen_random_uuid(),9999);
 PERFORM public.powerhub_change_subscriber_lifecycle(tenant,site,actor,p.subscriber_id,'archive',gen_random_uuid());
END $seed$;
SQL
  cba_quota_hold_until_observed "$work" >"$work/first" 2>&1 <<'SQL' &
BEGIN;
SET LOCAL statement_timeout='40s';
SET LOCAL ROLE service_role;
DO $first$
DECLARE tenant bigint; site bigint; actor bigint; p record; g record; account bigint; archived_id bigint; r record;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-bulk-restore';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-race-writer@example.invalid';

 SELECT * INTO STRICT r FROM public.powerhub_bulk_upsert_subscribers(tenant,site,actor,'[{"sourceRow":2,"fullName":"CB-A mixed bulk","phone":"0000000192","subscriptionType":"residential"}]'::jsonb,false,9999,gen_random_uuid()::text,'cba-mixed-bulk-v1');
 IF r.replayed IS DISTINCT FROM false OR jsonb_array_length(r.created)<>1 OR jsonb_array_length(r.failed)<>0 THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_FIRST_FAILED'; END IF;
END $first$;
SET LOCAL application_name='cba_quota_race_first';
SET LOCAL idle_in_transaction_session_timeout='35s';
SQL
  first_pid=$!
  ready=false
  for i in $(seq 1 100); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_quota_race_first' AND state='idle in transaction' AND wait_event='ClientRead');" </dev/null)" == t ]]; then
      ready=true; break
    fi
    if ! kill -0 "$first_pid" 2>/dev/null; then cat "$work/first" >&2; exit 1; fi
    sleep 0.1
  done
  [[ "$ready" == true ]] || exit 1
  sql -qAt >"$work/second" 2>&1 <<'SQL' &
BEGIN;
SET LOCAL statement_timeout='45s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_quota_race_second';
DO $second$
DECLARE tenant bigint; site bigint; actor bigint; g record; account bigint; archived_id bigint; r record;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-bulk-restore';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-race-writer@example.invalid';
 SELECT s.id INTO STRICT archived_id FROM public.subscribers s WHERE s.tenant_id=tenant AND s.phone='0000000199';
 BEGIN
  PERFORM public.powerhub_change_subscriber_lifecycle(tenant,site,actor,archived_id,'restore',gen_random_uuid());
  RAISE EXCEPTION 'CB_A_QUOTA_RACE_ADMISSION_EXCEEDED';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END;
END $second$;
COMMIT;
SQL
  second_pid=$!
  blocked=false
  for i in $(seq 1 100); do
    if [[ "$(sql -qAt -c "/* CBA_QUOTA_RACE_BLOCKED */ SELECT EXISTS(
      SELECT 1 FROM pg_stat_activity a JOIN pg_stat_activity b ON b.pid=ANY(pg_blocking_pids(a.pid))
      WHERE a.datname=current_database() AND b.datname=current_database()
        AND a.application_name='cba_quota_race_second' AND b.application_name='cba_quota_race_first'
        AND a.wait_event_type='Lock' AND a.wait_event='advisory');" </dev/null)" == t ]]; then
      blocked=true; break
    fi
    if ! kill -0 "$second_pid" 2>/dev/null; then cat "$work/second" >&2; exit 1; fi
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { echo PR359_CBA_QUOTA_RACE_BLOCK_NOT_OBSERVED >&2; exit 1; }
  : >"$work/release"
  if ! wait "$first_pid"; then first_pid=; cat "$work/first" >&2; exit 1; fi
  first_pid=
  if ! wait "$second_pid"; then second_pid=; cat "$work/second" >&2; exit 1; fi
  second_pid=
  sql -qAt <<'SQL' || exit 1
SET ROLE service_role;
DO $verify$
DECLARE tenant bigint; q record;
BEGIN
 SELECT id INTO STRICT tenant FROM public.tenants WHERE slug='cba-quota-race-fixture-bulk-restore';
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF ROW(q.current_count,q.quota_limit,q.remaining,q.can_create) IS DISTINCT FROM ROW(2,2,0,false)
 OR EXISTS(SELECT 1 FROM public.subscribers WHERE tenant_id=tenant AND phone='0000000193')
 OR EXISTS(SELECT 1 FROM public.meter_readings WHERE tenant_id=tenant)
 OR EXISTS(SELECT 1 FROM public.invoices WHERE tenant_id=tenant)
 OR NOT EXISTS(SELECT 1 FROM public.subscribers s WHERE s.tenant_id=tenant AND s.phone='0000000199' AND s.archived_at IS NOT NULL)
 THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_FINAL_STATE_MISMATCH'; END IF;
END $verify$;
SQL
  echo 'PR359_CBA_COMPOSED_A1_BULK_RESTORE_QUOTA_RACE_PASS; observed advisory contention'
)


# Remaining distinct writer directions; shared harness, separate disposable tenants.
cba_quota_race_matrix_case() (
  set -euo pipefail
  winner="$1"; loser="$2"
  case "$winner-$loser" in
    plain-offline|plain-deposit|plain-restore|plain-bulk|opening-offline|opening-deposit|opening-restore|opening-bulk|offline-plain|offline-opening|offline-restore|offline-bulk|deposit-plain|deposit-opening|deposit-restore|deposit-bulk|restore-plain|restore-opening|restore-offline|restore-deposit|bulk-plain|bulk-opening|bulk-offline|bulk-deposit) ;;
    *) echo 'Invalid supplemental quota matrix case' >&2; exit 2;;
  esac
  # Pair identities are distinct across concurrent disposable tenants.
  first_app="cba_matrix_${winner}_${loser}_first"
  second_app="cba_matrix_${winner}_${loser}_second"
  [[ "$kind" == historical-candidate && "$clone" == pr359_runtime_integration_test ]] || exit 2
  [[ "$GITHUB_ACTIONS" == true && "$GITHUB_REF" == refs/heads/test/cba-runtime-integration-20261207 ]] || exit 2
  work="$(mktemp -d)" || exit 1
  first_pid= second_pid=
  trap ': >"$work/abort"; if [[ -n "$first_pid" ]]; then wait "$first_pid" || :; fi; if [[ -n "$second_pid" ]]; then wait "$second_pid" || :; fi; rm -rf "$work"' EXIT
  sql -qAt <<SQL || exit 1
DO \$account\$
DECLARE tenant bigint; site bigint; account bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable matrix only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-$winner-$loser';
 IF '$winner'='deposit' OR '$loser'='deposit' THEN
  INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active) VALUES(tenant,'CB-A mixed race cash','cash',0,'#64748b',true) RETURNING id INTO account;
  INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(tenant,account,site);
 END IF;
END \$account\$;
SET ROLE service_role;
DO \$seed\$
DECLARE tenant bigint; site bigint; actor bigint; p record; q record;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-$winner-$loser';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-race-writer@example.invalid';
 SELECT * INTO STRICT p FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A initial subscriber','0000000191',NULL,NULL,'residential',gen_random_uuid(),9999);
 IF p.subscriber_id IS NULL OR p.replayed THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_SEED_FAILED'; END IF;
 IF '$winner'='restore' OR '$loser'='restore' THEN
  SELECT * INTO STRICT p FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A archived seed','0000000199',NULL,NULL,'residential',gen_random_uuid(),9999);
  PERFORM public.powerhub_change_subscriber_lifecycle(tenant,site,actor,p.subscriber_id,'archive',gen_random_uuid());
 END IF;
 IF '$winner'='offline' OR '$loser'='offline' THEN
  PERFORM public.powerhub_reserve_offline_number_grant(tenant,site,actor,gen_random_uuid(),gen_random_uuid(),'subscriber','global',2,2880);
 END IF;
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 IF ROW(q.current_count,q.quota_limit,q.remaining,q.can_create) IS DISTINCT FROM ROW(1,2,1,true) THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_MATRIX_SEED_STATE'; END IF;
END \$seed\$;
SQL
  cba_quota_hold_until_observed "$work" >"$work/first" 2>&1 <<SQL &
BEGIN;
SET LOCAL statement_timeout='40s';
SET LOCAL ROLE service_role;
DO \$matrix\$
DECLARE tenant bigint; site bigint; actor bigint; r record; g record; account bigint; archived_id bigint;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-$winner-$loser';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-race-writer@example.invalid';
 CASE '$winner'

 WHEN 'plain' THEN
  SELECT * INTO STRICT r FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A matrix plain','0000000192',NULL,NULL,'residential',gen_random_uuid(),9999);
  IF r.subscriber_id IS NULL OR r.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_MATRIX_FIRST_FAILED'; END IF;
 WHEN 'opening' THEN
  SELECT * INTO STRICT r FROM public.powerhub_create_subscriber_with_opening_reading(tenant,site,actor,'CB-A matrix opening','0000000192',NULL,NULL,'residential',gen_random_uuid(),9999,10,now(),NULL,NULL,true);
  IF r.subscriber_id IS NULL OR r.replayed IS DISTINCT FROM false OR r.opening_reading_id IS NULL OR r.opening_reading_status IS DISTINCT FROM 'approved' THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_MATRIX_FIRST_FAILED'; END IF;
 WHEN 'offline' THEN
  SELECT og.id,og.device_id,og.reserved_values[1]::text number_value INTO STRICT g FROM public.powerhub_offline_number_grants og WHERE og.tenant_id=tenant AND og.site_id=site AND og.user_id=actor;
  SELECT * INTO STRICT r FROM public.powerhub_create_subscriber_with_offline_number(tenant,site,actor,g.device_id,g.id,g.number_value,'CB-A matrix offline','0000000192',NULL,NULL,'residential',gen_random_uuid());
  IF r.subscriber_id IS NULL OR r.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_MATRIX_FIRST_FAILED'; END IF;
 WHEN 'deposit' THEN
  SELECT a.id INTO STRICT account FROM public.company_accounts a WHERE a.tenant_id=tenant AND a.name='CB-A mixed race cash';
  SELECT * INTO STRICT r FROM public.powerhub_create_subscriber_with_security_deposit(tenant,site,actor,'CB-A matrix deposit','0000000192',NULL,NULL,'residential',gen_random_uuid(),9999,NULL,NULL,NULL,NULL,false,NULL,NULL,NULL,75,account,'cash','CBA-'||gen_random_uuid()::text,NULL,gen_random_uuid());
  IF r.subscriber_id IS NULL OR r.replayed IS DISTINCT FROM false OR r.security_deposit_payment_id IS NULL THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_MATRIX_FIRST_FAILED'; END IF;
 WHEN 'restore' THEN
  SELECT s.id INTO STRICT archived_id FROM public.subscribers s WHERE s.tenant_id=tenant AND s.phone='0000000199';
  SELECT * INTO STRICT r FROM public.powerhub_change_subscriber_lifecycle(tenant,site,actor,archived_id,'restore',gen_random_uuid());
  IF r.replayed IS DISTINCT FROM false OR r.archived_at IS NOT NULL THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_MATRIX_FIRST_FAILED'; END IF;
 WHEN 'bulk' THEN
  SELECT * INTO STRICT r FROM public.powerhub_bulk_upsert_subscribers(tenant,site,actor,'[{"sourceRow":2,"fullName":"CB-A matrix bulk","phone":"0000000192","subscriptionType":"residential"}]'::jsonb,false,9999,gen_random_uuid()::text,'cba-matrix-bulk-v1');
  IF r.replayed IS DISTINCT FROM false OR jsonb_array_length(r.created) IS DISTINCT FROM 1 OR jsonb_array_length(r.updated) IS DISTINCT FROM 0 OR jsonb_array_length(r.failed) IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_MATRIX_FIRST_FAILED'; END IF;
 ELSE RAISE EXCEPTION 'CB_A_QUOTA_RACE_MATRIX_WRITER_UNKNOWN';
 END CASE;
END \$matrix\$;
SET LOCAL application_name='$first_app';
SET LOCAL idle_in_transaction_session_timeout='35s';
SQL
  first_pid=$!
  ready=false
  for i in $(seq 1 100); do
    if [[ "$(sql -qAt -c "/* CBA_QUOTA_MATRIX_READY */ SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='$first_app' AND state='idle in transaction' AND wait_event='ClientRead');" </dev/null)" == t ]]; then
      ready=true; break
    fi
    if ! kill -0 "$first_pid" 2>/dev/null; then cat "$work/first" >&2; exit 1; fi
    sleep 0.1
  done
  [[ "$ready" == true ]] || exit 1
  sql -qAt >"$work/second" 2>&1 <<SQL &
BEGIN;
SET LOCAL statement_timeout='45s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='$second_app';
DO \$matrix\$
DECLARE tenant bigint; site bigint; actor bigint; r record; g record; account bigint; archived_id bigint;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-$winner-$loser';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-quota-race-writer@example.invalid';
 BEGIN
 CASE '$loser'

 WHEN 'plain' THEN
  SELECT * INTO STRICT r FROM public.powerhub_create_subscriber(tenant,site,actor,'CB-A matrix plain','0000000193',NULL,NULL,'residential',gen_random_uuid(),9999);
  
 WHEN 'opening' THEN
  SELECT * INTO STRICT r FROM public.powerhub_create_subscriber_with_opening_reading(tenant,site,actor,'CB-A matrix opening','0000000193',NULL,NULL,'residential',gen_random_uuid(),9999,10,now(),NULL,NULL,true);
  
 WHEN 'offline' THEN
  SELECT og.id,og.device_id,og.reserved_values[1]::text number_value INTO STRICT g FROM public.powerhub_offline_number_grants og WHERE og.tenant_id=tenant AND og.site_id=site AND og.user_id=actor;
  SELECT * INTO STRICT r FROM public.powerhub_create_subscriber_with_offline_number(tenant,site,actor,g.device_id,g.id,g.number_value,'CB-A matrix offline','0000000193',NULL,NULL,'residential',gen_random_uuid());
  
 WHEN 'deposit' THEN
  SELECT a.id INTO STRICT account FROM public.company_accounts a WHERE a.tenant_id=tenant AND a.name='CB-A mixed race cash';
  SELECT * INTO STRICT r FROM public.powerhub_create_subscriber_with_security_deposit(tenant,site,actor,'CB-A matrix deposit','0000000193',NULL,NULL,'residential',gen_random_uuid(),9999,NULL,NULL,NULL,NULL,false,NULL,NULL,NULL,75,account,'cash','CBA-'||gen_random_uuid()::text,NULL,gen_random_uuid());
  
 WHEN 'restore' THEN
  SELECT s.id INTO STRICT archived_id FROM public.subscribers s WHERE s.tenant_id=tenant AND s.phone='0000000199';
  SELECT * INTO STRICT r FROM public.powerhub_change_subscriber_lifecycle(tenant,site,actor,archived_id,'restore',gen_random_uuid());
  
 WHEN 'bulk' THEN
  SELECT * INTO STRICT r FROM public.powerhub_bulk_upsert_subscribers(tenant,site,actor,'[{"sourceRow":2,"fullName":"CB-A matrix bulk","phone":"0000000193","subscriptionType":"residential"}]'::jsonb,false,9999,gen_random_uuid()::text,'cba-matrix-bulk-v1');
  IF r.replayed IS DISTINCT FROM false OR jsonb_array_length(r.created) IS DISTINCT FROM 0 OR jsonb_array_length(r.updated) IS DISTINCT FROM 0 OR jsonb_array_length(r.failed) IS DISTINCT FROM 1 OR (r.failed->0->>'sourceRow')::integer IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_MATRIX_BULK_DENIAL'; END IF;
 ELSE RAISE EXCEPTION 'CB_A_QUOTA_RACE_MATRIX_WRITER_UNKNOWN';
 END CASE;
 IF '$loser'<>'bulk' THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_ADMISSION_EXCEEDED'; END IF;
 EXCEPTION WHEN raise_exception THEN
  IF '$loser'='bulk' OR SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF;
 END;
END \$matrix\$;
COMMIT;
SQL
  second_pid=$!
  blocked=false
  for i in $(seq 1 100); do
    if [[ "$(sql -qAt -c "/* CBA_QUOTA_RACE_BLOCKED */ SELECT EXISTS(
      SELECT 1 FROM pg_stat_activity a JOIN pg_stat_activity b ON b.pid=ANY(pg_blocking_pids(a.pid))
      WHERE a.datname=current_database() AND b.datname=current_database()
        AND a.application_name='$second_app' AND b.application_name='$first_app'
        AND a.wait_event_type='Lock' AND a.wait_event='advisory');" </dev/null)" == t ]]; then
      blocked=true; break
    fi
    if ! kill -0 "$second_pid" 2>/dev/null; then cat "$work/second" >&2; exit 1; fi
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { echo PR359_CBA_QUOTA_RACE_BLOCK_NOT_OBSERVED >&2; exit 1; }
  : >"$work/release"
  if ! wait "$first_pid"; then first_pid=; cat "$work/first" >&2; exit 1; fi
  first_pid=
  if ! wait "$second_pid"; then second_pid=; cat "$work/second" >&2; exit 1; fi
  second_pid=
  sql -qAt <<SQL || exit 1
SET ROLE service_role;
DO \$verify\$
DECLARE tenant bigint; site bigint; q record; expected_subscriber bigint; expected_readings integer; expected_deposits integer; expected_claims integer;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-quota-race-fixture-$winner-$loser';
 SELECT * INTO STRICT q FROM public.powerhub_subscriber_quota_summary_v2(tenant);
 SELECT s.id INTO STRICT expected_subscriber FROM public.subscribers s WHERE s.tenant_id=tenant AND s.site_id=site AND s.archived_at IS NULL AND s.phone=CASE WHEN '$winner'='restore' THEN '0000000199' ELSE '0000000192' END;
 expected_readings:=CASE WHEN '$winner'='opening' THEN 1 ELSE 0 END;
 expected_deposits:=CASE WHEN '$winner'='deposit' THEN 1 ELSE 0 END;
 expected_claims:=CASE WHEN '$winner'='offline' THEN 1 ELSE 0 END;
 IF ROW(q.current_count,q.quota_limit,q.remaining,q.can_create) IS DISTINCT FROM ROW(2,2,0,false)
 OR (SELECT count(*) FROM public.subscribers s WHERE s.tenant_id=tenant AND s.archived_at IS NULL)<>2
 OR EXISTS(SELECT 1 FROM public.subscribers s WHERE s.tenant_id=tenant AND s.phone='0000000193')
 OR NOT EXISTS(SELECT 1 FROM public.subscribers s WHERE s.tenant_id=tenant AND s.phone='0000000191' AND s.archived_at IS NULL)
 OR ('$loser'='restore' AND NOT EXISTS(SELECT 1 FROM public.subscribers s WHERE s.tenant_id=tenant AND s.phone='0000000199' AND s.archived_at IS NOT NULL))
 OR (SELECT count(*) FROM public.meter_readings m WHERE m.tenant_id=tenant)<>expected_readings
 OR (SELECT count(*) FROM public.meter_readings m WHERE m.tenant_id=tenant AND m.subscriber_id=expected_subscriber AND m.is_opening_baseline AND m.status='approved' AND m.reading_value=10 AND m.consumption_kwh=0)<>expected_readings
 OR EXISTS(SELECT 1 FROM public.invoices i WHERE i.tenant_id=tenant)
 OR (SELECT count(*) FROM public.powerhub_offline_number_claims c WHERE c.tenant_id=tenant)<>expected_claims
 OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant)<>expected_deposits
 OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant AND p.site_id=site AND p.subscriber_id=expected_subscriber AND p.payment_purpose='security_deposit' AND p.amount=75 AND p.status='completed')<>expected_deposits
 OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant)<>expected_deposits
 OR (SELECT count(*) FROM public.account_transactions t JOIN public.payments p ON p.id=t.related_payment_id AND p.tenant_id=t.tenant_id WHERE t.tenant_id=tenant AND p.subscriber_id=expected_subscriber AND t.amount=75)<>expected_deposits
 OR (SELECT count(*) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant)<>expected_deposits
 OR (SELECT count(*) FROM public.subscriber_balance_ledger l JOIN public.payments p ON p.id=l.payment_id AND p.tenant_id=l.tenant_id WHERE l.tenant_id=tenant AND p.subscriber_id=expected_subscriber AND l.balance_type='security_deposit' AND l.entry_type='receipt' AND l.direction='credit' AND l.amount=75)<>expected_deposits
 THEN RAISE EXCEPTION 'CB_A_QUOTA_RACE_MATRIX_FINAL_STATE_MISMATCH: $winner-$loser'; END IF;
END \$verify\$;
SQL
  echo "PR359_CBA_COMPOSED_A1_MATRIX_DIRECTION_PASS $winner-$loser; observed advisory contention; local only"
)
