#!/usr/bin/env bash
# Strict candidate import on a separately started, unlinked local Supabase stack.
# Never touches a hosted project, skips restore errors, drops existing objects,
# changes managed grants/ownership, or promotes CB-A acceptance.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $# -eq 0 && "${GITHUB_ACTIONS:-}" == true &&
   "${GITHUB_REF:-}" == refs/heads/test/cba-runtime-integration-20261207 &&
   -n "${RUNNER_TEMP:-}" && "${LOCAL_PROJECT:-}" == "$RUNNER_TEMP/pr359-cba-independent-restore" ]] || exit 2
[[ -f "$LOCAL_PROJECT/supabase/config.toml" && ! -e "$LOCAL_PROJECT/supabase/.temp/project-ref" ]] || exit 2
grep -Fxq 'project_id = "pr359-cba-independent-restore"' "$LOCAL_PROJECT/supabase/config.toml"
[[ -z "$(find "$LOCAL_PROJECT/supabase/migrations" -maxdepth 1 -name '*.sql' -print)" ]] || exit 2
package="$RUNNER_TEMP/cba-independent-input"
[[ -d "$package" && ! -L "$package" ]]
(cd "$package" && sha256sum --strict -c SHA256SUMS)
grep -Fxq "commit=$(git rev-parse HEAD)" "$package/manifest.txt"
grep -Fxq 'release_authorized=false' "$package/manifest.txt"
container=supabase_db_pr359-cba-independent-restore
docker_local() { docker --host unix:///var/run/docker.sock "$@"; }
[[ "$(docker_local inspect -f '{{.Name}}' "$container")" == "/$container" &&
   "$(docker_local inspect -f '{{.State.Running}}' "$container")" == true ]] || exit 2
container="$(docker_local inspect -f '{{.Id}}' "$container")"
[[ "$container" =~ ^[a-f0-9]{64}$ ]] || exit 2
sql() { docker_local exec -i "$container" psql -X -w -h /var/run/postgresql -U postgres -d postgres -v ON_ERROR_STOP=1 "$@"; }
# No cleanup of existing app objects is permitted. Verify the expected managed
# starting namespace, absence of private app namespaces, and no business tables.
preflight="$(sql -qAt -c "SELECT current_database()='postgres' AND NOT pg_is_in_recovery() AND EXISTS(SELECT 1 FROM pg_namespace WHERE nspname='public' AND pg_get_userbyid(nspowner)='pg_database_owner') AND NOT EXISTS(SELECT 1 FROM pg_namespace WHERE nspname IN ('private','powerhub_private')) AND to_regclass('public.subscribers') IS NULL AND to_regclass('public.payments') IS NULL AND to_regclass('auth.users') IS NOT NULL;" </dev/null)"
[[ "$preflight" == t ]] || { echo PR359_CBA_INDEPENDENT_RESTORE_BASELINE_BLOCKED >&2; exit 1; }
work="$(mktemp -d "$RUNNER_TEMP/cba-import.XXXXXX")"
trap 'rm -f -- "$work/import.sql" "$work/catalog.json" "$work/restored.sql" "$work/baseline-public.sql"; rmdir -- "$work"' EXIT
# Capture fresh provider defaults without modifying them. The temporary
# import adapter refuses any difference, and final dump parity includes them.
docker_local exec "$container" pg_dump -w -h /var/run/postgresql -U postgres -d postgres \
 --schema-only --schema=public --strict-names --format=plain --no-comments --no-security-labels \
 > "$work/baseline-public.sql"
node scripts/pr359-cba-prepare-independent-restore.mjs "$package/application-schema.sql" "$work/baseline-public.sql" "$work/import.sql"
# Reproduce only the explicit extension prerequisite from historical migration
# 20261105184832_powerhub_company_account_history_trigram_search.sql.
# The selected application schemas do not carry extension installation DDL.
# Do not relocate or replace a conflicting installation, or grant privileges.
sql -qAt <<'SQL'
BEGIN;
DO $extension_prerequisite$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_namespace WHERE nspname='extensions')
 THEN RAISE EXCEPTION 'CB_A_INDEPENDENT_RESTORE_EXTENSIONS_SCHEMA_MISSING'; END IF;
 IF EXISTS(SELECT 1 FROM pg_extension e JOIN pg_namespace n ON n.oid=e.extnamespace
    WHERE e.extname='pg_trgm' AND n.nspname<>'extensions')
 THEN RAISE EXCEPTION 'CB_A_INDEPENDENT_RESTORE_PG_TRGM_SCHEMA_MISMATCH'; END IF;
