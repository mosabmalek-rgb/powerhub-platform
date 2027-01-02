#!/usr/bin/env bash
# A4: prove the conditional session UPDATE used by authenticateMobile against
# the installed stale-device reclamation RPC, on the independently restored clone.
# No hosted credentials, no grant changes, no real identities.
cba_mobile_session_race() (
 set -euo pipefail
 [[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REF:-}" == refs/heads/test/cba-runtime-integration-20261207 &&
    "$kind" == historical-candidate && "$clone" == pr359_runtime_integration_test ]] || exit 2
 [[ "$(sql -qAt -c "SELECT current_database()='pr359_runtime_integration_test' AND current_user='postgres' AND NOT pg_is_in_recovery() AND current_setting('cron.launch_active_jobs',true)='off';" </dev/null)" == t ]]
 work="$(mktemp -d)"
 first_pid= second_pid=
 cleanup_session_race() {
  : >"$work/abort"
  if [[ -n "$first_pid" ]]; then wait "$first_pid" || :; fi
  if [[ -n "$second_pid" ]]; then wait "$second_pid" || :; fi
  rm -rf -- "$work"
 }
 trap cleanup_session_race EXIT
 scope="$(sql -qAt -c "SELECT u.id,t.id,(SELECT id FROM public.tenants WHERE slug='cba-a2-vis-fixture'),(SELECT id FROM public.users WHERE email='cba-correction-race-checker@example.invalid') FROM public.users u CROSS JOIN public.tenants t WHERE u.email='cba-correction-race-maker@example.invalid' AND t.slug='cba-correction-race-fixture';" </dev/null)"
 [[ "$scope" =~ ^[0-9]+\|[0-9]+\|[0-9]+\|[0-9]+$ ]]
 IFS='|' read -r actor tenant other_tenant other_actor <<<"$scope"
 [[ "$actor" != "$other_actor" && "$tenant" != "$other_tenant" ]]
 [[ "$(sql -qAt -c "SELECT count(*) FROM public.mobile_api_sessions WHERE user_id=$actor;" </dev/null)" == 0 ]]
 login="SELECT coalesce(session_id::text,'')||'|'||session_status FROM public.powerhub_mobile_create_single_device_session($actor,$tenant,"
 suffix=", 'CB-A disposable device',clock_timestamp()+interval '1 day',clock_timestamp());"
 initial="$(sql -qAt -c "SET ROLE service_role; ${login}repeat('a',64)${suffix}" </dev/null)"
 [[ "$initial" =~ ^[0-9]+\|created$ ]]
 session="${initial%|created}"
 stale() {
  sql -q -c "UPDATE public.mobile_api_sessions SET last_used_at=clock_timestamp()-interval '30 minutes' WHERE id=$session AND user_id=$actor AND tenant_id=$tenant AND revoked_at IS NULL;" </dev/null
 }
 touch="UPDATE public.mobile_api_sessions SET last_used_at=clock_timestamp() WHERE id=$session AND user_id=$actor AND tenant_id=$tenant AND revoked_at IS NULL AND expires_at>clock_timestamp() RETURNING id"
 count_touch() {
  sql -qAt -c "SET ROLE service_role; WITH touched AS ($1) SELECT count(*) FROM touched;" </dev/null
 }
 [[ "$(count_touch "${touch/user_id=$actor/user_id=$other_actor}")" == 0 ]]
 [[ "$(count_touch "${touch/tenant_id=$tenant/tenant_id=$other_tenant}")" == 0 ]]
 stale
 await_ready() {
  local ready=false
  for ((i=0;i<100;i++)); do
   if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_mobile_first' AND state='idle in transaction' AND wait_event='ClientRead');" </dev/null)" == t ]]; then ready=true; break; fi
   if ! kill -0 "$first_pid" 2>/dev/null; then cat "$work/first" >&2; return 1; fi
   sleep 0.1
  done
  [[ "$ready" == true ]]
 }
 await_block() {
  local blocked=false
  for ((i=0;i<100;i++)); do
   if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity a JOIN pg_stat_activity b ON b.pid=ANY(pg_blocking_pids(a.pid)) WHERE a.datname=current_database() AND b.datname=current_database() AND a.application_name='cba_mobile_second' AND b.application_name='cba_mobile_first' AND a.wait_event_type='Lock');" </dev/null)" == t ]]; then blocked=true; break; fi
   if ! kill -0 "$second_pid" 2>/dev/null; then cat "$work/second" >&2; return 1; fi
   sleep 0.1
  done
  [[ "$blocked" == true ]]
 }
 join_pair() {
  : >"$work/release"
  if ! wait "$first_pid"; then first_pid=; cat "$work/first" >&2; return 1; fi
  first_pid=
  if ! wait "$second_pid"; then second_pid=; cat "$work/second" >&2; return 1; fi
  second_pid=
 }
 # Touch first: reclaim must wait, then re-evaluate the stale predicate.
 rm -f "$work/release"
 cba_hold_until_observed "$work" COMMIT >"$work/first" 2>&1 <<SQL &
