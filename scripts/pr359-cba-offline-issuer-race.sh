#!/usr/bin/env bash
# Sourced only by the independent restore. The caller supplies sql() for its clone.
cba_offline_issuer_race() (
  set -euo pipefail
  local work schema_exists allowed user_a user_b device_a device_b at due_a due_b
  local holder= contender= created=false seeded=false
  local live_user=44444444-4444-4444-8444-444444444444
  allowed="$(sql -qAt -c "SELECT current_database()='pr359_runtime_integration_test' AND current_user='postgres' AND current_setting('cron.launch_active_jobs',true)='off' AND NOT pg_is_in_recovery();" </dev/null)"
  [[ "$allowed" == t ]]
  schema_exists="$(sql -qAt -c "SELECT to_regnamespace('cba_offline_issuer_race') IS NOT NULL;" </dev/null)"
  [[ "$schema_exists" == f ]]
  work="$(mktemp -d)"
  cleanup() {
    local result=$?
    trap - EXIT
    exec 9>&- || true
    if [[ -n "$holder" ]]; then kill "$holder" 2>/dev/null || true; wait "$holder" 2>/dev/null || true; fi
    if [[ -n "$contender" ]]; then kill "$contender" 2>/dev/null || true; wait "$contender" 2>/dev/null || true; fi
    if [[ "$seeded" == true ]]; then
      sql -qAt -c "SET lock_timeout='5s'; DELETE FROM powerhub_private.cba_offline_reading_device_fences WHERE user_id='$live_user'; DELETE FROM auth.users WHERE id='$live_user' AND email='cba-device-race@example.invalid';" </dev/null >&2 || result=1
    fi
    if [[ "$created" == true ]]; then
      sql -qAt -c "SET lock_timeout='5s'; DROP SCHEMA cba_offline_issuer_race CASCADE;" </dev/null >&2 || result=1
    fi
    rm -rf -- "$work"
    exit "$result"
  }
  trap cleanup EXIT
  # Install the exact previously tested reservation statement in a private,
  # short-lived schema so both sessions share one lock table. Only storage
  # scope changes: pg_temp -> fixture schema and ON COMMIT DROP -> explicit cleanup.
  sed -n '/^CREATE TEMP TABLE cba_offline_issuer_fence (/,/^\$reserve\$;$/p' supabase/tests/pr359_cba_offline_issuer_fence.sql |
    sed -e 's/^CREATE TEMP TABLE cba_offline_issuer_fence/CREATE TABLE cba_offline_issuer_race.cba_offline_issuer_fence/' \
        -e 's/) ON COMMIT DROP;/);/' -e 's/pg_temp/cba_offline_issuer_race/g' > "$work/body.sql"
  grep -q '^CREATE FUNCTION cba_offline_issuer_race.cba_offline_reserve' "$work/body.sql"
  grep -q '^\$reserve\$;$' "$work/body.sql"
  {
    printf 'BEGIN; CREATE SCHEMA cba_offline_issuer_race; REVOKE ALL ON SCHEMA cba_offline_issuer_race FROM PUBLIC;\n'
    cat "$work/body.sql"
    printf 'REVOKE ALL ON FUNCTION cba_offline_issuer_race.cba_offline_reserve(uuid,uuid,timestamptz,timestamptz) FROM PUBLIC; COMMIT;\n'
  } | sql -qAt >/dev/null
  created=true
  user_a=11111111-1111-4111-8111-111111111111
  user_b=22222222-2222-4222-8222-222222222222
  device_a=aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa
  device_b=bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb
  at='2030-01-01 00:00:00Z'; due_a='2030-01-03 00:00:00Z'; due_b='2030-01-02 00:00:00Z'
  wait_for() {
    local query="$1" observed i
    for (( i=0; i<120; i++ )); do
      observed="$(sql -qAt -c "$query" </dev/null)"
      [[ "$observed" != t ]] || return 0
      sleep 0.1
    done
    echo 'CB_A_OFFLINE_FENCE_DID_NOT_OBSERVE_EXPECTED_SESSION' >&2
    return 1
  }
  run_pair() {
    local user_id="$1" resolution="$2" expected="$3" expected_device="$4" expected_until="$5"
    mkfifo "$work/holder.in"
    exec 9<>"$work/holder.in"
    # Close the writer in both children so an early harness failure sends EOF.
    sql -qAt <"$work/holder.in" >"$work/holder.out" 9>&- & holder=$!
    printf "SET application_name='cba_offline_fence_holder';\nSET idle_in_transaction_session_timeout='30s';\nBEGIN;\nSELECT cba_offline_issuer_race.cba_offline_reserve('%s','%s','%s','%s');\n" "$user_id" "$device_a" "$at" "$due_a" >&9
    wait_for "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name='cba_offline_fence_holder' AND state='idle in transaction' AND query LIKE 'SELECT cba_offline_issuer_race.cba_offline_reserve%');"
    (
      printf "SET application_name='cba_offline_fence_contender'; SET statement_timeout='25s'; SELECT cba_offline_issuer_race.cba_offline_reserve('%s','%s','%s','%s');\n" "$user_id" "$device_b" "$at" "$due_b" |
        sql -qAt >"$work/contender.out"
    ) 9>&- & contender=$!
    wait_for "SELECT EXISTS(SELECT 1 FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid)) WHERE b.application_name='cba_offline_fence_contender' AND a.application_name='cba_offline_fence_holder');"
    printf '%s;\n' "$resolution" >&9
    exec 9>&-
    wait "$holder"; holder=
    wait "$contender"; contender=
    [[ "$(<"$work/holder.out")" == t && "$(<"$work/contender.out")" == "$expected" ]]
    [[ "$(sql -qAt -c "SELECT device_id='$expected_device' AND reserved_until='$expected_until' FROM cba_offline_issuer_race.cba_offline_issuer_fence WHERE user_id='$user_id';" </dev/null)" == t ]]
    rm "$work/holder.in"
  }
  run_pair "$user_a" COMMIT f "$device_a" "$due_a"
  run_pair "$user_b" ROLLBACK t "$device_b" "$due_b"
  {
    printf 'BEGIN;\n'
    cat supabase/tests/pr359_cba_offline_issuer_live_device.sql
    printf 'ROLLBACK;\n'
  } | sql -qAt >/dev/null
  [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT 1 FROM auth.users WHERE id='33333333-3333-4333-8333-333333333333') AND NOT EXISTS(SELECT 1 FROM cba_offline_issuer_race.cba_offline_issuer_fence WHERE user_id='33333333-3333-4333-8333-333333333333');" </dev/null)" == t ]]
  # Exercise actual row-lock rechecks against a concurrently changing device.
  # A separate fresh synthetic auth user lets us commit the device change, then
  # removes all application data via the same auth-user FK used at runtime.
  [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT 1 FROM auth.users WHERE id='$live_user' OR email='cba-device-race@example.invalid');" </dev/null)" == t ]]
  seeded=true
  {
    printf 'BEGIN;\n'
    sed '/^DO \$checks\$/,$d' supabase/tests/pr359_cba_offline_issuer_live_device.sql
    printf "INSERT INTO auth.users(id,email,aud,role) VALUES ('%s','cba-device-race@example.invalid','authenticated','authenticated');\n" "$live_user"
    printf "INSERT INTO public.powerhub_user_device_locks(user_id,device_id,locked_until,last_seen_at) VALUES ('%s','%s',clock_timestamp()+interval '1 hour',clock_timestamp());\nCOMMIT;\n" "$live_user" "$device_a"
  } | sql -qAt >/dev/null
  run_live_pair() {
    local resolution="$1" expected="$2"
    mkfifo "$work/holder.in"
    exec 9<>"$work/holder.in"
    sql -qAt <"$work/holder.in" >"$work/holder.out" 9>&- & holder=$!
    printf "SET application_name='cba_live_device_holder'; SET idle_in_transaction_session_timeout='30s'; BEGIN; UPDATE public.powerhub_user_device_locks SET device_id='%s',last_seen_at=clock_timestamp() WHERE user_id='%s';\n" "$device_b" "$live_user" >&9
    wait_for "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE application_name='cba_live_device_holder' AND state='idle in transaction' AND query LIKE 'UPDATE public.powerhub_user_device_locks%');"
    (
      printf "SET application_name='cba_live_device_contender'; SET statement_timeout='25s'; SET ROLE service_role; SELECT count(*) FROM public.powerhub_cba_reserve_offline_reading_device('%s','%s',statement_timestamp(),statement_timestamp()+interval '1 hour');\n" "$live_user" "$device_a" |
        sql -qAt >"$work/contender.out"
    ) 9>&- & contender=$!
    wait_for "SELECT EXISTS(SELECT 1 FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid)) WHERE b.application_name='cba_live_device_contender' AND a.application_name='cba_live_device_holder');"
    printf '%s;\n' "$resolution" >&9
    exec 9>&-
    wait "$holder"; holder=
    wait "$contender"; contender=
    [[ "$(<"$work/contender.out")" == "$expected" ]]
    rm "$work/holder.in"
  }
  run_live_pair COMMIT 0
  [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT 1 FROM powerhub_private.cba_offline_reading_device_fences WHERE user_id='$live_user') AND EXISTS(SELECT 1 FROM public.powerhub_user_device_locks WHERE user_id='$live_user' AND device_id='$device_b');" </dev/null)" == t ]]
  sql -qAt -c "UPDATE public.powerhub_user_device_locks SET device_id='$device_a',last_seen_at=clock_timestamp() WHERE user_id='$live_user';" </dev/null >/dev/null
  run_live_pair ROLLBACK 1
  [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM powerhub_private.cba_offline_reading_device_fences WHERE user_id='$live_user' AND device_id='$device_a') AND EXISTS(SELECT 1 FROM public.powerhub_user_device_locks WHERE user_id='$live_user' AND device_id='$device_a');" </dev/null)" == t ]]
  # Same-device renewal cannot shorten the committed hold; a later online
  # lease on another device cannot acquire a second offline grant.
  [[ "$(sql -qAt -c "SET ROLE service_role; SELECT count(*) FROM public.powerhub_cba_reserve_offline_reading_device('$live_user','$device_a',statement_timestamp(),statement_timestamp()+interval '15 minutes') WHERE reserved_until>statement_timestamp()+interval '30 minutes';" </dev/null)" == 1 ]]
  sql -qAt -c "UPDATE public.powerhub_user_device_locks SET device_id='$device_b',last_seen_at=clock_timestamp() WHERE user_id='$live_user';" </dev/null >/dev/null
  [[ "$(sql -qAt -c "SET ROLE service_role; SELECT count(*) FROM public.powerhub_cba_reserve_offline_reading_device('$live_user','$device_b',statement_timestamp(),statement_timestamp()+interval '1 hour');" </dev/null)" == 0 ]]
  [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM powerhub_private.cba_offline_reading_device_fences WHERE user_id='$live_user' AND device_id='$device_a');" </dev/null)" == t ]]
  # Force only the synthetic holder's expiry, then exercise the installed
  # takeover path using the current online device. Verify no hold survives
  # beyond expiry and a former holder cannot take it back.
  sql -qAt -c "UPDATE powerhub_private.cba_offline_reading_device_fences SET reserved_until=clock_timestamp()-interval '1 second' WHERE user_id='$live_user';" </dev/null >/dev/null
  [[ "$(sql -qAt -c "SET ROLE service_role; SELECT count(*) FROM public.powerhub_cba_reserve_offline_reading_device('$live_user','$device_b',statement_timestamp(),statement_timestamp()+interval '1 hour');" </dev/null)" == 1 ]]
  [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM powerhub_private.cba_offline_reading_device_fences WHERE user_id='$live_user' AND device_id='$device_b' AND reserved_until>clock_timestamp());" </dev/null)" == t ]]
  [[ "$(sql -qAt -c "SET ROLE service_role; SELECT count(*) FROM public.powerhub_cba_reserve_offline_reading_device('$live_user','$device_a',statement_timestamp(),statement_timestamp()+interval '1 hour');" </dev/null)" == 0 ]]
  sql -qAt -c "DELETE FROM powerhub_private.cba_offline_reading_device_fences WHERE user_id='$live_user'; DELETE FROM auth.users WHERE id='$live_user' AND email='cba-device-race@example.invalid';" </dev/null >/dev/null
  [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT 1 FROM auth.users WHERE id='$live_user') AND NOT EXISTS(SELECT 1 FROM public.powerhub_user_device_locks WHERE user_id='$live_user') AND NOT EXISTS(SELECT 1 FROM powerhub_private.cba_offline_reading_device_fences WHERE user_id='$live_user');" </dev/null)" == t ]]
  seeded=false
  sql -qAt -c 'DROP SCHEMA cba_offline_issuer_race CASCADE;' </dev/null >/dev/null
  created=false
  [[ "$(sql -qAt -c "SELECT to_regnamespace('cba_offline_issuer_race') IS NULL;" </dev/null)" == t ]]
  printf '%s\n' '{"format":"powerhub-cba-local-offline-issuer-race-v4","persistentCandidateStorage":true,"persistentSameDeviceNonShortening":true,"persistentHandoverDenied":true,"expiredPersistentHolderTakeoverPassed":true,"formerDeviceDenied":true,"liveDeviceLockObserved":true,"committedDeviceChangeDeniedPriorDevice":true,"rolledBackDeviceChangeAllowedPriorDevice":true,"liveRaceUserRemoved":true,"matchedFreshDevice":true,"rejectedAbsentStaleExpiredAndWrongDevice":true,"onlineHandoverPreservedOfflineHold":true,"liveDeviceFixtureRolledBack":true,"blockedOnFirstHolder":true,"commitDeniedSecond":true,"rollbackAllowedSecond":true,"fixtureRemoved":true,"runtimeIssuanceEnabled":false}'
)
