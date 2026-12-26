#!/usr/bin/env bash
# Run against the restored disposable candidate only. Never use hosted SQL.
cba_settlement_source_race() (
  set -euo pipefail
  [[ "$kind" == historical-candidate && "$clone" == pr359_runtime_integration_test ]]
  [[ "$GITHUB_ACTIONS" == true && "$GITHUB_REF" == refs/heads/test/cba-runtime-integration-20261207 ]]
  work="$(mktemp -d)"
  holder= writer=
  trap ': >"$work/abort"; for pid in "$holder" "$writer"; do if [[ -n "$pid" ]]; then wait "$pid" || :; fi; done; rm -rf "$work"' EXIT
  scope="$(sql -qAt <<'SQL'
BEGIN;
DO $guard$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR pg_is_in_recovery() THEN RAISE EXCEPTION 'CB_A_SETTLEMENT_RACE_DISPOSABLE_ONLY'; END IF;
END $guard$;
WITH u AS (
 INSERT INTO auth.users(id,email,aud,role)
 VALUES(gen_random_uuid(),'cba-settlement-race-reviewer@example.invalid','authenticated','authenticated')
 RETURNING id,email
)
INSERT INTO public.users(auth_user_id,email,name,role,account_status)
SELECT id,email,'CB-A settlement reviewer','user','active' FROM u ON CONFLICT(auth_user_id) DO NOTHING;
INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status)
-- Tenant membership and site staff roles use different enums.
SELECT t.id,u.id,'member',true,'active' FROM public.tenants t CROSS JOIN public.users u
WHERE t.slug='cba-a2-vis-fixture' AND u.email='cba-settlement-race-reviewer@example.invalid';
INSERT INTO public.staff_profiles(tenant_id,site_id,user_id,role,is_active)
SELECT t.id,s.id,u.id,'accountant',true FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
CROSS JOIN public.users u WHERE t.slug='cba-a2-vis-fixture' AND u.email='cba-settlement-race-reviewer@example.invalid';
SET LOCAL ROLE service_role;
SELECT t.id AS tenant,s.id AS site,p.id AS payment,
 (SELECT id FROM public.users WHERE email='cba-a2-vis@example.invalid') AS maker,
 (SELECT id FROM public.users WHERE email='cba-settlement-race-reviewer@example.invalid') AS reviewer
FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
JOIN public.payments p ON p.tenant_id=t.id AND p.site_id=s.id
WHERE t.slug='cba-a2-vis-fixture' AND p.payment_no='CBA-VIS-FIRST' AND p.status='completed'
\gset
SELECT id AS subscriber FROM public.subscribers
WHERE tenant_id=:tenant AND site_id=:site AND phone='0000000122' \gset
SELECT id AS cash_account FROM public.company_accounts WHERE tenant_id=:tenant AND name='CB-A receipt cash' \gset
INSERT INTO public.invoices(tenant_id,site_id,subscriber_id,invoice_no,billing_period,due_date,
 previous_reading,current_reading,consumption_kwh,price_per_kwh,total_amount,paid_amount,balance_due,status,created_by_user_id)
VALUES(:tenant,:site,:subscriber,'CBA-EXCEPTIONAL-INVOICE',to_char(now(),'YYYY-MM'),
 now()+interval '2 hours',0,14,14,1,14,0,14,'issued',:maker)
RETURNING id AS invoice \gset
SELECT expense_id AS expense FROM public.powerhub_create_expense_with_account_idempotent(
 :tenant,:site,:maker,NULL,:cash_account,'other','Disposable locked expense',1,'CBA-LOCK-EXP',gen_random_uuid()) \gset
SELECT settlement_id FROM public.powerhub_create_financial_settlement(
 :tenant,:site,:maker,now()-interval '1 day',now()+interval '1 day',74,'Disposable source settlement race')
