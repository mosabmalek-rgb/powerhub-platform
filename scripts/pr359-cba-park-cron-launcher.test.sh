#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export TEST_LOG="$work/log"
export GITHUB_ACTIONS=true GITHUB_REF=refs/heads/test/cba-runtime-integration-20261207 RUNNER_TEMP="$work"
cat > "$work/docker" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1 $2" == '--host unix:///var/run/docker.sock' ]]
shift 2
id="$(printf 'a%.0s' {1..64})"
case "$1" in
  inspect)
    [[ "$#" == 4 && "$2" == -f ]]
    echo inspect >> "$TEST_LOG"
    name="$4"
    if [[ "$SCENARIO" == wrong-container ]]; then name=unknown; fi
    printf '/%s|true|%s\n' "$name" "$id";;
  restart)
    [[ "$*" == "restart --timeout 45 $id" ]]
    echo restart >> "$TEST_LOG";;
  exec)
    [[ "$2" == -i && "$3" == "$id" ]]
    sql="${*: -1}"
    case "$sql" in
      *pg_control_system*)
        if [[ "$SCENARIO" == changed-identity ]] && grep -qx restart "$TEST_LOG"; then echo '42|2'; else echo '42|1'; fi;;
      *'pr359_runtime_integration_test'*)
        if [[ "$SCENARIO" == jobs-active || "$SCENARIO" == unexpected-net-target ]]; then echo f; else echo t; fi;;
      'CREATE DATABASE pr359_cba_cron_idle WITH TEMPLATE template0;') echo create >> "$TEST_LOG";;
      *"to_regnamespace('cron')"*)
        [[ "$*" == *"-d pr359_cba_cron_idle"* ]]
        if [[ "$SCENARIO" == idle-has-cron || "$SCENARIO" == idle-has-net ]]; then echo f; else echo t; fi;;
      "ALTER SYSTEM SET cron.database_name = 'pr359_cba_cron_idle';") echo configure-cron >> "$TEST_LOG";;
      "ALTER SYSTEM SET pg_net.database_name = 'pr359_cba_cron_idle';") echo configure-net >> "$TEST_LOG";;
      *'pg_stat_activity'*)
        grep -qx restart "$TEST_LOG"
        if [[ "$SCENARIO" == launcher-remains || "$SCENARIO" == net-remains || "$SCENARIO" == net-not-in-idle ]]; then echo f; else echo t; fi;;
      *) exit 3;;
    esac;;
  *) exit 3;;
esac
MOCK
printf '#!/usr/bin/env bash\nexit 0\n' > "$work/sleep"
chmod +x "$work/docker" "$work/sleep"
export PATH="$work:$PATH"
run_case() {
  export SCENARIO="$1" LOCAL_PROJECT="$work/$2"
  mkdir -p "$LOCAL_PROJECT/supabase/.temp"
  printf 'project_id = "%s"\n' "$2" > "$LOCAL_PROJECT/supabase/config.toml"
  : > "$TEST_LOG"
  if [[ "$SCENARIO" == linked ]]; then : > "$LOCAL_PROJECT/supabase/.temp/project-ref"; fi
  if bash scripts/pr359-cba-park-cron-launcher.sh "$2" > "$work/out" 2>&1; then actual=pass; else actual=fail; fi
  rm -f "$LOCAL_PROJECT/supabase/.temp/project-ref"
  [[ "$actual" == "$3" ]] || { cat "$work/out"; exit 1; }
  [[ "$(paste -sd, "$TEST_LOG")" == "$4" ]] || { cat "$TEST_LOG"; exit 1; }
  if [[ "$actual" == pass ]]; then grep -q PR359_CBA_CRON_PARK_PASS "$work/out"; fi
}
run_case success pr359-cba-local-schema pass inspect,create,configure-cron,configure-net,restart
run_case success pr359-cba-independent-restore pass inspect,create,configure-cron,configure-net,restart
run_case linked pr359-cba-local-schema fail ''
run_case unsafe unknown fail ''
run_case wrong-container pr359-cba-local-schema fail inspect
run_case jobs-active pr359-cba-local-schema fail inspect
run_case idle-has-cron pr359-cba-local-schema fail inspect,create
run_case changed-identity pr359-cba-local-schema fail inspect,create,configure-cron,configure-net,restart
run_case launcher-remains pr359-cba-local-schema fail inspect,create,configure-cron,configure-net,restart
run_case unexpected-net-target pr359-cba-local-schema fail inspect
run_case idle-has-net pr359-cba-local-schema fail inspect,create
run_case net-remains pr359-cba-local-schema fail inspect,create,configure-cron,configure-net,restart
run_case net-not-in-idle pr359-cba-local-schema fail inspect,create,configure-cron,configure-net,restart
echo PR359_CBA_CRON_PARK_MOCK_PASS
