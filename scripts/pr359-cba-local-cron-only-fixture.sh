#!/usr/bin/env bash
# Dedicated local timing experiment only. No real app worker or network.
set -Eeuo pipefail
stage=reviewed_image
trap 'printf "local Cron fixture failed stage=%s line=%s\\n" "$stage" "$LINENO" >&2' ERR
name=ph-cba-cron-timing-local
db_name=ph_cron_timing_fixture
socket=/tmp/ph-cron-fixture-socket
docker_local() { docker --host unix:///var/run/docker.sock "$@"; }
source scripts/pr359-cba-reviewed-disposable-image.sh
# Pull only reviewed official image names, then demand the reviewed config ID.
image_id=''
for tag in public.ecr.aws/supabase/postgres:17.12.0.012 docker.io/supabase/postgres:17.12.0.012 ghcr.io/supabase/postgres:17.12.0.012; do
  if timeout 90s docker --host unix:///var/run/docker.sock pull --platform linux/amd64 "$tag"; then
    actual_id="$(docker_local image inspect -f '{{.Id}}' "$tag")"
    cba_require_reviewed_disposable_image "$tag" "$actual_id"
    image_id="$actual_id"
    break
  fi
done
[[ -n "$image_id" ]] || { echo 'reviewed local Cron image unavailable' >&2; exit 1; }
stage=image_mount_guard
if [[ "$(docker_local image inspect -f '{{len .Config.Volumes}}' "$image_id")" != 0 ]]; then
  echo 'reviewed image declares volumes; strict mount-free local Cron experiment unsupported' >&2
  exit 1
fi
if docker_local container inspect "$name" >/dev/null 2>&1; then
  echo 'refusing to reuse an existing Cron fixture container' >&2; exit 1
fi
db() {
  docker_local exec -i "$container_id" psql -X -w -h "$socket" -U postgres -d "$db_name" -qAt -v ON_ERROR_STOP=1
}
admin() {
  docker_local exec -i "$container_id" psql -X -w -h "$socket" -U postgres -d postgres -qAt -v ON_ERROR_STOP=1
}
container_id=''
cleanup() {
  # Never modify another container or external database. Removal owns cleanup
  # even if failure occurred before cron extension/schema installation.
  if [[ "$container_id" =~ ^[a-f0-9]{64}$ ]]; then
    docker_local rm -fv "$container_id" >/dev/null 2>&1 || true
    if docker_local container inspect "$container_id" >/dev/null 2>&1; then
      echo 'exact local Cron fixture container cleanup incomplete' >&2
      return 1
    fi
  fi
}
trap cleanup EXIT
# No ports, no network, no host bind mounts, no secrets, no host/managed PostgreSQL.
stage=container_start
container_id="$(docker_local run --detach --pull never --platform linux/amd64 --network none \
  --cap-drop ALL --security-opt no-new-privileges --user postgres \
  --name "$name" --entrypoint bash "$image_id" -ceu '
    data=/tmp/ph-cron-fixture-data
    socket=/tmp/ph-cron-fixture-socket
    mkdir -p "$socket"
    if [[ ! -f "$data/PG_VERSION" ]]; then
      initdb -D "$data" --auth=trust --username=postgres --no-locale >/dev/null
      pg_ctl -D "$data" -o "-k $socket -c listen_addresses= -c shared_preload_libraries=" -w start >/dev/null
      createdb -h "$socket" -U postgres ph_cron_timing_fixture
      pg_ctl -D "$data" -m fast -w stop >/dev/null
    fi
    exec postgres -D "$data" -k "$socket" \
      -c listen_addresses= -c shared_preload_libraries=pg_cron \
      -c cron.database_name=ph_cron_timing_fixture \
      -c cron.use_background_workers=on -c cron.log_run=on \
      -c timezone=UTC -c log_timezone=UTC -c cron.timezone=UTC -c max_worker_processes=8
  ')"
[[ "$container_id" =~ ^[a-f0-9]{64}$ ]]
check_network() {
  test "$(docker_local inspect -f '{{.Id}}' "$container_id")" = "$container_id"
  test "$(docker_local inspect -f '{{.HostConfig.NetworkMode}}' "$container_id")" = none
  test "$(docker_local inspect -f '{{len .HostConfig.PortBindings}}' "$container_id")" = 0
  test "$(docker_local inspect -f '{{.Image}}' "$container_id")" = "$image_id"
  # No mount (including an image-declared volume) is permitted in this fixture.
  test "$(docker_local inspect -f '{{len .Mounts}}' "$container_id")" = 0
}
ready() {
  for _ in {1..60}; do
    if docker_local exec "$container_id" pg_isready -q -h "$socket" -U postgres -d postgres &&
       [[ "$(admin <<< "SELECT current_setting('shared_preload_libraries')='pg_cron' AND EXISTS(SELECT FROM pg_database WHERE datname='$db_name');" 2>/dev/null || true)" = t ]]; then return; fi
    sleep 1
  done
  echo 'dedicated Cron runtime unavailable on exact image' >&2; exit 1
}
expect() {
  local wanted="$1" actual
  actual="$(db <<< "$2")"
  [[ "$actual" == "$wanted" ]] || { printf 'local Cron fixture assertion mismatch stage=%s\n' "$stage" >&2; exit 1; }
}
wait_count() {
  local wanted="$1" query="$2" actual
  for _ in {1..45}; do
    actual="$(db <<< "$query")"
    if [[ "$actual" == "$wanted" ]]; then return; fi
    sleep 1
  done
  printf 'local Cron fixture expected timing observation not reached stage=%s\n' "$stage" >&2; exit 1
}
stage=container_network_guard
check_network
stage=initial_ready
ready
stage=local_database_guard
# Dedicated brand-new database, nonnetwork socket before any test extension.
test "$(admin <<< "SELECT concat_ws('|',current_database(),current_user,session_user,inet_server_addr() IS NULL,current_setting('listen_addresses')='',current_setting('shared_preload_libraries')='pg_cron',EXISTS(SELECT FROM pg_database WHERE datname='$db_name'))")" = 'postgres|postgres|postgres|t|t|t|t'
stage=fixture_install
db < scripts/pr359-cba-local-cron-only-fixture.sql
stage=extension_postconditions
expect '1|t|t|t' "SELECT concat_ws('|',count(*) FILTER(WHERE extname='pg_cron'),NOT EXISTS(SELECT FROM pg_extension WHERE extname='pg_net'),NOT EXISTS(SELECT FROM pg_stat_activity WHERE lower(backend_type) LIKE '%pg_net%' OR lower(backend_type) LIKE '%net worker%'),current_setting('TimeZone')='UTC' AND current_setting('cron.timezone')='UTC') FROM pg_extension;"
cron_version="$(db <<< "SELECT extversion FROM pg_extension WHERE extname='pg_cron';")"
stage=extension_version_format
[[ "$cron_version" =~ ^[0-9]+[.][0-9]+([.][0-9]+)?$ ]]
printf 'PR359_CBA_LOCAL_CRON_EXACT_IMAGE_VERSION image_id=%s pg_cron=%s utc=true pg_net_loaded=false\n' "$image_id" "$cron_version"
stage=manual_baseline
expect 0 'SELECT count(*) FROM cron.job;'
# A: direct manual invocation of the same reusable SQL test function; this is
# external-like metadata only, not HTTP, provider, or platform runtime evidence.
db <<< "INSERT INTO ph_cron_fixture.due_intent SELECT i,statement_timestamp()-interval '5 minutes' FROM generate_series(1,3) i; INSERT INTO ph_cron_fixture.due_intent VALUES(4,statement_timestamp()+interval '1 day');"
expect 2 "SELECT ph_cron_fixture.scan_due('manual_external_like');"
expect 1 "SELECT ph_cron_fixture.scan_due('manual_external_like');"
expect 0 "SELECT ph_cron_fixture.scan_due('manual_external_like');"
expect '3|3' "SELECT concat_ws('|',count(*),count(DISTINCT intent_id)) FROM ph_cron_fixture.receipt WHERE source='manual_external_like';"
stage=first_native_timing
# B: actual pg_cron timed background-worker SQL invocation. Two-second cadence
# applies to this synthetic fixture alone. No catch-up replay of historical slots.
db <<< "INSERT INTO ph_cron_fixture.due_intent SELECT i,statement_timestamp()-interval '5 minutes' FROM generate_series(5,7) i;"
check_network
job="$(db <<< "SELECT cron.schedule('ph_cron_metadata_fixture','2 seconds',\$job\$SELECT ph_cron_fixture.scan_due('native_cron');\$job\$);")"
[[ "$job" =~ ^[0-9]+$ ]]
expect t "SELECT count(*)=1 AND bool_and(jobid=$job AND jobname='ph_cron_metadata_fixture' AND database='$db_name' AND username='postgres' AND command='SELECT ph_cron_fixture.scan_due(''native_cron'');' AND schedule='2 seconds' AND active) FROM cron.job;"
wait_count 3 "SELECT count(*) FROM ph_cron_fixture.receipt WHERE intent_id BETWEEN 5 AND 7 AND source='native_cron';"
wait_count t "SELECT EXISTS(SELECT FROM cron.job_run_details WHERE jobid=$job AND status='succeeded');"
expect '3|3' "SELECT concat_ws('|',count(*),count(DISTINCT intent_id)) FROM ph_cron_fixture.receipt WHERE source='native_cron' AND intent_id BETWEEN 5 AND 7;"
stage=overlap
# Overlap: one manual transaction holds the same scan lock through a scheduled
# wake. Subsequent actual native cron and manual scan consume remaining due
# intents by the same stable key; per-call work remains bounded.
db <<< "INSERT INTO ph_cron_fixture.due_intent SELECT i,statement_timestamp()-interval '5 minutes' FROM generate_series(8,13) i;"
db <<< "BEGIN; SELECT ph_cron_fixture.scan_due('manual_external_like'); SELECT pg_sleep(10); COMMIT;" >/dev/null & manual_pid=$!
wait_count t "SELECT EXISTS(SELECT FROM pg_locks WHERE locktype='advisory' AND classid=1448743929 AND objid=1 AND NOT granted) AND EXISTS(SELECT FROM cron.job_run_details WHERE jobid=$job AND status='running');"
wait "$manual_pid"
wait_count 6 "SELECT count(*) FROM ph_cron_fixture.receipt WHERE intent_id BETWEEN 8 AND 13;"
expect t "SELECT NOT EXISTS(SELECT FROM ph_cron_fixture.audit WHERE selected_count>2);"
stage=pause_backlog
# Pause and create synthetic missed due work, assert it stays pending. Clean
# restart of exact local container keeps durable metadata; fresh scans then
# coalesce currently due work, never manufacture per-minute missed occurrences.
expect t "SELECT cron.unschedule($job);"
expect 0 'SELECT count(*) FROM cron.job;'
# Wait for any previously admitted native run to finish before adding backlog.
wait_count 0 "SELECT count(*) FROM cron.job_run_details WHERE jobid=$job AND end_time IS NULL AND status NOT IN ('succeeded','failed');"
db <<< "INSERT INTO ph_cron_fixture.due_intent SELECT i,statement_timestamp()-interval '20 minutes' FROM generate_series(14,17) i;"
sleep 4
expect 0 "SELECT count(*) FROM ph_cron_fixture.receipt WHERE intent_id BETWEEN 14 AND 17;"
expect 12 "SELECT count(*) FROM ph_cron_fixture.receipt;"
stage=restart
docker_local restart "$container_id" >/dev/null
check_network
ready
stage=restart_postconditions
expect 12 "SELECT count(*) FROM ph_cron_fixture.receipt;"
expect 0 "SELECT count(*) FROM cron.job;"
check_network
job="$(db <<< "SELECT cron.schedule('ph_cron_metadata_fixture','2 seconds',\$job\$SELECT ph_cron_fixture.scan_due('native_cron');\$job\$);")"
[[ "$job" =~ ^[0-9]+$ ]]
expect t "SELECT count(*)=1 AND bool_and(jobid=$job AND jobname='ph_cron_metadata_fixture' AND database='$db_name' AND username='postgres' AND command='SELECT ph_cron_fixture.scan_due(''native_cron'');' AND schedule='2 seconds' AND active) FROM cron.job;"
wait_count 4 "SELECT count(*) FROM ph_cron_fixture.receipt WHERE intent_id BETWEEN 14 AND 17 AND source='native_cron';"
wait_count t "SELECT EXISTS(SELECT FROM cron.job_run_details WHERE jobid=$job AND status='succeeded');"
expect t "SELECT cron.unschedule($job);"
expect 0 'SELECT count(*) FROM cron.job;'
wait_count 0 "SELECT count(*) FROM cron.job_run_details WHERE jobid=$job AND end_time IS NULL AND status NOT IN ('succeeded','failed');"
expect '17|16|16|1|t|t' "SELECT concat_ws('|',
 (SELECT count(*) FROM ph_cron_fixture.due_intent),
 (SELECT count(*) FROM ph_cron_fixture.receipt),
 (SELECT count(DISTINCT intent_id) FROM ph_cron_fixture.receipt),
 (SELECT count(*) FROM ph_cron_fixture.due_intent d WHERE NOT EXISTS(SELECT FROM ph_cron_fixture.receipt r WHERE r.intent_id=d.intent_id) AND d.intent_id=4),
 NOT EXISTS(SELECT FROM ph_cron_fixture.audit WHERE selected_count>2),
 NOT EXISTS(SELECT FROM ph_cron_fixture.receipt WHERE NOT synthetic_only));"
stage=final_cleanup
cleanup
! docker_local container inspect "$container_id" >/dev/null 2>&1
trap - EXIT
echo 'PR359_CBA_LOCAL_CRON_TIMING_FIXTURE_PASS network_none=true actual_cron_sql=true manual_shared_function=true coalesced_due_scan=true actual_lock_overlap=true per_call_bound=2 durable_restart=true pending_future_preserved=true one_receipt_per_intent=true job_removed=true container_removed=true synthetic_only=true business_cadence_verified=false live_actor_verified=false provider_effect_verified=false production_worker_isolation_verified=false activation_authorized=false release_authorized=false'
