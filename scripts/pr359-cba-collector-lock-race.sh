#!/usr/bin/env bash
# Normal cashier workflow on the disposable restored schema. The current
# fixture lives only in this clone, which the caller drops. Test both outcomes
# of a receipt that already holds the session row lock.
cba_collector_lock_race() (
  set -euo pipefail
  [[ "$kind" == historical-candidate && "$clone" == pr359_runtime_integration_test ]]
  [[ "$GITHUB_ACTIONS" == true && "$GITHUB_REF" == refs/heads/test/cba-runtime-integration-20261207 ]]
  work="$(mktemp -d)"
  writer= closer=
  trap 'for pid in "$writer" "$closer"; do if [[ -n "$pid" ]]; then wait "$pid" || :; fi; done; rm -rf "$work"' EXIT
  [[ "$(sql -qAt -c "SELECT current_database()='pr359_runtime_integration_test' AND current_user='postgres' AND current_setting('cron.launch_active_jobs',true)='off' AND NOT pg_is_in_recovery()" </dev/null)" == t ]]
  # Reuse the accepted fixture under a disjoint tenant and user. No queue
  # worker or provider is started; the standard receipt only commits data.
  sed -e 's/cba-a2-vis-fixture/cba-collector-race-fixture/g' \
      -e 's/cba-a2-vis@example.invalid/cba-collector-race@example.invalid/g' \
      supabase/tests/pr359_cba_composed_payment_visibility_fixture.sql | sql >"$work/seed" 2>&1 || { cat "$work/seed" >&2; exit 1; }
  for outcome in COMMIT ROLLBACK; do
    case "$outcome" in
      COMMIT) expected_cash=17; expected_payments=1 ;;
      ROLLBACK) expected_cash=5; expected_payments=0 ;;
    esac
    scope="$(sql -qAt <<'SQL'
SET ROLE service_role;
SELECT t.id AS tenant,s.id AS site,u.id AS actor,a.id AS account,b.id AS subscriber
FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
JOIN public.company_accounts a ON a.tenant_id=t.id AND a.name='CB-A receipt cash'
JOIN public.subscribers b ON b.tenant_id=t.id AND b.site_id=s.id AND b.phone='0000000122'
JOIN public.users u ON u.email='cba-collector-race@example.invalid'
WHERE t.slug='cba-collector-race-fixture' \gset
SELECT session_id FROM public.powerhub_open_collector_session(:tenant,:site,:actor,5,'Disposable collector concurrency') \gset
SELECT :tenant,:site,:actor,:account,:subscriber,:session_id;
SQL
    )"
    [[ "$scope" =~ ^[0-9]+\|[0-9]+\|[0-9]+\|[0-9]+\|[0-9]+\|[0-9]+$ ]]
    IFS='|' read -r tenant site actor account subscriber session_id <<<"$scope"
    sql -qAt >"$work/writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL statement_timeout='28s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_collector_receipt';
SELECT payment_id FROM public.powerhub_create_payment($tenant,$site,$actor,$subscriber,NULL,
 'CBA-COLLECTOR-RACE-$outcome',12,'cash',$account,NULL,NULL,NULL,NULL,NULL,$session_id,gen_random_uuid());
SELECT pg_sleep(10);
$outcome;
SQL
    writer=$!
    ready=false
    for _ in $(seq 1 55); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
        AND application_name='cba_collector_receipt' AND wait_event='PgSleep')" </dev/null)" == t ]]; then ready=true; break; fi
      kill -0 "$writer" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$ready" == true ]] || { cat "$work/writer" >&2; exit 1; }
    sql -qAt >"$work/closer" 2>&1 <<SQL &
BEGIN;
SET LOCAL statement_timeout='28s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_collector_close';
SELECT expected_cash=$expected_cash AND variance_amount=0 FROM public.powerhub_close_collector_session(
 $tenant,$site,$actor,$session_id,$expected_cash,NULL,false);
COMMIT;
SQL
    closer=$!
    blocked=false
    for _ in $(seq 1 55); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity c JOIN pg_stat_activity w
        ON w.pid=ANY(pg_blocking_pids(c.pid))
        WHERE c.datname=current_database() AND w.datname=current_database()
          AND c.application_name='cba_collector_close' AND w.application_name='cba_collector_receipt'
          AND c.wait_event_type='Lock')" </dev/null)" == t ]]; then blocked=true; break; fi
      kill -0 "$closer" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$blocked" == true ]] || { echo 'Collector close was not observed waiting on the receipt' >&2; cat "$work/closer" >&2; exit 1; }
    wait "$writer" || { cat "$work/writer" >&2; exit 1; }; writer=
    [[ "$(cat "$work/writer")" =~ ^[1-9][0-9]*$ ]] || { cat "$work/writer" >&2; exit 1; }
    wait "$closer" || { cat "$work/closer" >&2; exit 1; }; closer=
    [[ "$(cat "$work/closer")" == t ]]
    [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM public.collector_sessions
       WHERE id=$session_id AND tenant_id=$tenant AND site_id=$site AND status='closed'
         AND expected_cash=$expected_cash AND declared_cash=$expected_cash AND variance_amount=0)
       AND (SELECT count(*) FROM public.payments WHERE tenant_id=$tenant AND site_id=$site
         AND collector_session_id=$session_id)=$expected_payments
       AND (SELECT count(*) FROM public.payments WHERE tenant_id=$tenant AND site_id=$site
         AND collector_session_id=$session_id AND status='completed' AND amount=12)=$expected_payments
       AND NOT EXISTS(SELECT 1 FROM public.notification_messages WHERE tenant_id=$tenant)" </dev/null)" == t ]]
    if [[ "$outcome" == COMMIT ]]; then
      echo 'PR359_CBA_RESTORED_COLLECTOR_COMMIT_ORDER_PASS; normal receipt committed first; one payment; close includes receipt; no messages'
    else
      echo 'PR359_CBA_RESTORED_COLLECTOR_ROLLBACK_ORDER_PASS; close waited for receipt rollback; zero persisted payments; opening cash only; no messages'
    fi
  done
)
