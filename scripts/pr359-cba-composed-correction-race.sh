#!/usr/bin/env bash
# Two-session correction approval race. Disposable candidate only; no delivery.
cba_correction_race() (
  set -euo pipefail
  [[ "$kind" == historical-candidate && "$clone" == pr359_runtime_integration_test ]] || exit 2
  [[ "$GITHUB_ACTIONS" == true && "$GITHUB_REF" == refs/heads/test/cba-runtime-integration-20261207 ]] || exit 2
  work="$(mktemp -d)"
  first_pid= second_pid=
  trap ': >"$work/abort"; if [[ -n "$first_pid" ]]; then wait "$first_pid" || :; fi; if [[ -n "$second_pid" ]]; then wait "$second_pid" || :; fi; rm -rf "$work"' EXIT
  sql < supabase/tests/pr359_cba_composed_correction_race_fixture.sql || exit 1
  if [[ "${1:-}" == independent-account-boundary ]]; then cba_deposit_approval_account_period_witness "$work"; fi
  for family in receipt recovery application; do
  case "$family" in
    receipt) first_suffix=931; rpc=powerhub_cba_deposit_receipt_correction_approve; result_status=compensated
      observation="public.financial_deposit_receipt_corrections_cba WHERE operation_id="; observed_predicate=" AND approved_by IS NOT NULL";;
    recovery) first_suffix=933; rpc=powerhub_cba_deposit_refund_recovery_approve; result_status=recovered
      observation="public.financial_deposit_refund_recoveries_cba WHERE operation_id="; observed_predicate=" AND approved_by IS NOT NULL";;
    application) first_suffix=935; rpc=powerhub_cba_deposit_application_correction_approve; result_status=corrected
      observation="public.financial_deposit_application_executions_cba WHERE operation_id="; observed_predicate="";;
  esac
  for mode in COMMIT ROLLBACK; do
    suffix="$first_suffix"
    if [[ "$mode" == ROLLBACK ]]; then suffix="$((first_suffix+1))"; fi
    op="cba00000-0000-4000-8000-000000000$suffix"
    wait_condition=true
    if [[ "$mode" == COMMIT && "$family" != application ]]; then
      case "$family" in
        receipt) request_table=financial_deposit_receipt_corrections_cba;;
        recovery) request_table=financial_deposit_refund_recoveries_cba;;
      esac
      # Match the actual advisory keys from the installed older source. The
      # first approval owns all three; the replay waits on the older key
      # without holding today's period or the site lock.
      wait_condition="$(cat <<SQL
EXISTS (
 WITH keys AS (
  SELECT e.period AS source_period,to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM') AS current_period,
   hashtextextended('powerhub:accrual-period:'||c.tenant_id||':'||c.site_id||':'||e.period,0) AS prior_key,
   hashtextextended('powerhub:accrual-period:'||c.tenant_id||':'||c.site_id||':'||to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM'),0) AS current_key,
   hashtextextended('powerhub:gl-site:'||c.tenant_id||':'||c.site_id,0) AS site_key
  FROM public.$request_table c JOIN public.financial_gl_entries e ON e.id=c.original_gl_id
  WHERE c.operation_id='$op'::uuid
 ), scoped_locks AS (
  SELECT l.pid,l.granted,((l.classid::bigint<<32)|l.objid::bigint) AS key
  FROM pg_locks l
  WHERE l.locktype='advisory' AND l.objsubid=1 AND l.database=(SELECT oid FROM pg_database WHERE datname=current_database())
    AND l.pid IN (a.pid,b.pid)
 )
 SELECT 1 FROM keys k WHERE k.source_period<k.current_period
 AND (SELECT count(DISTINCT l.key) FROM scoped_locks l WHERE l.pid=b.pid AND l.granted
      AND l.key IN (k.prior_key,k.current_key,k.site_key))=3
 AND EXISTS(SELECT 1 FROM scoped_locks l WHERE l.pid=a.pid AND NOT l.granted AND l.key=k.prior_key)
 AND NOT EXISTS(SELECT 1 FROM scoped_locks l WHERE l.pid=a.pid AND l.granted AND l.key IN (k.current_key,k.site_key))
)
SQL
)"
    fi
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
 result:=public.$rpc(tenant,site,'$op'::uuid,checker);
 IF result->>'status' IS DISTINCT FROM '$result_status' OR (result->>'replayed')::boolean IS DISTINCT FROM $expect
 THEN RAISE EXCEPTION 'CB_A_CORRECTION_RACE_RESULT $role'; END IF;