\gset
SELECT settlement_id FROM public.powerhub_set_financial_settlement_status(:tenant,:site,:maker,:settlement_id,'submitted')
\gset
SELECT settlement_id FROM public.powerhub_set_financial_settlement_status(:tenant,:site,:reviewer,:settlement_id,'approved')
\gset
SELECT :tenant,:site,:settlement_id,:reviewer,:payment,:invoice,:expense;
COMMIT;
SQL
)"
  [[ "$scope" =~ ^[0-9]+(\|[0-9]+){6}$ ]]
  IFS='|' read -r tenant site settlement reviewer payment invoice expense <<<"$scope"
  snapshot() {
    sql -qAt -c "SELECT s.status,(SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=$tenant
     AND a.site_id=$site AND a.entity_type='financial_settlement' AND a.entity_id=s.id::text),
     extract(epoch FROM p.paid_at),s.locked_at IS NOT NULL
     FROM public.financial_settlements s JOIN public.payments p USING(tenant_id,site_id)
     WHERE s.id=$settlement AND p.id=$payment AND s.tenant_id=$tenant AND s.site_id=$site;" </dev/null
  }
  before="$(snapshot)"
  [[ "$before" =~ ^approved\|3\|([0-9.]+)\|f$ ]]
  paid_at="${BASH_REMATCH[1]}"
  await_holder_ready() {
    ready=false
    for i in $(seq 1 60); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
       AND application_name='cba_settlement_race_holder' AND state='idle in transaction' AND wait_event='ClientRead');" </dev/null)" == t ]]; then
        ready=true; break
      fi
      kill -0 "$holder" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$ready" == true ]] || { cat "$work/holder" >&2; exit 1; }
  }
  await_exact_site_block() {
    blocked=false
    for i in $(seq 1 60); do
      if [[ "$(sql -qAt -c "WITH k AS (
       SELECT hashtextextended('powerhub-financial-settlement-site:$tenant:$site',0) AS key
      ) SELECT EXISTS(SELECT 1 FROM pg_stat_activity w
       JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
       JOIN pg_locks l ON l.pid=w.pid AND NOT l.granted AND l.locktype='advisory'
       CROSS JOIN k
       WHERE w.datname=current_database() AND h.datname=current_database()
         AND w.application_name='cba_settlement_race_writer' AND h.application_name='cba_settlement_race_holder'
         AND l.objsubid=1 AND l.classid::bigint=((k.key >> 32) & 4294967295)
         AND l.objid::bigint=(k.key & 4294967295));" </dev/null)" == t ]]; then
        blocked=true; break
      fi
      kill -0 "$writer" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$blocked" == true ]] || { cat "$work/writer" >&2; echo CB_A_SETTLEMENT_SITE_LOCK_WAIT_NOT_OBSERVED >&2; exit 1; }
  }
  # Observe the actual lock granted by the restored BEFORE trigger, not
  # merely success of the close RPC or an identical key in test SQL.
  await_guard_namespace_held() {
    sql -qAt <<SQL
BEGIN;
SET LOCAL lock_timeout='1s';
WITH k AS (SELECT (($site::bigint >> 32)-2147483648)::integer AS hi,
                  (($site::bigint & 4294967295)-2147483648)::integer AS lo)
SELECT EXISTS(
  SELECT 1 FROM pg_stat_activity a JOIN pg_locks l ON l.pid=a.pid CROSS JOIN k
   WHERE a.datname=current_database() AND a.application_name='cba_settlement_race_holder'
     AND l.locktype='advisory' AND l.mode='ExclusiveLock' AND l.granted AND l.objsubid=2
     AND l.classid::bigint=(k.hi::bigint & 4294967295)
     AND l.objid::bigint=(k.lo::bigint & 4294967295)
);
SELECT pg_try_advisory_xact_lock((($site::bigint >> 32)-2147483648)::integer,
                                 (($site::bigint & 4294967295)-2147483648)::integer);
SELECT pg_try_advisory_xact_lock($site::bigint);
ROLLBACK;
SQL
  }
  assert_guard_namespace_released() {
    local acquired
    acquired="$(sql -qAt -c "SELECT pg_try_advisory_xact_lock(
      (($site::bigint >> 32)-2147483648)::integer,(($site::bigint & 4294967295)-2147483648)::integer);" </dev/null)"
    [[ "$acquired" == t ]] || { echo CB_A_SETTLEMENT_TRIGGER_LOCK_NOT_RELEASED >&2; exit 1; }
  }
  # Reverse acquisition: a payment edit commits first without changing its
  # amount. A competing close must recompute the row-level fingerprint
  # after the same wait, reject a stale snapshot, and emit no lock audit.
  rm -f "$work/release"
  cba_hold_until_observed "$work" COMMIT >"$work/holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL statement_timeout='30s';
