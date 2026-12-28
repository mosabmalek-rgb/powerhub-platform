#!/usr/bin/env bash
# Disposable restored peer only. Caller provides the CI-local sql() helper.
cba_offline_real_revocation_race() (
  set -euo pipefail
  [[ "$(sql -qAt -c "SELECT current_database()='pr359_cba_repaired_package_peer' AND current_user='postgres' AND session_user=current_user AND inet_server_addr() IS NULL AND NOT pg_is_in_recovery() AND current_setting('cron.launch_active_jobs',true)='off' AND current_setting('cron.database_name',true)='pr359_cba_cron_idle' AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle' AND to_regnamespace('cba_offline_repaired_probe') IS NULL;" </dev/null)" == t ]]
  local dir reader= revoker= prepared before expired
  dir="$(mktemp -d)"
  cleanup() {
    local rc=$?
    trap - EXIT
    [[ -z "$reader" ]] || { kill "$reader" 2>/dev/null || true; wait "$reader" 2>/dev/null || true; }
    [[ -z "$revoker" ]] || { kill "$revoker" 2>/dev/null || true; wait "$revoker" 2>/dev/null || true; }
    exec 8>&- || true
    rm -rf -- "$dir"
    exit "$rc"
  }
  trap cleanup EXIT
  prepared="$(sql -qAt -v cba_commit_race_preparation=true < supabase/tests/pr359_cba_repaired_peer_offline_epoch.sql)"
  grep -Fxq 'PR359_CBA_OFFLINE_REAL_RACE_PREPARED' <<< "$prepared"
  before="$(sql -qAt -c "SELECT to_jsonb(d) FROM public.powerhub_user_device_locks d WHERE user_id='cba00000-0000-4000-8000-000000000104';" </dev/null)"
  [[ -n "$before" ]]
  mkfifo "$dir/input"
  exec 8<>"$dir/input"
  (exec 8>&-; sql -qAt <"$dir/input" >"$dir/reader" 2>&1) &
  reader=$!
  wait_log() {
    local needle="$1" i
    for ((i=0;i<120;i++)); do
      grep -Fxq "$needle" "$dir/reader" && return 0
      kill -0 "$reader" 2>/dev/null || break
      sleep .1
    done
    cat "$dir/reader" >&2
    return 1
  }
  cat >&8 <<'SQL'
SET application_name='cba-offline-revocation-reader';
SET idle_in_transaction_session_timeout='15s';
SET idle_session_timeout='15s';
SET statement_timeout='15s';
BEGIN;
SET LOCAL ROLE service_role;
SELECT reserved_until=transaction_timestamp()+interval '48 hours' FROM public.powerhub_cba_reserve_offline_reading_device('cba00000-0000-4000-8000-000000000104','cba00000-0000-4000-8000-000000000105',transaction_timestamp(),transaction_timestamp()+interval '48 hours');
SELECT 'reservation_locked';
SQL
  wait_log reservation_locked
  grep -Fxq t "$dir/reader"
  (exec 8>&-; sql -qAt >"$dir/revoker" 2>&1 <<'SQL'
SET application_name='cba-offline-revocation-revoker';
SET statement_timeout='15s';
UPDATE cba_offline_repaired_probe.seal SET is_clean=false;
SQL
  ) &
  revoker=$!
  local blocked=f i
  for ((i=0;i<100;i++)); do
    blocked="$(sql -qAt -c "SELECT EXISTS(SELECT FROM pg_stat_activity r CROSS JOIN pg_stat_activity h WHERE r.application_name='cba-offline-revocation-revoker' AND h.application_name='cba-offline-revocation-reader' AND h.pid=ANY(pg_blocking_pids(r.pid)));" </dev/null)"
    [[ "$blocked" != t ]] || break
    sleep .1
  done
  [[ "$blocked" == t ]]
  printf '%s\n' 'COMMIT;' >&8
  wait "$revoker"
  revoker=
  sql -qAt -c "UPDATE cba_offline_repaired_probe.seal SET is_clean=true;" </dev/null
  cat >&8 <<'SQL'
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT is_clean FROM cba_offline_repaired_probe.seal;
SELECT 'stale_snapshot_taken';
SQL
  wait_log stale_snapshot_taken
  sql -qAt -c "UPDATE cba_offline_repaired_probe.seal SET is_clean=false;" </dev/null
  cat >&8 <<'SQL'
SET LOCAL ROLE service_role;
DO $stale$
BEGIN
  PERFORM public.powerhub_cba_reserve_offline_reading_device('cba00000-0000-4000-8000-000000000104','cba00000-0000-4000-8000-000000000105',transaction_timestamp(),transaction_timestamp()+interval '48 hours');
  RAISE EXCEPTION 'stale snapshot should serialize';
EXCEPTION WHEN serialization_failure THEN NULL;
END;
$stale$;
COMMIT;
SELECT 'stale_snapshot_refused';
\q
SQL
  wait "$reader"
  reader=
  grep -Fxq stale_snapshot_refused "$dir/reader"
  expired="$(sql -qAt -c "SELECT reserved_until FROM powerhub_private.cba_offline_reading_device_fences WHERE user_id='cba00000-0000-4000-8000-000000000104' AND device_id='cba00000-0000-4000-8000-000000000105';" </dev/null)"
  [[ -n "$expired" ]]
  sql -qAt <<'SQL'
BEGIN;
SET LOCAL ROLE service_role;
DO $denied$
BEGIN
 PERFORM public.powerhub_cba_reserve_offline_reading_device('cba00000-0000-4000-8000-000000000104','cba00000-0000-4000-8000-000000000105',transaction_timestamp(),transaction_timestamp()+interval '48 hours');
 RAISE EXCEPTION 'CB_A_REVOKED_OFFLINE_RESERVATION_ADMITTED';
EXCEPTION WHEN insufficient_privilege THEN
 IF SQLERRM<>'CBA_OFFLINE_FENCE_REPAIRED_TARGET_NOT_CLEAN' THEN RAISE; END IF;
END
$denied$;
ROLLBACK;
SQL
  [[ "$expired" == "$(sql -qAt -c "SELECT reserved_until FROM powerhub_private.cba_offline_reading_device_fences WHERE user_id='cba00000-0000-4000-8000-000000000104' AND device_id='cba00000-0000-4000-8000-000000000105';" </dev/null)" ]]
  [[ "$before" == "$(sql -qAt -c "SELECT to_jsonb(d) FROM public.powerhub_user_device_locks d WHERE user_id='cba00000-0000-4000-8000-000000000104';" </dev/null)" ]]
  echo 'PR359_CBA_OFFLINE_REAL_REVOCATION_RACE_PASS rpc=true stale_failed_closed=true preserved_48h=true online_unchanged=true hosted=false'
)