END \$approve\$;
SQL
    }
    rm -f "$work/release"
    {
      printf '%s\n' 'BEGIN;' "SET LOCAL statement_timeout='40s';"
      approve first false
      printf '%s\n' "SET LOCAL idle_in_transaction_session_timeout='35s';" "SET LOCAL application_name='cba_correction_first';"
    } | cba_hold_until_observed "$work" "$mode" >"$work/first" 2>&1 &
    first_pid=$!
    ready=false
    for i in $(seq 1 100); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_correction_first' AND state='idle in transaction' AND wait_event='ClientRead');" </dev/null)" == t ]]; then ready=true; break; fi
      if ! kill -0 "$first_pid" 2>/dev/null; then cat "$work/first" >&2; exit 1; fi
      sleep 0.1
    done
    [[ "$ready" == true ]] || { echo PR359_CBA_CORRECTION_FIRST_NOT_READY >&2; exit 1; }
    # The uncommitted correction, journal and payout must all be invisible.
    observed="$(sql -qAt -c "SELECT count(*) FROM $observation'$op'::uuid$observed_predicate;" </dev/null)"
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
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity a JOIN pg_stat_activity b ON b.pid=ANY(pg_blocking_pids(a.pid)) WHERE a.datname=current_database() AND b.datname=current_database() AND a.application_name='cba_correction_second' AND b.application_name='cba_correction_first' AND a.wait_event_type='Lock' AND a.wait_event='advisory' AND ${wait_condition});" </dev/null)" == t ]]; then blocked=true; break; fi
      if ! kill -0 "$second_pid" 2>/dev/null; then cat "$work/second" >&2; exit 1; fi
      sleep 0.1
    done
    [[ "$blocked" == true ]] || { echo PR359_CBA_CORRECTION_BLOCK_NOT_OBSERVED >&2; exit 1; }
    : >"$work/release"
    if ! wait "$first_pid"; then first_pid=; cat "$work/first" >&2; exit 1; fi
    first_pid=
    if ! wait "$second_pid"; then second_pid=; cat "$work/second" >&2; exit 1; fi
    second_pid=
    if [[ "$wait_condition" != true ]]; then
      echo "PR359_CBA_CORRECTION_CROSS_PERIOD_${family^^}_PASS; live replay waited on source period before acquiring current period and GL site"
    fi
    echo "PR359_CBA_CORRECTION_RACE_${family^^}_${mode}_PASS"
    if [[ "$family" == receipt ]]; then echo "PR359_CBA_CORRECTION_RACE_${mode}_PASS"; fi
  done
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
 OR (report->'securityDepositAccounting'->>'ledgerNet')::numeric IS DISTINCT FROM 138::numeric
 OR (report->'securityDepositAccounting'->>'glLiabilityNet')::numeric IS DISTINCT FROM 138::numeric
 OR (SELECT count(*) FROM public.financial_deposit_receipt_corrections_cba c WHERE c.tenant_id=tenant AND c.site_id=site AND c.approved_by IS NOT NULL)<>2
 OR (SELECT count(*) FROM public.financial_deposit_refund_recoveries_cba c WHERE c.tenant_id=tenant AND c.site_id=site AND c.approved_by IS NOT NULL)<>2
 OR (SELECT count(*) FROM public.financial_deposit_application_executions_cba x
     JOIN public.financial_deposit_application_corrections_cba c ON c.operation_id=x.operation_id
     WHERE c.tenant_id=tenant AND c.site_id=site)<>2
 OR (SELECT count(*) FROM public.financial_deposit_application_lot_restorations_cba c WHERE c.tenant_id=tenant AND c.site_id=site)<>2
 OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=tenant AND p.site_id=site)<>12
 OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=tenant AND t.site_id=site)<>12
 OR (SELECT count(*) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=tenant AND l.site_id=site AND l.balance_type='security_deposit')<>16
 OR (SELECT count(*) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant AND e.site_id=site AND e.source_type='payment')<>12
 OR (SELECT count(*) FROM public.financial_gl_entries e WHERE e.tenant_id=tenant AND e.site_id=site AND e.source_type='deposit_application_reversal')<>2
 OR (SELECT count(*) FROM public.invoices i WHERE i.tenant_id=tenant AND i.site_id=site AND i.balance_due=80 AND i.credit_applied_amount=0 AND i.paid_amount=0)<>2
 OR (public.powerhub_financial_gl_source_integrity(tenant,site,to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM'))->>'isClean')::boolean IS DISTINCT FROM true
 OR (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 e WHERE e.tenant_id=tenant AND e.site_id=site)<>8
 OR (SELECT count(*) FROM public.powerhub_payment_completion_targets_v2 e WHERE e.tenant_id=tenant AND e.site_id=site)<>8
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_events_v2 e JOIN public.payments p ON p.id=e.payment_id
    WHERE e.tenant_id=tenant AND e.site_id=site AND p.payment_purpose='security_deposit_refund')
 OR EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.tenant_id=tenant)
 THEN RAISE EXCEPTION 'CB_A_CORRECTION_RACE_FINAL_RECONCILIATION'; END IF;
 RAISE NOTICE 'PR359_CBA_CORRECTION_RACE_FINAL_RECONCILIATION_PASS; three correction families; six commit/replay and rollback/retry pairs; liability 138; source/cash/GL exact; no delivery';