SET LOCAL ROLE service_role;
UPDATE public.payments SET paid_at=paid_at+interval '1 second'
 WHERE id=$payment AND tenant_id=$tenant AND site_id=$site RETURNING id;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL application_name='cba_settlement_race_holder';
SQL
  holder=$!
  await_holder_ready
  sql -qAt -v VERBOSITY=verbose >"$work/writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL statement_timeout='30s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_settlement_race_writer';
SELECT settlement_id FROM public.powerhub_set_financial_settlement_status($tenant,$site,$reviewer,$settlement,'locked');
COMMIT;
SQL
  writer=$!
  await_exact_site_block
  [[ "$(snapshot)" == "$before" ]] || { echo CB_A_SETTLEMENT_SOURCE_FIRST_PRECOMMIT_SNAPSHOT >&2; exit 1; }
  : >"$work/release"
  if ! wait "$holder"; then holder=; cat "$work/holder" >&2; exit 1; fi
  holder=
  [[ "$(head -n1 "$work/holder")" == "$payment" ]]
  if wait "$writer"; then writer=; echo CB_A_SETTLEMENT_STALE_LOCK_COMMITTED >&2; exit 1; fi
  writer=
  grep -Eq 'ERROR: +P0001: SETTLEMENT_SOURCE_LEDGER_CHANGED$' "$work/writer" || { cat "$work/writer" >&2; exit 1; }
  source_changed="$(sql -qAt -c "SELECT extract(epoch FROM paid_at)=$paid_at::numeric+1
   FROM public.payments WHERE id=$payment AND tenant_id=$tenant AND site_id=$site;" </dev/null)"
  [[ "$source_changed" == t && "$(snapshot)" =~ ^approved\|3\|[0-9.]+\|f$ ]]
  reset_payment="$(sql -qAt <<SQL
BEGIN;
SET LOCAL ROLE service_role;
UPDATE public.payments SET paid_at=paid_at-interval '1 second'
 WHERE id=$payment AND tenant_id=$tenant AND site_id=$site
 AND extract(epoch FROM paid_at)=$paid_at::numeric+1 RETURNING id;
COMMIT;
SQL
)"
  [[ "$reset_payment" == "$payment" && "$(snapshot)" == "$before" ]]
  echo 'PR359_CBA_RESTORED_SETTLEMENT_SOURCE_FIRST_RACE_PASS exact_site_key=true committed_same_total_edit_invalidates_lock=true no_lock_audit=true source_reset=true'
  for outcome in ROLLBACK COMMIT; do
    echo "PR359_CBA_SETTLEMENT_RACE_BEGIN holder_outcome=$outcome"
    rm -f "$work/release"
    cba_hold_until_observed "$work" "$outcome" >"$work/holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL statement_timeout='30s';
SET LOCAL ROLE service_role;
SELECT settlement_id FROM public.powerhub_set_financial_settlement_status($tenant,$site,$reviewer,$settlement,'locked');
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL application_name='cba_settlement_race_holder';
SQL
    holder=$!
    await_holder_ready
    namespace_held="$(await_guard_namespace_held)"
    [[ "$namespace_held" == $'t\nf\nt' ]] || {
      printf 'CB_A_SETTLEMENT_TRIGGER_NAMESPACE_COLLISION evidence=%q\n' "$namespace_held" >&2
      exit 1
    }
    sql -qAt -v VERBOSITY=verbose >"$work/writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL statement_timeout='30s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_settlement_race_writer';
UPDATE public.payments SET paid_at=paid_at+interval '1 second'
 WHERE id=$payment AND tenant_id=$tenant AND site_id=$site RETURNING id;
