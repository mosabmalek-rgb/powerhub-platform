#!/usr/bin/env bash
# Mock Docker protocol only: no real database, no hosted access.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export CBA_TEST_LOG="$work/log"
cat > "$work/docker" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1 $2" == '--host unix:///var/run/docker.sock' ]]
shift 2
if [[ "$1" == inspect ]]; then
  case "$3" in
    '{{.Name}}') echo /supabase_db_pr359-cba-local-schema;;
    '{{.State.Running}}') echo true;;
    '{{.Id}}') printf '%064d\n' 1;;
    *) if [[ "$CASE" == wrong_network ]]; then echo bridge; else echo pr359-shadow-stack-0123456789ab; fi;;
  esac
  exit
fi
[[ "$1" == exec ]]; shift
[[ "$1" != -i ]] || shift
[[ "$1" == "$(printf '%064d' 1)" ]]; shift
printf '%s\n' "$1" >> "$CBA_TEST_LOG"
case "$1" in
  createdb) [[ "$CASE" != existing ]];;
  pg_dump) printf mock; [[ "$CASE" != dump_failure ]];;
  pg_restore) cat >/dev/null; [[ "$CASE" != restore_failure ]];;
  dropdb) ;;
  psql)
    input=$(cat)
    if [[ "$*" == *'-At -F |'* ]]; then
      for label in plain offline opening deposit lifecycle bulk; do
        [[ "$CASE" != missing || "$label" != lifecycle ]] || continue
        anchor=t; delegate=''
        [[ "$label" != deposit ]] || delegate=t
        if [[ "$CASE" == delegate && "$label" == deposit ]]; then delegate=f; fi
        if [[ "$CASE" == anchor && "$label" == opening ]]; then anchor=f; fi
        printf '%s|signature|t|%s|%s\n' "$label" "$anchor" "$delegate"
      done
    else
      [[ "$CASE" != install_failure ]] || exit 1
    fi;;
  *) exit 99;;
esac
MOCK
chmod +x "$work/docker"
export PATH="$work:$PATH"
bash -n scripts/pr359-cba-compose-local.sh
run_case() {
  export CASE="$1"; local expected="$2"; shift 2
  : > "$CBA_TEST_LOG"
  if bash scripts/pr359-cba-compose-local.sh "$@" > "$work/out" 2>&1; then actual=pass; else actual=fail; fi
  [[ "$actual" == "$expected" ]] || { cat "$work/out"; exit 1; }
  if [[ "$expected" == pass ]]; then grep -q 'PR359_CBA_LOCAL_COMPOSITION_ONLY' "$work/out"; fi
  case "$CASE" in
    existing) ! grep -q '^dropdb$' "$CBA_TEST_LOG";;
    wrong_network|external|bad_mode) [[ ! -s "$CBA_TEST_LOG" ]];;
    missing|delegate|anchor) [[ $(grep -c '^psql$' "$CBA_TEST_LOG") == 1 ]]; grep -q '^dropdb$' "$CBA_TEST_LOG";;
    *) [[ $(grep -c '^dropdb$' "$CBA_TEST_LOG") == 1 ]];;
  esac
  printf 'PASS mock case %s\n' "$CASE"
}
run_case historical pass historical supabase_db_pr359-cba-local-schema
run_case restored pass restored 000000000001
run_case wrong_network fail restored 000000000001
run_case external fail historical 'postgres://external.invalid/db'
run_case bad_mode fail invalid supabase_db_pr359-cba-local-schema
for c in existing dump_failure restore_failure missing delegate anchor install_failure; do
  run_case "$c" fail historical supabase_db_pr359-cba-local-schema
done
echo PR359_CBA_COMPOSE_MOCK_PROTOCOL_PASS