END $reconcile$;
ROLLBACK;
SQL
)

# All three real request RPCs reference a previously committed journal.
# Observe compatible/non-compatible parent row locks without approving a
# correction or changing a journal, and leave the fixture for HTTP tests.
cba_deposit_request_gl_fk_boundary() (
  set -euo pipefail
  [[ "$kind" == historical-candidate && "$clone" == pr359_runtime_integration_test ]]
  [[ "$GITHUB_ACTIONS" == true && "$GITHUB_REF" == refs/heads/test/cba-runtime-integration-20261207 ]]
  [[ "$(sql -qAt -c "SELECT current_database()='pr359_runtime_integration_test' AND current_user='postgres' AND current_setting('cron.launch_active_jobs',true)='off' AND NOT pg_is_in_recovery()" </dev/null)" == t ]]
  local tenant site maker checker other_site receipt refund adjustment
  IFS='|' read -r tenant site maker checker other_site <<<"$1"
  IFS='|' read -r receipt refund adjustment <<<"$2"
  for id in "$tenant" "$site" "$maker" "$receipt" "$refund" "$adjustment"; do [[ "$id" =~ ^[1-9][0-9]*$ ]]; done
  local work first_pid="" second_pid=""
  work="$(mktemp -d)"
  trap ': >"$work/abort"; for pid in "$first_pid" "$second_pid"; do if [[ -n "$pid" ]]; then wait "$pid" || :; fi; done; rm -rf "$work"' EXIT
  for family in receipt recovery application; do
    case "$family" in
      receipt) source_id="$receipt"; source_type=payment; tag=deposit-correction
        table=financial_deposit_receipt_corrections_cba; rpc=powerhub_cba_deposit_receipt_correction_request; reference=",'GL-FK-RECEIPT-TEST'";;
      recovery) source_id="$refund"; source_type=payment; tag=deposit-recovery
        table=financial_deposit_refund_recoveries_cba; rpc=powerhub_cba_deposit_refund_recovery_request; reference=",'GL-FK-RECOVERY-TEST'";;
      application) source_id="$adjustment"; source_type=deposit_application; tag=application-correction
        table=financial_deposit_application_corrections_cba; rpc=powerhub_cba_deposit_application_correction_request; reference="";;
    esac
    gl="$(sql -qAt -c "SELECT id FROM public.financial_gl_entries
      WHERE tenant_id=$tenant AND site_id=$site AND source_type='$source_type' AND source_id='$source_id' AND source_revision=1" </dev/null)"
    [[ "$gl" =~ ^[1-9][0-9]*$ ]]
    [[ "$(sql -qAt -c "SELECT count(*)=1 FROM pg_constraint c
      JOIN pg_attribute a ON a.attrelid=c.conrelid AND a.attnum=ANY(c.conkey) AND a.attname='original_gl_id'
      JOIN pg_trigger g ON g.tgconstraint=c.oid AND g.tgrelid=c.conrelid AND (g.tgtype & 4)=4
      WHERE c.conrelid='public.$table'::regclass AND c.confrelid='public.financial_gl_entries'::regclass
       AND c.contype='f' AND c.convalidated AND NOT c.condeferrable AND g.tgisinternal AND g.tgenabled='O'" </dev/null)" == t ]]
    op="$(sql -qAt -c 'SELECT gen_random_uuid()' </dev/null)"
    [[ "$op" =~ ^[a-f0-9-]{36}$ ]]
    for mode in compatible exclusive; do
      strength="FOR NO KEY UPDATE"
      if [[ "$mode" == exclusive ]]; then strength="FOR UPDATE"; fi
      rm -f "$work/release"
      cba_hold_until_observed "$work" ROLLBACK >"$work/holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SELECT id FROM public.financial_gl_entries WHERE tenant_id=$tenant AND site_id=$site AND id=$gl $strength;