ROLLBACK;
SQL
    writer=$!
    await_exact_site_block
    [[ "$(snapshot)" == "$before" ]] || { echo CB_A_SETTLEMENT_RACE_PRECOMMIT_SNAPSHOT >&2; exit 1; }
    : >"$work/release"
    if ! wait "$holder"; then holder=; cat "$work/holder" >&2; exit 1; fi
    holder=
    [[ "$(head -n1 "$work/holder")" == "$settlement" ]]
    if [[ "$outcome" == ROLLBACK ]]; then
      if ! wait "$writer"; then writer=; cat "$work/writer" >&2; exit 1; fi
      [[ "$(cat "$work/writer")" == "$payment" ]]
      [[ "$(snapshot)" == "$before" ]] || { echo CB_A_SETTLEMENT_RACE_ROLLBACK_SNAPSHOT >&2; exit 1; }
    else
      if wait "$writer"; then writer=; echo CB_A_SETTLEMENT_LOCKED_WRITER_COMMITTED >&2; exit 1; fi
      grep -Eq 'ERROR: +P0001: FINANCIAL_PERIOD_LOCKED$' "$work/writer" || { cat "$work/writer" >&2; exit 1; }
      [[ "$(snapshot)" == "locked|4|$paid_at|t" ]] || { echo CB_A_SETTLEMENT_RACE_COMMIT_SNAPSHOT >&2; exit 1; }
    fi
    writer=
    assert_guard_namespace_released
    echo "PR359_CBA_SETTLEMENT_RACE_CASE_PASS holder_outcome=$outcome"
  done
  echo 'PR359_CBA_RESTORED_SETTLEMENT_GUARD_NAMESPACE_PASS trigger_key_held=true same_key_denied=true same_value_bigint_allowed=true releases_after_commit_and_rollback=true'
  echo 'PR359_CBA_RESTORED_SETTLEMENT_SOURCE_RACE_PASS exact_site_key=true lock_commit_denies_writer=true lock_rollback_releases_writer=true payment_unchanged=true'
  # All three real rows existed before the normal maker/reviewer close.
  # Test both an unrelated legacy raw key and the applicable scoped row lock.
  exceptional_snapshot() {
    sql -qAt -c "SELECT jsonb_build_array(to_jsonb(p),
      (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=p.tenant_id AND a.site_id=p.site_id
        AND a.entity_type='$entity' AND a.entity_id=p.id::text AND a.action='exceptional_edit_locked'),
      (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 e WHERE e.tenant_id=p.tenant_id),
      (SELECT count(*) FROM public.notification_messages n WHERE n.tenant_id=p.tenant_id),
      (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.account_transactions a WHERE a.tenant_id=p.tenant_id),
      (SELECT to_jsonb(f) FROM public.financial_settlements f WHERE f.id=$settlement))
      FROM public.$relation p WHERE p.tenant_id=$tenant AND p.site_id=$site AND p.id=$entity_id" </dev/null
  }
  exceptional_actor="$(sql -qAt -c "SELECT id FROM public.users WHERE email='cba-a2-vis@example.invalid'" </dev/null)"
  [[ "$exceptional_actor" =~ ^[1-9][0-9]*$ ]]
  for entity in payment invoice expense; do
    category_guard=
    case "$entity" in
      payment) relation=payments; entity_id="$payment"; fields="NULL,'CBA-EXCEPTIONAL-PROOF',NULL,NULL"; changed=reference_no
        value="after_data->>'reference_no'='CBA-EXCEPTIONAL-PROOF'" ;;
      invoice) relation=invoices; entity_id="$invoice"; fields="NULL,NULL,now()+interval '3 hours',NULL"; changed=due_date
        value="(after_data->>'due_date')::timestamptz=now()+interval '3 hours'" ;;
      expense) relation=expenses; entity_id="$expense"; fields="'Disposable corrected expense',NULL,NULL,NULL"; changed=description
        value="after_data->>'description'='Disposable corrected expense'"
        category_guard="DO \$category\$
BEGIN
  PERFORM public.powerhub_exceptional_locked_edit($tenant,$site,$exceptional_actor,'expense',$expense,
    'Disposable locked category proof',NULL,NULL,NULL,'fuel');
  RAISE EXCEPTION 'CB_A_EXCEPTIONAL_CATEGORY_GUARD_BYPASSED';
EXCEPTION WHEN raise_exception THEN
  IF SQLERRM<>'FINANCIAL_PERIOD_LOCKED' THEN RAISE; END IF;
END \$category\$;" ;;
    esac
    exceptional_before="$(exceptional_snapshot)"
    [[ -n "$exceptional_before" ]]
    for exceptional_blocker in raw row; do
      echo "PR359_CBA_EXCEPTIONAL_EDIT_CASE_BEGIN entity=$entity blocker=$exceptional_blocker"
      if [[ "$exceptional_blocker" == raw ]]; then
        blocker_sql="SELECT pg_advisory_xact_lock($entity_id::bigint)"
      else
        blocker_sql="SELECT id FROM public.$relation WHERE tenant_id=$tenant AND site_id=$site AND id=$entity_id FOR UPDATE"
      fi
      rm -f "$work/release"
      cba_hold_until_observed "$work" ROLLBACK >"$work/holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL statement_timeout='16s';
