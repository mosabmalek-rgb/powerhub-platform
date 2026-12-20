#!/usr/bin/env bash
# Run against the restored disposable candidate only. Never use hosted SQL.
cba_settlement_source_race() (
  set -euo pipefail
  [[ "$kind" == historical-candidate && "$clone" == pr359_runtime_integration_test ]]
  [[ "$GITHUB_ACTIONS" == true && "$GITHUB_REF" == refs/heads/test/cba-runtime-integration-20261207 ]]
  work="$(mktemp -d)"
  holder= writer=
  trap 'for pid in "$holder" "$writer"; do if [[ -n "$pid" ]]; then wait "$pid" || :; fi; done; rm -rf "$work"' EXIT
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
SELECT settlement_id FROM public.powerhub_create_financial_settlement(
 :tenant,:site,:maker,now()-interval '1 day',now()+interval '1 day',75,'Disposable source settlement race')
\gset
SELECT settlement_id FROM public.powerhub_set_financial_settlement_status(:tenant,:site,:maker,:settlement_id,'submitted')
\gset
SELECT settlement_id FROM public.powerhub_set_financial_settlement_status(:tenant,:site,:reviewer,:settlement_id,'approved')
\gset
SELECT :tenant,:site,:settlement_id,:reviewer,:payment;
COMMIT;
SQL
)"
  [[ "$scope" =~ ^[0-9]+\|[0-9]+\|[0-9]+\|[0-9]+\|[0-9]+$ ]]
  IFS='|' read -r tenant site settlement reviewer payment <<<"$scope"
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
  await_holder_sleep() {
    ready=false
    for i in $(seq 1 60); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
       AND application_name='cba_settlement_race_holder' AND wait_event='PgSleep');" </dev/null)" == t ]]; then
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
  sql -qAt >"$work/holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL statement_timeout='30s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_settlement_race_holder';
UPDATE public.payments SET paid_at=paid_at+interval '1 second'
 WHERE id=$payment AND tenant_id=$tenant AND site_id=$site RETURNING id;
SELECT pg_sleep(12);
COMMIT;
SQL
  holder=$!
  await_holder_sleep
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
    sql -qAt >"$work/holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL statement_timeout='30s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_settlement_race_holder';
SELECT settlement_id FROM public.powerhub_set_financial_settlement_status($tenant,$site,$reviewer,$settlement,'locked');
SELECT pg_sleep(12);
$outcome;
SQL
    holder=$!
    await_holder_sleep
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
  # Verify the candidate exceptional edit of a payment reference.
  # A real locked settlement and completed payment
  # already exist; neither the payment, its audit nor the queue can change.
  exceptional_snapshot() {
    sql -qAt -c "SELECT jsonb_build_array(to_jsonb(p),
      (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=p.tenant_id AND a.site_id=p.site_id
        AND a.entity_type='payment' AND a.entity_id=p.id::text AND a.action='exceptional_edit_locked'),
      (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 e WHERE e.tenant_id=p.tenant_id),
      (SELECT count(*) FROM public.notification_messages n WHERE n.tenant_id=p.tenant_id))
      FROM public.payments p WHERE p.tenant_id=$tenant AND p.site_id=$site AND p.id=$payment" </dev/null
  }
  exceptional_before="$(exceptional_snapshot)"
  [[ -n "$exceptional_before" ]]
  # Use the owner already established by the visibility fixture.
  exceptional_actor="$(sql -qAt -c "SELECT id FROM public.users WHERE email='cba-a2-vis@example.invalid'" </dev/null)"
  [[ "$exceptional_actor" =~ ^[1-9][0-9]*$ ]]
  for exceptional_blocker in raw row; do
    if [[ "$exceptional_blocker" == raw ]]; then
      blocker_sql="SELECT pg_advisory_xact_lock($payment::bigint)"
    else
      blocker_sql="SELECT id FROM public.payments WHERE tenant_id=$tenant AND site_id=$site AND id=$payment FOR UPDATE"
    fi
    sql -qAt >"$work/holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL application_name='cba_settlement_race_holder';
