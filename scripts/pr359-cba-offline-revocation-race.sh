#!/usr/bin/env bash
# Disposable restored peer only. Caller provides the CI-local sql() helper.
cba_offline_revocation_race() (
  set -euo pipefail
  [[ "$(sql -qAt -c "SELECT current_database()='pr359_cba_repaired_package_peer' AND current_user='postgres' AND session_user=current_user AND inet_server_addr() IS NULL AND NOT pg_is_in_recovery() AND current_setting('cron.launch_active_jobs',true)='off' AND current_setting('cron.database_name',true)='pr359_cba_cron_idle' AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle' AND to_regnamespace('cba_offline_revocation_probe') IS NULL;" </dev/null)" == t ]]
  local dir reader= revoker= created=false
  dir="$(mktemp -d)"
  cleanup() {
    local rc=$?
    trap - EXIT
    [[ -z "$reader" ]] || { kill "$reader" 2>/dev/null || true; wait "$reader" 2>/dev/null || true; }
    [[ -z "$revoker" ]] || { kill "$revoker" 2>/dev/null || true; wait "$revoker" 2>/dev/null || true; }
    exec 8>&- || true
    if [[ "$created" == true ]]; then
      sql -qAt -c "SET lock_timeout='5s'; DROP SCHEMA cba_offline_revocation_probe CASCADE;" </dev/null >/dev/null || rc=1
    fi
    rm -rf -- "$dir"
    exit "$rc"
  }
  trap cleanup EXIT
  sql -qAt <<'SQL'
BEGIN;
CREATE SCHEMA cba_offline_revocation_probe;
REVOKE ALL ON SCHEMA cba_offline_revocation_probe FROM PUBLIC,anon,authenticated,service_role;
CREATE TABLE cba_offline_revocation_probe.lane (identity text PRIMARY KEY, status text NOT NULL CHECK(status IN ('prepared','approved','revoked')));
CREATE TABLE cba_offline_revocation_probe.reserved (device text PRIMARY KEY, until_at timestamptz NOT NULL);
INSERT INTO cba_offline_revocation_probe.lane VALUES ('exact-fixture-tuple','prepared');
CREATE FUNCTION cba_offline_revocation_probe.reserve(expected text, device text, issued timestamptz, deadline timestamptz)
RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,pg_temp AS $fn$
BEGIN
  IF deadline <= issued OR deadline > issued + interval '48 hours' THEN RETURN false; END IF;
  -- FOR SHARE conflicts with the revocation's non-key UPDATE. A stale
  -- REPEATABLE READ snapshot raises 40001 rather than authorizing a write.
  PERFORM 1 FROM cba_offline_revocation_probe.lane
    WHERE identity=expected AND status='approved' FOR SHARE;
  IF NOT FOUND THEN RETURN false; END IF;
  INSERT INTO cba_offline_revocation_probe.reserved VALUES (device,deadline);
  RETURN true;
END;
$fn$;
REVOKE ALL ON FUNCTION cba_offline_revocation_probe.reserve(text,text,timestamptz,timestamptz) FROM PUBLIC,anon,authenticated,service_role;
DO $prepared$
BEGIN
  IF cba_offline_revocation_probe.reserve('exact-fixture-tuple','never','2030-01-01 00:00:00+00','2030-01-03 00:00:00+00') THEN
    RAISE EXCEPTION 'prepared lane wrongly admitted';
  END IF;
END;
$prepared$;
UPDATE cba_offline_revocation_probe.lane SET status='approved';
DO $bounds$
BEGIN
  IF cba_offline_revocation_probe.reserve('wrong-fixture-tuple','never','2030-01-01 00:00:00+00','2030-01-03 00:00:00+00')
     OR cba_offline_revocation_probe.reserve('exact-fixture-tuple','never','2030-01-01 00:00:00+00','2030-01-03 00:00:01+00') THEN
    RAISE EXCEPTION 'wrong identity or more than 48h wrongly admitted';
  END IF;
END;
$bounds$;
COMMIT;
SQL
  created=true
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
SELECT cba_offline_revocation_probe.reserve('exact-fixture-tuple','existing','2030-01-01 00:00:00+00','2030-01-03 00:00:00+00');
SELECT 'reservation_locked';
SQL
  wait_log reservation_locked
  grep -Fxq t "$dir/reader"
  (exec 8>&-; sql -qAt >"$dir/revoker" 2>&1 <<'SQL'
SET application_name='cba-offline-revocation-revoker';
SET statement_timeout='15s';
UPDATE cba_offline_revocation_probe.lane SET status='revoked';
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
  sql -qAt -c "UPDATE cba_offline_revocation_probe.lane SET status='approved';" </dev/null
  cat >&8 <<'SQL'
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT status FROM cba_offline_revocation_probe.lane;
SELECT 'stale_snapshot_taken';
SQL
  wait_log stale_snapshot_taken
  grep -Fxq approved "$dir/reader"
  sql -qAt -c "UPDATE cba_offline_revocation_probe.lane SET status='revoked';" </dev/null
  cat >&8 <<'SQL'
DO $stale$
BEGIN
  PERFORM cba_offline_revocation_probe.reserve('exact-fixture-tuple','unexpected','2030-01-01 00:00:00+00','2030-01-03 00:00:00+00');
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
  [[ "$(sql -qAt -c "SELECT NOT cba_offline_revocation_probe.reserve('exact-fixture-tuple','wrong','2030-01-01 00:00:00+00','2030-01-03 00:00:00+00') AND NOT cba_offline_revocation_probe.reserve('wrong-fixture-tuple','wrong','2030-01-01 00:00:00+00','2030-01-03 00:00:00+00') AND (SELECT count(*)=1 AND min(until_at)='2030-01-03 00:00:00+00'::timestamptz FROM cba_offline_revocation_probe.reserved);" </dev/null)" == t ]]
  echo 'PR359_CBA_OFFLINE_REVOCATION_RACE_PASS synthetic=true revoke_serialized=true stale_failed_closed=true existing_48h_preserved=true hosted=false'
)