SET LOCAL application_name='cba_deposit_gl_parent';
SQL
      first_pid=$!
      ready=false
      for _ in $(seq 1 80); do
        if [[ "$(sql -qAt -c "SELECT count(*)=1 FROM pg_stat_activity WHERE datname=current_database()
          AND application_name='cba_deposit_gl_parent' AND state='idle in transaction' AND wait_event='ClientRead'" </dev/null)" == t ]]; then ready=true; break; fi
        kill -0 "$first_pid" 2>/dev/null || break
        sleep .1
      done
      [[ "$ready" == true ]] || { cat "$work/holder" >&2; exit 1; }
      sql -qAt >"$work/writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_deposit_gl_request';
SET LOCAL lock_timeout='15s';
SET LOCAL statement_timeout='20s';
SELECT r->>'status',r->>'replayed' FROM (SELECT public.$rpc($tenant,$site,$source_id,$maker,'$op'::uuid,
 'Disposable deposit correction GL reference test'$reference) AS r) q;
ROLLBACK;
SQL
      second_pid=$!
      if [[ "$mode" == compatible ]]; then
        wait "$second_pid" || { cat "$work/writer" >&2; exit 1; }; second_pid=""
        kill -0 "$first_pid"
      else
        blocked=false
        for _ in $(seq 1 80); do
          if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity w
           JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
           CROSS JOIN LATERAL (SELECT hashtextextended('powerhub:cba-$tag:$tenant:$site:$source_id',0) key) expected
           WHERE w.datname=current_database() AND h.datname=current_database()
            AND w.application_name='cba_deposit_gl_request' AND h.application_name='cba_deposit_gl_parent'
            AND w.wait_event_type='Lock' AND w.wait_event IN ('tuple','transactionid')
            AND EXISTS(SELECT 1 FROM pg_locks l WHERE l.pid=w.pid AND l.locktype='advisory'
              AND l.granted AND l.objsubid=1 AND l.classid::bigint=((expected.key>>32)&4294967295)
              AND l.objid::bigint=(expected.key&4294967295)))" </dev/null)" == t ]]; then blocked=true; break; fi
          kill -0 "$second_pid" 2>/dev/null || break
          sleep .1
        done
        [[ "$blocked" == true ]] || { echo "Deposit $family did not wait on the exact GL holder after taking the source lock" >&2; cat "$work/writer" >&2; exit 1; }
      fi
      : >"$work/release"
      wait "$first_pid" || { cat "$work/holder" >&2; exit 1; }; first_pid=""
      grep -Fxq "$gl" "$work/holder"
      if [[ -n "$second_pid" ]]; then wait "$second_pid" || { cat "$work/writer" >&2; exit 1; }; second_pid=""; fi
      grep -Fxq 'pending_review|false' "$work/writer"
      [[ "$(sql -qAt -c "SELECT count(*) FROM public.$table WHERE tenant_id=$tenant AND site_id=$site AND operation_id='$op'::uuid" </dev/null)" == 0 ]]
    done
  done
  echo 'PR359_CBA_DEPOSIT_REQUEST_GL_FK_BOUNDARY_PASS families=3 compatible_non_key_update=true exact_parent_blocker=true scoped_source_lock_first=true request_rows_after_rollback=0 global_order_approved=false'
)

