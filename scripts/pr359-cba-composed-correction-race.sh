#!/usr/bin/env bash
# Two-session correction approval race. Disposable candidate only; no delivery.
cba_correction_race() (
  set -euo pipefail
  [[ "$kind" == historical-candidate && "$clone" == pr359_runtime_integration_test ]] || exit 2
  [[ "$GITHUB_ACTIONS" == true && "$GITHUB_REF" == refs/heads/test/cba-runtime-integration-20261207 ]] || exit 2
  work="$(mktemp -d)"
  first_pid= second_pid=
  trap 'if [[ -n "$first_pid" ]]; then wait "$first_pid" || :; fi; if [[ -n "$second_pid" ]]; then wait "$second_pid" || :; fi; rm -rf "$work"' EXIT
  sql < supabase/tests/pr359_cba_composed_correction_race_fixture.sql || exit 1
  for mode in COMMIT ROLLBACK; do
    if [[ "$mode" == COMMIT ]]; then suffix=931; else suffix=932; fi
    op="cba00000-0000-4000-8000-000000000$suffix"
    approve() {
      local role="$1" expect="$2"
      cat <<SQL
SET LOCAL ROLE service_role;
DO \$approve\$
DECLARE tenant bigint; site bigint; checker bigint; result jsonb;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role' THEN RAISE EXCEPTION 'disposable correction race only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-correction-race-fixture';
 SELECT id INTO STRICT checker FROM public.users WHERE email='cba-correction-race-checker@example.invalid';
 result:=public.powerhub_cba_deposit_receipt_correction_approve(tenant,site,'$op'::uuid,checker);
 IF result->>'status' IS DISTINCT FROM 'compensated' OR (result->>'replayed')::boolean IS DISTINCT FROM $expect
 THEN RAISE EXCEPTION 'CB_A_CORRECTION_RACE_RESULT $role'; END IF;
END \$approve\$;
SQL
    }
    {
      printf '%s\n' 'BEGIN;' "SET LOCAL statement_timeout='40s';"
      approve first false
      printf '%s\n' "SET LOCAL application_name='cba_correction_first';" 'SELECT pg_sleep(12);' "$mode;"
    } | sql -qAt >"$work/first" 2>&1 &
    first_pid=$!
    ready=false
    for i in $(seq 1 100); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_correction_first' AND state='active' AND wait_event='PgSleep');" </dev/null)" == t ]]; then ready=true; break; fi
      if ! kill -0 "$first_pid" 2>/dev/null; then cat "$work/first" >&2; exit 1; fi
      sleep 0.1
    done
    [[ "$ready" == true ]] || { echo PR359_CBA_CORRECTION_FIRST_NOT_READY >&2; exit 1; }
    # The uncommitted correction, journal and payout must all be invisible.
    observed="$(sql -qAt -c "SELECT count(*) FROM public.financial_deposit_receipt_corrections_cba WHERE operation_id='$op'::uuid AND approved_by IS NOT NULL;" </dev/null)"
    [[ "$observed" == 0 ]] || { echo PR359_CBA_CORRECTION_PRECOMMIT_VISIBLE >&2; exit 1; }
    expect=false
    if [[ "$mode" == COMMIT ]]; then expect=true; fi
    {
      printf '%s\n' 'BEGIN;' "SET LOCAL statement_timeout='45s';" "SET LOCAL application_name='cba_correction_second';"
      approve second "$expect"
      printf '%s\n' 'COMMIT;'
    } | sql -qAt >"$work/second" 2>&1 &
    second_pid=$!
    blocked=false
    for i in $(seq 1 100); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity a JOIN pg_stat_activity b ON b.pid=ANY(pg_blocking_pids(a.pid)) WHERE a.datname=current_database() AND b.datname=current_database() AND a.application_name='cba_correction_second' AND b.application_name='cba_correction_first' AND a.wait_event_type='Lock' AND a.wait_event='advisory');" </dev/null)" == t ]]; then blocked=true; break; fi
      if ! kill -0 "$second_pid" 2>/dev/null; then cat "$work/second" >&2; exit 1; fi
      sleep 0.1
    done
    [[ "$blocked" == true ]] || { echo PR359_CBA_CORRECTION_BLOCK_NOT_OBSERVED >&2; exit 1; }
    if ! wait "$first_pid"; then first_pid=; cat "$work/first" >&2; exit 1; fi
    first_pid=
    if ! wait "$second_pid"; then second_pid=; cat "$work/second" >&2; exit 1; fi
    second_pid=
    echo "PR359_CBA_CORRECTION_RACE_${mode}_PASS"
  done
  sql <<'SQL'
BEGIN;
SET LOCAL ROLE service_role;
DO $reconcile$
DECLARE tenant bigint; site bigint; report jsonb;
BEGIN
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-correction-race-fixture';
 report:=public.powerhub_financial_gl_subledger_reconciliation(tenant,site,to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM'));
 IF (report->'securityDepositAccounting'->>'candidateNumericallyMatched')::boolean IS DISTINCT FROM true
 OR (report->'securityDepositAccounting'->>'ledgerNet')::numeric IS DISTINCT FROM 0::numeric
 OR (report->'securityDepositAccounting'->>'glLiabilityNet')::numeric IS DISTINCT FROM 0::numeric
 OR (SELECT count(*) FROM public.financial_deposit_receipt_corrections_cba c WHERE c.tenant_id=tenant AND c.site_id=site AND c.approved_by IS NOT NULL)<>2
 OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant AND p.site_id=site)<>4
 OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.site_id=site)<>4
 OR (SELECT count(*) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant AND l.site_id=site AND l.balance_type='security_deposit')<>4
 OR (SELECT count(*) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant AND e.site_id=site AND e.source_type='payment')<>4
 OR (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 e WHERE e.tenant_id=tenant AND e.site_id=site)<>2
 OR (SELECT count(*) FROM public.powerhub_payment_completion_targets_v2 e WHERE e.tenant_id=tenant AND e.site_id=site)<>2
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_events_v2 e JOIN public.payments p ON p.id=e.payment_id
    WHERE e.tenant_id=tenant AND e.site_id=site AND p.payment_purpose='security_deposit_refund')
 OR EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.tenant_id=tenant)
 THEN RAISE EXCEPTION 'CB_A_CORRECTION_RACE_FINAL_RECONCILIATION'; END IF;
 RAISE NOTICE 'PR359_CBA_CORRECTION_RACE_FINAL_RECONCILIATION_PASS; commit/replay and rollback/retry; source/cash/GL exact; no delivery';
END $reconcile$;
ROLLBACK;
SQL
)