BEGIN;
SET LOCAL statement_timeout='40s';
SET LOCAL ROLE service_role;
SET LOCAL idle_in_transaction_session_timeout='35s';
WITH touched AS ($touch) SELECT 'touched='||count(*) FROM touched;
SET LOCAL application_name='cba_mobile_first';
SQL
 first_pid=$!
 await_ready
 sql -qAt >"$work/second" 2>&1 <<SQL &
BEGIN;
SET LOCAL statement_timeout='40s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_mobile_second';
${login}repeat('b',64)${suffix}
COMMIT;
SQL
 second_pid=$!
 await_block
 join_pair
 grep -Fxq 'touched=1' "$work/first"
 grep -Fxq '|already_active' "$work/second"
 [[ "$(sql -qAt -c "SELECT count(*) FROM public.mobile_api_sessions WHERE user_id=$actor AND revoked_at IS NULL AND id=$session;" </dev/null)" == 1 ]]
 echo 'PR359_CBA_MOBILE_TOUCH_WINS_PASS; observed row contention; stale reclaim denied'
 # Reclaim first: old access request waits and must observe revoked_at.
 stale
 rm -f "$work/release"
 cba_hold_until_observed "$work" COMMIT >"$work/first" 2>&1 <<SQL &
BEGIN;
SET LOCAL statement_timeout='40s';
SET LOCAL ROLE service_role;
SET LOCAL idle_in_transaction_session_timeout='35s';
${login}repeat('c',64)${suffix}
SET LOCAL application_name='cba_mobile_first';
SQL
 first_pid=$!
 await_ready
 sql -qAt >"$work/second" 2>&1 <<SQL &
BEGIN;
SET LOCAL statement_timeout='40s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_mobile_second';
WITH touched AS ($touch) SELECT 'touched='||count(*) FROM touched;
COMMIT;
SQL
 second_pid=$!
 await_block
 join_pair
 grep -Eq '^[0-9]+\|created$' "$work/first"
 grep -Fxq 'touched=0' "$work/second"
 [[ "$(sql -qAt -c "SELECT count(*) FROM public.mobile_api_sessions WHERE user_id=$actor AND revoked_at IS NULL AND id<>$session;" </dev/null)" == 1 ]]
 [[ "$(sql -qAt -c "SELECT count(*) FROM public.mobile_api_sessions WHERE user_id=$actor AND revoked_at IS NULL;" </dev/null)" == 1 ]]
 [[ "$(count_touch "$touch")" == 0 ]]
 # Expired active row cannot be touched either. No changes outside fixture actor.
 new_session="$(sql -qAt -c "SELECT id FROM public.mobile_api_sessions WHERE user_id=$actor AND revoked_at IS NULL;" </dev/null)"
 [[ "$new_session" =~ ^[0-9]+$ ]]
 sql -q -c "UPDATE public.mobile_api_sessions SET expires_at=clock_timestamp()-interval '1 second' WHERE id=$new_session AND user_id=$actor AND tenant_id=$tenant;" </dev/null
 [[ "$(count_touch "${touch/id=$session/id=$new_session}")" == 0 ]]
 echo 'PR359_CBA_MOBILE_RECLAIM_WINS_PASS; old touch rejected; wrong user/tenant and expired session denied'
 echo 'PR359_CBA_MOBILE_SESSION_SQL_CONCURRENCY_PASS; SQL-equivalent conditional UPDATE and real login RPC; not full mobile HTTP acceptance'
)
