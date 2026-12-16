#!/usr/bin/env bash
# Park both background workers outside the template after replay. Disposable CI only.
set -euo pipefail
[[ $# -eq 1 && "${GITHUB_ACTIONS:-}" == true &&
   "${GITHUB_REF:-}" == refs/heads/test/cba-runtime-integration-20261207 &&
   -n "${RUNNER_TEMP:-}" ]] || exit 2
case "$1" in
  pr359-cba-local-schema|pr359-cba-independent-restore) project="$1";;
  *) exit 2;;
esac
[[ "${LOCAL_PROJECT:-}" == "$RUNNER_TEMP/$project" &&
   -f "$LOCAL_PROJECT/supabase/config.toml" &&
   ! -e "$LOCAL_PROJECT/supabase/.temp/project-ref" &&
   ! -L "$LOCAL_PROJECT/supabase/.temp/project-ref" ]] || exit 2
grep -Fxq "project_id = \"$project\"" "$LOCAL_PROJECT/supabase/config.toml"
docker_local() { docker --host unix:///var/run/docker.sock "$@"; }
name="supabase_db_$project"
readiness="$(docker_local inspect -f '{{.Name}}|{{.State.Running}}|{{.Id}}' "$name")"
IFS='|' read -r observed running id <<< "$readiness"
[[ "$observed" == "/$name" && "$running" == true && "$id" =~ ^[a-f0-9]{64}$ ]] || exit 2
admin() {
  local db="$1"; shift
  docker_local exec -i "$id" psql -X -w -h /var/run/postgresql \
    -U supabase_admin -d "$db" -v ON_ERROR_STOP=1 -qAt "$@" </dev/null
}
identity_sql="SELECT system_identifier::text || '|' || (SELECT oid::text FROM pg_database WHERE datname='postgres' AND datallowconn) FROM pg_control_system();"
ready_sql="SELECT NOT pg_is_in_recovery()
 AND current_user='supabase_admin'
 AND EXISTS (SELECT 1 FROM pg_roles WHERE rolname=current_user AND rolsuper)
 AND current_setting('cron.launch_active_jobs',true)='off'
 AND current_setting('cron.database_name',true)='postgres'
 AND current_setting('pg_net.database_name',true)='postgres'
 AND EXISTS (SELECT 1 FROM pg_settings WHERE name='pg_net.database_name' AND NOT pending_restart)
 AND EXISTS (SELECT 1 FROM pg_settings WHERE name='cron.database_name' AND context='postmaster' AND NOT pending_restart)
 AND NOT EXISTS (SELECT 1 FROM pg_database WHERE datname IN ('pr359_cba_cron_idle','pr359_runtime_integration_test'));"
[[ "$(admin template1 -c "$ready_sql")" == t ]] || { echo PR359_CBA_CRON_PARK_PREFLIGHT_BLOCKED >&2; exit 1; }
before="$(admin template1 -c "$identity_sql")"
[[ "$before" =~ ^[0-9]+[|][0-9]+$ ]] || exit 1
admin template1 -c 'CREATE DATABASE pr359_cba_cron_idle WITH TEMPLATE template0;'
idle_sql="SELECT current_database()='pr359_cba_cron_idle' AND to_regnamespace('cron') IS NULL
 AND to_regnamespace('net') IS NULL
 AND NOT EXISTS (SELECT 1 FROM pg_extension WHERE extname IN ('pg_cron','pg_net'));"
[[ "$(admin pr359_cba_cron_idle -c "$idle_sql")" == t ]] || exit 1

# One restart applies the cron target and starts pg_net in a separate database.
# pg_net v0.20.4 skips processing without its queue schema/tables (worker.c).
# Leave job launching disabled and leave both extensions in postgres untouched.
admin template1 -c "ALTER SYSTEM SET cron.database_name = 'pr359_cba_cron_idle';"
admin template1 -c "ALTER SYSTEM SET pg_net.database_name = 'pr359_cba_cron_idle';"
docker_local restart --timeout 45 "$id" >/dev/null
after_sql="SELECT NOT pg_is_in_recovery()
 AND current_setting('cron.database_name',true)='pr359_cba_cron_idle'
 AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle'
 AND current_setting('cron.launch_active_jobs',true)='off'
 AND NOT EXISTS (SELECT 1 FROM pg_settings WHERE name IN ('cron.database_name','pg_net.database_name') AND pending_restart)
 AND NOT EXISTS (SELECT 1 FROM pg_stat_activity WHERE datname='postgres'
   AND (backend_type='pg_cron launcher' OR backend_type LIKE 'pg_net %' OR application_name LIKE 'pg_net %'))
 AND EXISTS (SELECT 1 FROM pg_stat_activity WHERE datname='pr359_cba_cron_idle'
   AND (backend_type LIKE 'pg_net %' OR application_name LIKE 'pg_net %'));"
ok=false
for ((i=0; i<60; i++)); do
  if result="$(admin template1 -c "$after_sql" 2>/dev/null)" && [[ "$result" == t ]]; then
    ok=true
    break
  fi
  sleep 0.5
done
[[ "$ok" == true && "$(admin template1 -c "$identity_sql")" == "$before" &&
   "$(admin pr359_cba_cron_idle -c "$idle_sql")" == t ]] ||
  { echo PR359_CBA_CRON_PARK_VERIFY_FAILED >&2; exit 1; }
echo 'PR359_CBA_CRON_PARK_PASS; original database preserved; cron jobs disabled and pg_net isolated from source queues'