# Exercise the fixed approval boundary and the unchanged expense prefix on
# the same fixture account without intentionally blocking both writers in a cycle.
cba_deposit_approval_account_period_witness() {
  local gate="$1" prefix='cba00000-0000-4000-8000-000000000'
  local tenant site account checker op scope mode current_month period_sql holder statement marker expected ready blocked
  scope="$(sql -qAt -c "SELECT c.tenant_id,c.site_id,a.account_id,
    (SELECT id FROM public.users WHERE email='cba-correction-race-checker@example.invalid')
    FROM public.financial_deposit_receipt_corrections_cba c JOIN public.account_transactions a
    ON a.tenant_id=c.tenant_id AND a.site_id=c.site_id AND a.related_payment_id=c.original_payment_id
    WHERE c.operation_id='${prefix}931'::uuid AND a.transaction_type='deposit'" </dev/null)"
  [[ "$scope" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|[1-9][0-9]*\|[1-9][0-9]*$ ]]
  IFS='|' read -r tenant site account checker <<<"$scope"
  [[ "$(sql -qAt -c "SELECT count(*)=1 FROM public.financial_deposit_refund_recoveries_cba c
    JOIN public.account_transactions a ON a.tenant_id=c.tenant_id AND a.site_id=c.site_id
     AND a.related_payment_id=c.refund_payment_id
    WHERE c.operation_id='${prefix}933'::uuid AND a.transaction_type='withdrawal'
      AND (c.tenant_id,c.site_id,a.account_id)=($tenant,$site,$account)" </dev/null)" == t ]]
  current_month="$(sql -qAt -c "SELECT to_char(clock_timestamp() AT TIME ZONE 'Asia/Gaza','YYYY-MM')" </dev/null)"
  [[ "$current_month" =~ ^[0-9]{4}-[0-9]{2}$ ]]
  period_sql="hashtextextended('powerhub:accrual-period:$tenant:$site:$current_month',0)"
  for mode in receipt recovery expense; do
    holder="SELECT id FROM public.company_accounts WHERE tenant_id=$tenant AND id=$account FOR UPDATE;"
    marker="t"
    case "$mode" in
      receipt)
        op="${prefix}931"
        statement="SELECT public.powerhub_cba_deposit_receipt_correction_approve($tenant,$site,'$op'::uuid,$checker)->>'status'='compensated';";;
      recovery)
        op="${prefix}933"
        statement="SELECT public.powerhub_cba_deposit_refund_recovery_approve($tenant,$site,'$op'::uuid,$checker)->>'status'='recovered';";;
      expense)
        holder="SELECT pg_advisory_xact_lock($period_sql);"
        statement="SELECT expense_id IS NOT NULL FROM public.powerhub_create_expense_with_account_idempotent(
         $tenant,$site,$checker,NULL,$account,'other','Disposable approval account period check',1,
         'CBA-DEPOSIT-PERIOD-PREFIX',gen_random_uuid());";;
    esac
    if [[ "$mode" != expense ]]; then
      # Capture only the exact retry signal from the approval. The statement
      # rolls back inside the exception block; the holder remains in place.
      statement="DO \$approve_busy\$
      BEGIN
        PERFORM (${statement%?});
        RAISE EXCEPTION 'CB_A_BUSY_ACCOUNT_APPROVAL_UNEXPECTEDLY_SUCCEEDED';
      EXCEPTION WHEN serialization_failure THEN
        IF SQLERRM<>'CBA_DEPOSIT_APPROVAL_ACCOUNT_BUSY' THEN RAISE; END IF;
        RAISE NOTICE 'PR359_CBA_APPROVAL_ACCOUNT_BUSY_RETRY';
      END \$approve_busy\$;"
      marker='PR359_CBA_APPROVAL_ACCOUNT_BUSY_RETRY'
    fi
    rm -f "$gate/release"
    cba_hold_until_observed "$gate" ROLLBACK >"$gate/approval-prefix-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