END $extension_prerequisite$;
CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA extensions;
DO $extension_verify$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_extension e JOIN pg_namespace n ON n.oid=e.extnamespace
     JOIN pg_opclass c ON c.opcnamespace=n.oid JOIN pg_am a ON a.oid=c.opcmethod
     WHERE e.extname='pg_trgm' AND n.nspname='extensions' AND c.opcname='gin_trgm_ops' AND a.amname='gin')
 THEN RAISE EXCEPTION 'CB_A_INDEPENDENT_RESTORE_PG_TRGM_PREREQUISITE_MISSING'; END IF;
END $extension_verify$;
COMMIT;
SQL
echo PR359_CBA_INDEPENDENT_RESTORE_PG_TRGM_PREREQUISITE_PASS
echo PR359_CBA_INDEPENDENT_RESTORE_BEGIN
# Use the existing owner context, no escalation or error suppression. If any
# dependency, owner, ACL, or schema definition fails, rollback the entire import.
sql --single-transaction -q -f - < "$work/import.sql"
echo PR359_CBA_INDEPENDENT_RESTORE_SQL_PASS
sql -qAt < scripts/pr359-cba-candidate-catalog.sql > "$work/catalog.json"
docker_local exec "$container" pg_dump -w -h /var/run/postgresql -U postgres -d postgres \
 --schema-only --schema=public --schema=private --schema=powerhub_private --strict-names --format=plain --no-comments --no-security-labels \
 > "$work/restored.sql"
node --input-type=module - "$package" "$work" <<'JS'
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {join} from "node:path";
import {schemaComparisonDigest} from "./scripts/pr359-cba-compare-schema-packages.mjs";
const [source,restored]=process.argv.slice(2);
const read=(d,n)=>readFileSync(join(d,n));
assert.deepEqual(JSON.parse(read(restored,"catalog.json")),JSON.parse(read(source,"candidate-catalog.json")),"independent restore identity mismatch");
assert.equal(schemaComparisonDigest(read(restored,"restored.sql")),schemaComparisonDigest(read(source,"application-schema.sql")),"independent restore schema or ACL mismatch");
console.log("PR359_CBA_INDEPENDENT_RESTORE_CATALOG_DDL_ACL_PARITY_PASS; extracted schema scope only");
JS
sql -qAt <<'SQL'
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
DO $clean$
BEGIN
 IF EXISTS(SELECT 1 FROM public.subscribers)
 OR EXISTS(SELECT 1 FROM public.meter_readings)
 OR EXISTS(SELECT 1 FROM public.invoices)
 OR EXISTS(SELECT 1 FROM public.payments)
 OR EXISTS(SELECT 1 FROM public.account_transactions)
 OR EXISTS(SELECT 1 FROM public.offline_sync_operations)
 OR EXISTS(SELECT 1 FROM public.notification_messages)
 OR EXISTS(SELECT 1 FROM public.powerhub_message_automation_runs)
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_events_v2)
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_targets_v2)
 THEN RAISE EXCEPTION 'CB_A_INDEPENDENT_RESTORE_NONEMPTY_BOUNDARY'; END IF;
END $clean$;
ROLLBACK;
SQL
echo 'PR359_CBA_INDEPENDENT_RESTORE_EMPTY_BOUNDARY_PASS; FULL_SCHEMA_ACCEPTANCE=FALSE; CB_A_FINAL_APPROVED=FALSE'