SET LOCAL statement_timeout='16s';
$blocker_sql;
SELECT pg_sleep(6);
ROLLBACK;
SQL
    holder=$!
    await_holder_sleep
    sql -qAt >"$work/writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_exceptional_edit_writer';
SET LOCAL statement_timeout='16s';
SET LOCAL lock_timeout='$( [[ "$exceptional_blocker" == raw ]] && echo 2s || echo 12s )';
SELECT before_data->>'id'='$payment' AND after_data->>'id'='$payment'
       AND after_data->>'reference_no'='CBA-EXCEPTIONAL-PROOF'
       AND (before_data-'reference_no'-'updated_at')=(after_data-'reference_no'-'updated_at')
FROM public.powerhub_exceptional_locked_edit($tenant,$site,$exceptional_actor,'payment',$payment,
 'Disposable locked reference correction',NULL,'CBA-EXCEPTIONAL-PROOF');
SELECT count(*)=1 FROM public.audit_logs
WHERE tenant_id=$tenant AND site_id=$site AND entity_type='payment' AND entity_id='$payment'
  AND action='exceptional_edit_locked' AND metadata->>'settlementId'='$settlement';
DO \$deny\$
BEGIN
  PERFORM public.powerhub_exceptional_locked_edit($tenant,-1,$exceptional_actor,'payment',$payment,
    'Disposable wrong scope proof',NULL,'MUST-NOT-WRITE');
  RAISE EXCEPTION 'CB_A_EXCEPTIONAL_WRONG_SCOPE_ALLOWED';
EXCEPTION WHEN raise_exception THEN
  IF SQLERRM<>'EXCEPTIONAL_ENTITY_OUT_OF_SCOPE' THEN RAISE; END IF;
END \$deny\$;
ROLLBACK;
SQL
    writer=$!
    if [[ "$exceptional_blocker" == raw ]]; then
      wait "$writer" || { cat "$work/writer" >&2; exit 1; }; writer=
      await_holder_sleep
      [[ "$(cat "$work/writer")" == $'t\nt' && "$(exceptional_snapshot)" == "$exceptional_before" ]]
      wait "$holder"; holder=
      continue
    fi
    blocked=false
    for _ in $(seq 1 45); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(
        SELECT 1 FROM pg_stat_activity w JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
        WHERE w.datname=current_database() AND h.datname=current_database()
          AND w.application_name='cba_exceptional_edit_writer' AND h.application_name='cba_settlement_race_holder'
          AND w.wait_event_type='Lock' AND h.wait_event='PgSleep'
          AND w.wait_event<>'advisory' AND NOT EXISTS(SELECT 1 FROM pg_locks l
            WHERE l.pid=w.pid AND l.locktype='advisory' AND l.objsubid=1
             AND l.classid::bigint=($payment::bigint>>32) AND l.objid::bigint=($payment::bigint&4294967295)))" </dev/null)" == t ]]; then blocked=true; break; fi
      kill -0 "$writer" 2>/dev/null || break
      sleep .1
    done
    [[ "$blocked" == true ]] || { cat "$work/writer" >&2; echo CB_A_EXCEPTIONAL_LOCK_WAIT_NOT_OBSERVED >&2; exit 1; }
    [[ "$(exceptional_snapshot)" == "$exceptional_before" ]]
    if ! wait "$holder"; then holder=; cat "$work/holder" >&2; exit 1; fi
    holder=
    if ! wait "$writer"; then writer=; cat "$work/writer" >&2; exit 1; fi
    writer=
    [[ "$(cat "$work/writer")" == $'t\nt' ]]
    [[ "$(exceptional_snapshot)" == "$exceptional_before" ]]
  done
  echo 'PR359_CBA_RESTORED_EXCEPTIONAL_PAYMENT_SCOPED_ROW_PASS equal_raw_key_ignored=true exact_row_blocker=true wrong_scope_denied=true existing_locked_settlement=true reference_only=true audit_rolled_back=true payment_and_queue_unchanged=true global_order_approved=false'
)