$holder
SET LOCAL application_name='cba_approval_prefix_holder';
SQL
    first_pid=$!
    ready=false
    for _ in $(seq 1 80); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
        AND application_name='cba_approval_prefix_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then ready=true; break; fi
      kill -0 "$first_pid" 2>/dev/null || break
      sleep .1
    done
    [[ "$ready" == true ]] || { cat "$gate/approval-prefix-holder" >&2; exit 1; }
    sql -qAt >"$gate/approval-prefix-writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_approval_prefix_writer';
SET LOCAL lock_timeout='15s';
SET LOCAL statement_timeout='25s';
$statement
ROLLBACK;
SQL
    second_pid=$!
    if [[ "$mode" != expense ]]; then
      wait "$second_pid" || { cat "$gate/approval-prefix-writer" >&2; exit 1; }; second_pid=
      kill -0 "$first_pid"
      grep -Fq "$marker" "$gate/approval-prefix-writer"
    else
    blocked=false
    for _ in $(seq 1 80); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity w
       JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
       JOIN pg_locks l ON l.pid=w.pid
       CROSS JOIN LATERAL (SELECT $period_sql key) p
       WHERE w.datname=current_database() AND h.datname=current_database() AND w.wait_event_type='Lock'
        AND w.application_name='cba_approval_prefix_writer' AND h.application_name='cba_approval_prefix_holder'
        AND l.locktype='advisory' AND l.objsubid=1 AND l.classid::bigint=((p.key>>32)&4294967295)
        AND l.objid::bigint=(p.key&4294967295) AND w.wait_event='advisory' AND NOT l.granted)" </dev/null)" == t ]]; then blocked=true; break; fi
      kill -0 "$second_pid" 2>/dev/null || break
      sleep .1
    done
    [[ "$blocked" == true ]] || { echo "Expected account/period prefix not observed: $mode" >&2; cat "$gate/approval-prefix-writer" >&2; exit 1; }
      # Only the expense writer can hold the account here; the period
      # holder acquired no row locks.
      sql -qAt <<SQL
DO \$account_prefix\$
BEGIN
 PERFORM 1 FROM public.company_accounts WHERE tenant_id=$tenant AND id=$account FOR UPDATE NOWAIT;
 RAISE EXCEPTION 'CB_A_EXPENSE_DID_NOT_HOLD_SHARED_FIXTURE_ACCOUNT';
EXCEPTION WHEN lock_not_available THEN NULL;
END \$account_prefix\$;
SQL
    fi
    : >"$gate/release"
    wait "$first_pid" || { cat "$gate/approval-prefix-holder" >&2; exit 1; }; first_pid=
    if [[ "$mode" == expense ]]; then
      wait "$second_pid" || { cat "$gate/approval-prefix-writer" >&2; exit 1; }; second_pid=
      grep -Fxq "$marker" "$gate/approval-prefix-writer"
    else
      grep -Fxq "$account" "$gate/approval-prefix-holder"
    fi
  done
  [[ "$(sql -qAt -c "SELECT
    (SELECT approved_by IS NULL FROM public.financial_deposit_receipt_corrections_cba WHERE operation_id='${prefix}931') AND
    (SELECT approved_by IS NULL FROM public.financial_deposit_refund_recoveries_cba WHERE operation_id='${prefix}933') AND
    NOT EXISTS(SELECT 1 FROM public.expenses WHERE tenant_id=$tenant AND site_id=$site AND reference_no='CBA-DEPOSIT-PERIOD-PREFIX')" </dev/null)" == t ]]
  echo 'PR359_CBA_DEPOSIT_APPROVAL_ACCOUNT_RETRY_BOUNDARY_PASS same_account=true busy_approvals_retried_cleanly=2 expense_prefix_preserved=true rolled_back=true deadlock_not_induced=true'
}