$blocker_sql;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL application_name='cba_settlement_race_holder';
SQL
      holder=$!
      await_holder_ready
      sql -qAt >"$work/writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_exceptional_edit_writer';
SET LOCAL statement_timeout='16s';
SET LOCAL lock_timeout='$( [[ "$exceptional_blocker" == raw ]] && echo 2s || echo 12s )';
SELECT before_data->>'id'='$entity_id' AND after_data->>'id'='$entity_id'
       AND ($value) AND before_data->'$changed' IS DISTINCT FROM after_data->'$changed'
       AND (before_data-'$changed'-'updated_at')=(after_data-'$changed'-'updated_at')
FROM public.powerhub_exceptional_locked_edit($tenant,$site,$exceptional_actor,'$entity',$entity_id,
 'Disposable locked metadata correction',$fields);
SELECT count(*)=1 FROM public.audit_logs
WHERE tenant_id=$tenant AND site_id=$site AND entity_type='$entity' AND entity_id='$entity_id'
  AND action='exceptional_edit_locked' AND metadata->>'settlementId'='$settlement';
DO \$deny\$
BEGIN
  PERFORM public.powerhub_exceptional_locked_edit($tenant,-1,$exceptional_actor,'$entity',$entity_id,
    'Disposable wrong scope proof',$fields);
  RAISE EXCEPTION 'CB_A_EXCEPTIONAL_WRONG_SCOPE_ALLOWED';
EXCEPTION WHEN raise_exception THEN
  IF SQLERRM<>'EXCEPTIONAL_ENTITY_OUT_OF_SCOPE' THEN RAISE; END IF;
END \$deny\$;
$category_guard
ROLLBACK;
SQL
      writer=$!
      if [[ "$exceptional_blocker" == raw ]]; then
        wait "$writer" || { cat "$work/writer" >&2; exit 1; }; writer=
        await_holder_ready
      else
        blocked=false
        for _ in $(seq 1 45); do
          if [[ "$(sql -qAt -c "SELECT EXISTS(
            SELECT 1 FROM pg_stat_activity w JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
            WHERE w.datname=current_database() AND h.datname=current_database()
              AND w.application_name='cba_exceptional_edit_writer' AND h.application_name='cba_settlement_race_holder'
              AND w.wait_event_type='Lock' AND h.state='idle in transaction' AND h.wait_event='ClientRead'
              AND w.wait_event<>'advisory' AND NOT EXISTS(SELECT 1 FROM pg_locks l
                WHERE l.pid=w.pid AND l.locktype='advisory' AND l.objsubid=1
                 AND l.classid::bigint=($entity_id::bigint>>32) AND l.objid::bigint=($entity_id::bigint&4294967295)))" </dev/null)" == t ]]; then blocked=true; break; fi
          kill -0 "$writer" 2>/dev/null || break
          sleep .1
        done
        [[ "$blocked" == true ]] || { cat "$work/writer" >&2; echo CB_A_EXCEPTIONAL_LOCK_WAIT_NOT_OBSERVED >&2; exit 1; }
      fi
      [[ "$(exceptional_snapshot)" == "$exceptional_before" ]]
      : >"$work/release"
      if ! wait "$holder"; then holder=; cat "$work/holder" >&2; exit 1; fi
      holder=
      if [[ -n "$writer" ]]; then
        if ! wait "$writer"; then writer=; cat "$work/writer" >&2; exit 1; fi
        writer=
      fi
      [[ "$(cat "$work/writer")" == $'t\nt' && "$(exceptional_snapshot)" == "$exceptional_before" ]] || {
        cat "$work/writer" >&2; echo "CB_A_EXCEPTIONAL_EDIT_SNAPSHOT_DRIFT entity=$entity" >&2; exit 1;
      }
    done
    echo "PR359_CBA_RESTORED_EXCEPTIONAL_SCOPED_ROW_PASS entity=$entity equal_raw_key_ignored=true exact_row_blocker=true wrong_scope_denied=true audit_rolled_back=true ledger_and_queue_unchanged=true global_order_approved=false"
  done
  echo 'PR359_CBA_RESTORED_EXCEPTIONAL_EDIT_COHORT_PASS scoped_paths=3 category_guard_preserved=true global_order_approved=false'
)
