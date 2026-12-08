#!/usr/bin/env bash
# Candidate-only composition. Never performs a hosted export or approves a restore.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# -eq 2 ]] || { echo 'Usage: pr359-cba-compose-local.sh historical|historical-candidate|restored container' >&2; exit 2; }
kind="$1"; source="$2"
[[ "$kind" == historical || "$kind" == historical-candidate || "$kind" == restored ]] || exit 2
[[ "$source" =~ ^[a-f0-9]{12,64}$ || "$source" == supabase_db_pr359-cba-local-schema ]] || exit 2
# Explicit local engine and database Unix socket; no database URL or credentials accepted.
docker_local() { docker --host unix:///var/run/docker.sock "$@"; }
name="$(docker_local inspect -f '{{.Name}}' "$source")"
[[ "$(docker_local inspect -f '{{.State.Running}}' "$source")" == true ]] || exit 2
if [[ "$kind" == historical || "$kind" == historical-candidate ]]; then
  [[ "$name" == /supabase_db_pr359-cba-local-schema ]] || exit 2
else
  [[ "$name" == /supabase_db_* ]] || exit 2
  networks="$(docker_local inspect -f '{{range $name, $value := .NetworkSettings.Networks}}{{println $name}}{{end}}' "$source")"
  [[ "$networks" =~ ^pr359-shadow-stack-[a-f0-9]{12}$ ]] || exit 2
fi
# Pin the actual container before issuing database commands.
source="$(docker_local inspect -f '{{.Id}}' "$source")"
[[ "$source" =~ ^[a-f0-9]{64}$ ]] || exit 2
clone=pr359_runtime_integration_test
created=false
cleanup() {
  if [[ "$created" == true ]]; then
    docker_local exec "$source" dropdb -w -h /var/run/postgresql -U postgres "$clone" || return 1
  fi
}
trap cleanup EXIT
# Never reuse or drop a pre-existing database. Clone only on the disposable stack.
docker_local exec "$source" createdb -w -h /var/run/postgresql -U postgres "$clone"
created=true
docker_local exec "$source" pg_dump -w -h /var/run/postgresql -U postgres -d postgres -Fc |
  docker_local exec -i "$source" pg_restore -w -h /var/run/postgresql -U postgres -d "$clone" --exit-on-error
sql() { docker_local exec -i "$source" psql -X -w -h /var/run/postgresql -U postgres -d "$clone" -v ON_ERROR_STOP=1 "$@"; }
# Census is read-only; fail before candidate installation on missing writer prerequisites.
rows="$(sql -At -F '|' < supabase/tests/pr359_cba_writer_catalog_preflight.sql)"
printf '%s\n' "$rows" | awk -F '|' '
  NF != 5 || $3 != "t" || $4 != "t" { bad=1 }
  $1 == "deposit" && $5 != "t" { bad=1 }
  $1 !~ /^(plain|offline|opening|deposit|lifecycle|bulk)$/ || seen[$1]++ { bad=1 }
  END { if (NR != 6 || bad) exit 1 }
' || { echo 'PR359_CBA_WRITER_PREREQUISITES_BLOCKED' >&2; exit 1; }
echo PR359_CBA_WRITER_PREREQUISITES_PASS
writer_acl_before="$(sql -qAt < supabase/tests/pr359_cba_composed_writer_acl.sql)"
[[ "$writer_acl_before" =~ ^[a-f0-9]{32}$ ]] || exit 1
echo PR359_CBA_WRITER_ACL_PREFLIGHT_PASS
sql < docs/security/pr359-cb-a-runtime-integration-draft-20261207.sql
echo "PR359_CBA_LOCAL_DRAFT_INSTALL_PASS source=$kind"
if [[ "$kind" == historical ]]; then
  echo PR359_CBA_HISTORICAL_SCHEMA_DRAFT_INSTALL_PASS
elif [[ "$kind" == historical-candidate ]]; then
  echo PR359_CBA_NONAUTHORITATIVE_HISTORICAL_CANDIDATE_DRAFT_INSTALL_PASS
fi
sql < supabase/tests/pr359_cba_composed_catalog_assert.sql
writer_acl_after="$(sql -qAt < supabase/tests/pr359_cba_composed_writer_acl.sql)"
[[ "$writer_acl_after" == "$writer_acl_before" ]] || { echo PR359_CBA_WRITER_OWNER_OR_ACL_DRIFT >&2; exit 1; }
echo PR359_CBA_COMPOSED_WRITER_OWNER_ACL_PARITY_PASS
sql < supabase/tests/pr359_cba_composed_runtime_role.sql
cleanup
created=false
trap - EXIT
echo 'PR359_CBA_LOCAL_COMPOSITION_ONLY; FULL_SCHEMA_ACCEPTANCE=FALSE; CB_A_FINAL_APPROVED=FALSE'
