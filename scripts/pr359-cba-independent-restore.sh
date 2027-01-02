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
# The independent stack has not run the historical probe's cron-disable step.
# Apply the same local-only worker safety boundary before importing application DDL.
# No job metadata is installed or executed here.
local_admin() { docker_local exec -i "$container" psql -X -w -h /var/run/postgresql -U supabase_admin -d postgres -v ON_ERROR_STOP=1 -qAt "$@"; }
[[ "$(local_admin -c "SELECT current_user='supabase_admin' AND EXISTS(SELECT 1 FROM pg_roles WHERE rolname=current_user AND rolsuper) AND EXISTS(SELECT 1 FROM pg_settings WHERE name='cron.launch_active_jobs' AND context='sighup');" </dev/null)" == t ]] ||
 { echo 'PR359_CBA_INDEPENDENT_CRON_PREREQUISITES_BLOCKED' >&2; exit 1; }
local_admin -c "ALTER SYSTEM SET cron.launch_active_jobs = 'off';" </dev/null
[[ "$(local_admin -c 'SELECT pg_reload_conf();' </dev/null)" == t ]]
for ((attempt=0; attempt<50; attempt++)); do
 if [[ "$(sql -qAt -c "SELECT current_setting('cron.launch_active_jobs',true)='off';" </dev/null)" == t ]]; then break; fi
 sleep 0.2
done
[[ "$(sql -qAt -c "SELECT current_setting('cron.launch_active_jobs',true)='off';" </dev/null)" == t ]] ||
 { echo 'PR359_CBA_INDEPENDENT_CRON_WORKER_NOT_DISABLED' >&2; exit 1; }
bash scripts/pr359-cba-park-cron-launcher.sh pr359-cba-independent-restore; echo 'PR359_CBA_INDEPENDENT_CRON_WORKER_DISABLED; disposable only'
work="$(mktemp -d "$RUNNER_TEMP/cba-import.XXXXXX")"
trap 'rm -f -- "$work/repaired-source.json" "$work/repaired-peer-catalog.json" "$work/repaired-peer-dump.sql" "$work/repaired-peer-empty.txt" "$work/import.sql" "$work/catalog.json" "$work/restored.sql" "$work/baseline-public.sql" "${work}/baseline-catalog.json" "$work/reference-seed-committed-local.sql" "$work/reference-seed-committed-observed.json" "${work}/reference-seed-committed-counts.json" "$work/runtime-clone-catalog.json" "$work/runtime-clone-seed.json" "$work/provisioning-overlay-before.json" "$work/provisioning-overlay-after.json" "$work/provisioning-overlay-evidence.json" "$work/provider-before.json" "$work/provider-after.json" "$work/provider-restore-evidence.json" "$work/provider-components-before.json" "$work/provider-components-after.json" "$work/local-realtime-rollback.json" "$work/local-offline-issuer-fence.json" "$work/local-offline-issuer-race.json" "$work/local-a2-legacy-window.log" "$work/local-a2-dispatch-boundary.log" "$work/local-a2-overdue-projected.sql" "$work/local-a2-hosted-legacy-counts.sql" "$work/local-a2-legacy-refund-proof.txt" "$work/local-v2-preflight.json" "$work/local-staff-capacity-race.json" "$work/local-accounting-document-closure.json" "$work/local-collector-race.json" "$work/local-finance-fk-replay.log" "$work/restored-lock-cohort.txt" "$work/restored-target-catalog-readiness.json"; rmdir -- "$work"' EXIT
# Capture fresh provider defaults without modifying them. The temporary
# import adapter refuses any difference, and final dump parity includes them.
docker_local exec "$container" pg_dump -w -h /var/run/postgresql -U postgres -d postgres \
 --schema-only --schema=public --strict-names --format=plain --no-comments --no-security-labels \
 > "$work/baseline-public.sql"
sql -qAt < scripts/pr359-cba-candidate-catalog.sql > "$work/baseline-catalog.json"
node scripts/pr359-cba-prepare-independent-restore.mjs "$package/application-schema.sql" "$work/baseline-public.sql" "$package/candidate-catalog.json" "$work/baseline-catalog.json" "$work/import.sql"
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
# Provider prerequisites observed in the verified application dump:
# auth.uid, auth.users, realtime.broadcast_changes, realtime.send,
# extensions.digest and extensions.gin_trgm_ops. Record only a digest,
# never provider definitions or data. Verify their metadata is unchanged
# across the disposable application import.
sql -qAt < scripts/pr359-cba-provider-fingerprint.sql > "$work/provider-before.json"; sql -qAt < scripts/pr359-cba-provider-components.sql > "$work/provider-components-before.json"
node scripts/pr359-cba-provider-fingerprint.mjs "$work/provider-before.json" "$work/provider-before.json" >/dev/null
bash scripts/pr359-cba-restore-repaired-peer.sh "$work"
echo PR359_CBA_INDEPENDENT_RESTORE_BEGIN
# Use the existing owner context, no escalation or error suppression. If any
# dependency, owner, ACL, or schema definition fails, rollback the entire import.
# Negative control: an effective-role change must stop the identical guard
# before the following statement executes. This session contains no import DDL.
if role_rejection="$(
  {
    echo 'SET LOCAL ROLE service_role;'
    cat scripts/pr359-cba-import-role-observation.sql
    echo "SELECT 'CB_A_DISPOSABLE_IMPORT_GUARD_WAS_BYPASSED';"
  } | sql --single-transaction -q -f - 2>&1
)"; then
  echo 'CB_A_DISPOSABLE_IMPORT_ROLE_NEGATIVE_NOT_REJECTED' >&2
  exit 1
fi
if [[ "$role_rejection" != *CB_A_DISPOSABLE_IMPORT_ROLE_MISMATCH* ||
      "$role_rejection" == *CB_A_DISPOSABLE_IMPORT_GUARD_WAS_BYPASSED* ]]; then
  printf '%s\n' "$role_rejection" >&2
  exit 1
fi
echo PR359_CBA_DISPOSABLE_IMPORT_WRONG_EFFECTIVE_ROLE_REJECTED
cat scripts/pr359-cba-import-role-observation.sql "$work/import.sql" | sql --single-transaction -q -f -
echo PR359_CBA_INDEPENDENT_RESTORE_SQL_PASS
sql -qAt < scripts/pr359-cba-provider-fingerprint.sql > "$work/provider-after.json"; sql -qAt < scripts/pr359-cba-provider-components.sql > "$work/provider-components-after.json"; cmp -s "$work/provider-components-before.json" "$work/provider-components-after.json"
node scripts/pr359-cba-provider-fingerprint.mjs "$work/provider-before.json" "$work/provider-after.json" "$work/provider-restore-evidence.json"
echo PR359_CBA_MANAGED_PREREQUISITES_PRESERVED count=6
sql < supabase/tests/pr359_cba_historical_acl_boundary.sql
sql -qAt < scripts/pr359-cba-candidate-catalog.sql > "$work/catalog.json"
docker_local exec "$container" pg_dump -w -h /var/run/postgresql -U postgres -d postgres \
 --schema-only --schema=public --schema=private --schema=powerhub_private --strict-names --format=plain --no-comments --no-security-labels \
 > "$work/restored.sql"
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
 OR EXISTS(SELECT 1 FROM public.invoice_lines)
 OR EXISTS(SELECT 1 FROM public.invoice_share_links)
 OR EXISTS(SELECT 1 FROM public.payment_documentation_requests)
 OR EXISTS(SELECT 1 FROM public.subscriber_balance_ledger)
 OR EXISTS(SELECT 1 FROM public.company_account_movement_operations)
 OR EXISTS(SELECT 1 FROM public.financial_supplier_payment_corrections)
 OR EXISTS(SELECT 1 FROM public.supplier_payments)
 OR EXISTS(SELECT 1 FROM public.supplier_payment_allocations)
 OR EXISTS(SELECT 1 FROM public.powerhub_message_campaigns)
 OR EXISTS(SELECT 1 FROM public.powerhub_message_campaign_recipients)
 OR EXISTS(SELECT 1 FROM public.powerhub_user_notifications)
 OR EXISTS(SELECT 1 FROM public.mobile_subscriber_change_log)
 OR EXISTS(SELECT 1 FROM public.inventory_stock_movements)
 OR EXISTS(SELECT 1 FROM public.inventory_stock_transfers)
 OR EXISTS(SELECT 1 FROM public.inventory_stocktake_lines)
 OR EXISTS(SELECT 1 FROM public.inventory_stocktakes)
 OR EXISTS(SELECT 1 FROM public.powerhub_inventory_stocktake_count_operations)
 OR EXISTS(SELECT 1 FROM public.generator_fuel_events)
 OR EXISTS(SELECT 1 FROM public.generator_fuel_readings)
 OR EXISTS(SELECT 1 FROM public.generator_maintenance_audit_events)
 OR EXISTS(SELECT 1 FROM public.generator_maintenance_work_orders)
 OR EXISTS(SELECT 1 FROM public.generator_maintenance_work_order_parts)
 OR EXISTS(SELECT 1 FROM public.payroll_runs)
 OR EXISTS(SELECT 1 FROM public.payroll_items)
 OR EXISTS(SELECT 1 FROM public.employee_adjustment_repayments)
 OR EXISTS(SELECT 1 FROM public.employee_adjustments)
 OR EXISTS(SELECT 1 FROM public.employee_attendance)
 OR EXISTS(SELECT 1 FROM public.financial_gl_entries)
 OR EXISTS(SELECT 1 FROM public.financial_gl_lines)
 OR EXISTS(SELECT 1 FROM public.financial_gl_opening_batches)
 OR EXISTS(SELECT 1 FROM public.financial_gl_opening_lines)
 OR EXISTS(SELECT 1 FROM public.financial_gl_opening_evidence)
 OR EXISTS(SELECT 1 FROM public.financial_gl_opening_document_custody)
 OR EXISTS(SELECT 1 FROM public.financial_accrual_journals)
 OR EXISTS(SELECT 1 FROM public.financial_settlements)
 OR EXISTS(SELECT 1 FROM public.supplier_ledger_entries)
 OR EXISTS(SELECT 1 FROM public.powerhub_offline_number_claims)
 OR EXISTS(SELECT 1 FROM public.powerhub_offline_number_grants)
 OR EXISTS(SELECT 1 FROM public.powerhub_quota_alerts)
 THEN RAISE EXCEPTION 'CB_A_INDEPENDENT_RESTORE_NONEMPTY_BOUNDARY'; END IF;
END $clean$;
ROLLBACK;
SQL
echo 'PR359_CBA_INDEPENDENT_RESTORE_EMPTY_BOUNDARY_PASS relations=49; FULL_SCHEMA_ACCEPTANCE=FALSE; CB_A_FINAL_APPROVED=FALSE'
node scripts/pr359-cba-restore-parity.mjs "$package" "$work" "$RUNNER_TEMP/cba-independent-parity-report.json"
node scripts/pr359-cba-verify-repaired-peer.mjs "$work" "$RUNNER_TEMP/cba-package-repair-disposable-restore.json"
# A schema-only baseline must contain no rows in any application table, not
# just the previously selected operational boundary. Use the verified catalog
# identity list and a read-only transaction; never inspect managed schemas.
expected_tables="$(node -e '
 const c=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));
 const t=c.objects.filter(o=>o.kind==="relation"&&["r","p"].includes(o.relkind));
 if(!t.length||t.some(o=>!["public","private","powerhub_private"].includes(o.schema)||o.extension_name))process.exit(2);
 process.stdout.write(String(t.length));
' "$package/candidate-catalog.json")"
actual_tables="$(sql -qAt <<'SQL'
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
DO $all_empty$
DECLARE t record; has_rows boolean;
BEGIN
 FOR t IN SELECT n.nspname,c.relname FROM pg_class c
 JOIN pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname IN ('public','private','powerhub_private') AND c.relkind IN ('r','p')
 ORDER BY n.nspname,c.relname
 LOOP
  EXECUTE format('SELECT EXISTS(SELECT 1 FROM %I.%I)',t.nspname,t.relname) INTO has_rows;
  IF has_rows THEN RAISE EXCEPTION 'CB_A_SCHEMA_ONLY_BASELINE_NOT_EMPTY'; END IF;
 END LOOP;
END $all_empty$;
SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE n.nspname IN ('public','private','powerhub_private') AND c.relkind IN ('r','p');
ROLLBACK;
SQL
)"
[[ "$expected_tables" =~ ^[1-9][0-9]*$ && "$actual_tables" == "$expected_tables" ]] || { echo PR359_CBA_FULL_EMPTY_BOUNDARY_COUNT_MISMATCH >&2; exit 1; }
echo "PR359_CBA_INDEPENDENT_RESTORE_FULL_EMPTY_BOUNDARY_PASS tables=$actual_tables; schema-only; seed acceptance separate"

# Prove the minimal catalog/feature bootstrap on this independent schema
# without persisting rows, modifying ACLs, or introducing a synthetic identity.
# The payload is checked by the source package hash and parsed by psql's
# quoted-variable syntax, never interpolated into raw SQL.
[[ -s "$package/reference-seed-candidate.json" && "$(wc -c < "$package/reference-seed-candidate.json")" -le 100000 ]] || exit 1
{
  printf 'BEGIN;\nCREATE TEMP VIEW cba_reference_seed_observed AS\n'
  cat scripts/pr359-cba-reference-seed-payload.sql
  cat supabase/tests/pr359_cba_reference_seed_restore.sql
} | sql -qAt -v cba_reference_seed_json="$(cat "$package/reference-seed-candidate.json")"
echo 'PR359_CBA_REFERENCE_SEED_INDEPENDENT_PROOF_PASS; limited reference data only; no seed authorization'

# Initialize the already independently restored disposable database for real.
# Reuse the exact tested body, changing only the terminal transaction outcome.
# This is not a hosted installer; the unlinked container guard above applies.
node --input-type=module -e '
 import assert from "node:assert/strict";
 import fs from "node:fs";
 const source=fs.readFileSync("supabase/tests/pr359_cba_reference_seed_restore.sql","utf8");
 const boundary="RESET ROLE;\nROLLBACK;\nBEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;";
 const sections=source.split(boundary);
 assert.equal(sections.length,2,"reference bootstrap transaction boundary drift");
 assert.ok(sections[0].includes("CB_A_REFERENCE_SEED_EXACT_REPLAY_MISMATCH"));
 assert.ok(sections[1].includes("CB_A_REFERENCE_SEED_ROLLBACK_MISMATCH"));
 fs.writeFileSync(process.argv[1],sections[0]+"RESET ROLE;\nCOMMIT;\n",{flag:"wx"});
' "$work/reference-seed-committed-local.sql"
{
 printf 'BEGIN;\nCREATE TEMP VIEW cba_reference_seed_observed AS\n'
 cat scripts/pr359-cba-reference-seed-payload.sql
 cat "$work/reference-seed-committed-local.sql"
} | sql -qAt -v cba_reference_seed_json="$(cat "$package/reference-seed-candidate.json")"

# A fresh read-only connection must see exactly the approved reference rows.
# No user, tenant, auth identity, or unexpected application data is transferred.
{
 printf 'CREATE TEMP VIEW cba_reference_seed_observed AS\n'
 cat scripts/pr359-cba-reference-seed-payload.sql
 printf 'BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\nSELECT payload FROM pg_temp.cba_reference_seed_observed;\nCOMMIT;\n'
} | sql -qAt > "$work/reference-seed-committed-observed.json"
sql -qAt <<'SQL' > "$work/reference-seed-committed-counts.json"
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
DO $identity$
BEGIN
 IF EXISTS(SELECT 1 FROM auth.users) OR EXISTS(SELECT 1 FROM auth.identities)
 OR EXISTS(SELECT 1 FROM public.users) OR EXISTS(SELECT 1 FROM public.tenants)
 THEN RAISE EXCEPTION 'CB_A_COMMITTED_SEED_IDENTITY_BOUNDARY'; END IF;
END $identity$;
SELECT 'SELECT coalesce(jsonb_object_agg(relation,rows),''{}''::jsonb) FROM ('||
 string_agg(format('SELECT %L AS relation,count(*)::bigint AS rows FROM %I.%I HAVING count(*)>0',
 n.nspname||'.'||c.relname,n.nspname,c.relname),' UNION ALL ' ORDER BY n.nspname,c.relname)||') q'
FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE n.nspname IN ('public','private','powerhub_private')
 AND c.relkind IN ('r','p') AND NOT c.relispartition
\gexec
ROLLBACK;
SQL
node --input-type=module -e '
 import assert from "node:assert/strict";
 import fs from "node:fs";
 const read=p=>JSON.parse(fs.readFileSync(p,"utf8"));
 const payload=read(process.argv[1]);
 assert.deepEqual(read(process.argv[2]),payload,"committed reference payload mismatch");
 const counts=read(process.argv[3]);
 const expected={
  "private.chat_ai_settings":1,
  "private.platform_capability_policies":payload.supportCapability.length,
  "public.chat_support_categories":payload.supportCategories.length,
  "public.chat_support_quick_replies":payload.supportQuickReplies.length,
  "public.chat_support_settings":payload.supportSettings.length,
  "public.chat_support_sla_policies":payload.supportSla.length,
  "public.chat_support_tags":payload.supportTags.length,
  "public.feature_catalog":payload.features.length,
  "public.package_feature_policies":payload.policies.length,
  "public.platform_settings":1+payload.globalSettings.length,
  "public.platform_sms_plans":payload.smsPlans.length
 };
 assert.deepEqual(counts,expected,"unexpected committed application rows");
 console.log("PR359_CBA_COMMITTED_REFERENCE_BOOTSTRAP_PASS relations="+Object.keys(counts).length+
  " rows="+Object.values(counts).reduce((a,b)=>a+b,0)+"; no auth identities; disposable only");
' "$package/reference-seed-candidate.json" "$work/reference-seed-committed-observed.json" "$work/reference-seed-committed-counts.json"





# Exercise existing A1/A2/financial/knowledge contracts on the exact independently
# restored and initialized baseline. The SQL guards intentionally require the
# disposable clone name; preserve the guards, never rewrite the fixture bodies.
(
 runtime_clone=pr359_runtime_integration_test
 fenced=false
 created=false
 admin_local() { docker_local exec -i "$container" psql -X -w -h /var/run/postgresql -U supabase_admin -d template1 -v ON_ERROR_STOP=1 -qAt "$@"; }
 runtime_sql() { docker_local exec -i "$container" psql -X -w -h /var/run/postgresql -U postgres -d "$runtime_clone" -v ON_ERROR_STOP=1 "$@"; }
 source scripts/pr359-cba-observed-transaction.sh
 runtime_cleanup() {
  local status=$?
  trap - EXIT
  if [[ "$fenced" == true ]]; then
   admin_local -c 'ALTER DATABASE postgres ALLOW_CONNECTIONS true;' </dev/null || status=1
  fi
  if [[ "$created" == true ]]; then
   docker_local exec "$container" dropdb -w -h /var/run/postgresql -U postgres "$runtime_clone" || status=1
  fi
  exit "$status"
 }
 trap runtime_cleanup EXIT
 [[ "$(admin_local -c "SELECT current_user='supabase_admin' AND EXISTS(SELECT 1 FROM pg_roles WHERE rolname=current_user AND rolsuper) AND EXISTS(SELECT 1 FROM pg_database WHERE datname='postgres' AND datallowconn) AND NOT EXISTS(SELECT 1 FROM pg_database WHERE datname='pr359_runtime_integration_test') AND current_setting('cron.launch_active_jobs',true)='off' AND current_setting('cron.database_name',true)='pr359_cba_cron_idle' AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle';" </dev/null)" == t ]] ||
  { echo 'PR359_CBA_INDEPENDENT_RUNTIME_CLONE_PREREQUISITES_BLOCKED' >&2; exit 1; }
 echo 'PR359_CBA_INDEPENDENT_RUNTIME_CLONE_PREREQUISITES_PASS'
 admin_local -c 'ALTER DATABASE postgres ALLOW_CONNECTIONS false;' </dev/null
 fenced=true
 # pg_stat_activity includes extension/background workers, not merely
 # SQL sessions. Never signal a non-client backend: doing so can crash the
 # local postmaster. Fencing stops reconnects; internal workers must exit
 # cooperatively (cron is already disabled). Never clone a busy template.
 drained="$(admin_local -c "SELECT coalesce(bool_and(pg_terminate_backend(pid,5000)),true) FROM pg_stat_activity WHERE datname='postgres' AND backend_type='client backend';" </dev/null)"
 [[ "$drained" == t || "$drained" == f ]]
 for ((attempt=0; attempt<100; attempt++)); do
  remaining="$(admin_local -c "SELECT count(*) FROM pg_stat_activity WHERE datname='postgres';" </dev/null)"
  [[ "$remaining" =~ ^[0-9]+$ ]] || exit 1
  if [[ "$remaining" == 0 ]]; then break; fi
  sleep 0.2
 done
 if [[ "$remaining" != 0 ]]; then
  admin_local -c "SELECT backend_type,count(*) FROM pg_stat_activity WHERE datname='postgres' GROUP BY backend_type ORDER BY backend_type;" </dev/null
  echo 'PR359_CBA_INDEPENDENT_TEMPLATE_NOT_QUIESCENT; non-client workers were not terminated' >&2
  exit 1
 fi
 echo 'PR359_CBA_INDEPENDENT_CLIENT_ONLY_DRAIN_PASS; no background worker signals'
 admin_local -c 'CREATE DATABASE pr359_runtime_integration_test WITH TEMPLATE postgres OWNER postgres;' </dev/null
 created=true
 admin_local -c 'ALTER DATABASE postgres ALLOW_CONNECTIONS true;' </dev/null
 fenced=false
 [[ "$(runtime_sql -qAt -c "SELECT current_database()='pr359_runtime_integration_test' AND NOT pg_is_in_recovery();" </dev/null)" == t ]]
 # Confirm the cloned application's catalog and seed projection before use.
 runtime_sql -qAt < scripts/pr359-cba-candidate-catalog.sql > "$work/runtime-clone-catalog.json"
 node --input-type=module -e '
  import assert from "node:assert/strict";import fs from "node:fs";
  const read=p=>JSON.parse(fs.readFileSync(p,"utf8"));
  const normalize=c=>c.objects.map(o=>JSON.stringify(o)).sort();
  assert.deepEqual(normalize(read(process.argv[1])),normalize(read(process.argv[2])),"runtime clone catalog differs");
 ' "$work/catalog.json" "$work/runtime-clone-catalog.json"
 runtime_sql -qAt < scripts/pr359-cba-reference-seed-payload.sql > "$work/runtime-clone-seed.json"
 cmp -s "$work/reference-seed-committed-observed.json" "$work/runtime-clone-seed.json"
 runtime_sql -qAt < supabase/tests/pr359_cba_provider_realtime_rollback.sql > "$work/local-realtime-rollback.json"
 runtime_sql -qAt < supabase/tests/pr359_cba_offline_issuer_fence.sql > "$work/local-offline-issuer-fence.json"
 (sql(){ runtime_sql "$@"; }; source scripts/pr359-cba-offline-issuer-race.sh; cba_offline_issuer_race) > "$work/local-offline-issuer-race.json"
 # Exercise the required environment setting separately, never copy a legacy URL.
 runtime_sql -v cba_public_base_url=https://powerhub-cba.invalid < supabase/tests/pr359_cba_public_url_bootstrap_local.sql
 url_before="$(runtime_sql -qAt -c "SELECT to_jsonb(p)::text FROM public.platform_settings p WHERE p.setting_key='powerhub_public_url';" </dev/null)"
 [[ -n "$url_before" ]]
 runtime_sql -v cba_public_base_url=https://powerhub-cba.invalid < supabase/tests/pr359_cba_public_url_bootstrap_local.sql
 [[ "$(runtime_sql -qAt -c "SELECT to_jsonb(p)::text FROM public.platform_settings p WHERE p.setting_key='powerhub_public_url';" </dev/null)" == "$url_before" ]]
 echo 'PR359_CBA_LOCAL_PUBLIC_URL_BOOTSTRAP_PASS; all three runtime resolvers; exact replay; no delivery'
 runtime_sql -v cba_expected_correction_tables=5 < supabase/tests/pr359_cba_clean_start_boundary.sql
 # The host checkout is not mounted in the PostgreSQL container. Expand
 # exactly the two known includes on the host before opening the SQL session.
 first_company_sql="$(node --input-type=module - <<'JS'
 import {readFileSync} from "node:fs";
 const fixture=readFileSync("supabase/tests/pr359_cba_first_company_package_rollback.sql","utf8");
 const repair=readFileSync("scripts/pr359-cba-provisioning-package-repair-rehearsal.sql","utf8");
 const include="\\i scripts/pr359-cba-provisioning-package-repair-rehearsal.sql";
 const lines=fixture.split("\n");
 if(lines.filter(line=>line===include).length!==2 || !repair.trim() || /^\s*\\/m.test(repair))
   throw new Error("First-company rehearsal include contract changed");
 process.stdout.write(lines.map(line=>line===include?repair.trimEnd():line).join("\n"));
JS
 )"
 runtime_sql <<< "$first_company_sql"
 unset first_company_sql
 # Keep the original import and its exact parity evidence unchanged. Commit
 # only the two scoped definitions to the disposable peer used by runtime tests.
 runtime_sql -qAt < scripts/pr359-cba-candidate-catalog.sql > "$work/provisioning-overlay-before.json"
 {
  printf 'BEGIN;\n'
  cat scripts/pr359-cba-provisioning-package-repair-rehearsal.sql
  printf '\nCOMMIT;\n'
 } | runtime_sql
 runtime_sql -qAt < scripts/pr359-cba-candidate-catalog.sql > "$work/provisioning-overlay-after.json"
 node --input-type=module - "$work/provisioning-overlay-before.json" "$work/provisioning-overlay-after.json" "$work/import.sql" > "$work/provisioning-overlay-evidence.json" <<'JS'
 import assert from "node:assert/strict";
 import {readFileSync} from "node:fs";
 import {createHash} from "node:crypto";
 import {execFileSync} from "node:child_process";
 const load=p=>JSON.parse(readFileSync(p,"utf8")).objects;
 const before=load(process.argv[2]), after=load(process.argv[3]);
 const scoped=x=>x.kind==="function"&&x.schema==="public"&&x.name==="powerhub_admin_complete_generator_owner_provisioning";
 const order=xs=>xs.map(x=>JSON.stringify(x)).sort();
 const a=before.filter(scoped), b=after.filter(scoped);
 assert.equal(a.length,2);assert.equal(b.length,2);
 assert.equal(new Set(a.map(x=>x.id)).size,2);
 assert.deepEqual(order(before.filter(x=>!scoped(x))),order(after.filter(x=>!scoped(x))));
 const metadata=({definition_sha256,...rest})=>rest;
 assert.deepEqual(order(a.map(metadata)),order(b.map(metadata)));
 const newDigests=new Map(b.map(x=>[x.id,x.definition_sha256]));
 assert.ok(a.every(x=>/^[0-9a-f]{64}$/.test(newDigests.get(x.id)??"")&&x.definition_sha256!==newDigests.get(x.id)));
 const hash=p=>createHash("sha256").update(readFileSync(p)).digest("hex");
 process.stdout.write(JSON.stringify({
  format:"powerhub-cba-local-provisioning-overlay-v1",
  revision:execFileSync("git",["rev-parse","HEAD"],{encoding:"utf8"}).trim(),
  originalImportSha256:hash(process.argv[4]),
  overlaySha256:hash("scripts/pr359-cba-provisioning-package-repair-rehearsal.sql"),
  changes:a.map(({id,definition_sha256})=>({id,before:definition_sha256,after:newDigests.get(id)})).sort((x,y)=>x.id.localeCompare(y.id)),
  committedDisposablePeer:true, metadataUnchanged:true, otherCatalogUnchanged:true,
  overlayIncludedInOriginalImport:false, hostedInstallAuthorized:false, releaseAuthorized:false,
 },null,2)+"\n");
JS
 echo 'PR359_CBA_PROVISIONING_OVERLAY_COMMITTED_PEER_PASS exact_definition_deltas=2 metadata_unchanged=true other_catalog_unchanged=true original_import_unchanged=true release_authorized=false'
 runtime_sql < supabase/tests/pr359_cba_composed_runtime_role.sql; runtime_sql -qAt < supabase/tests/pr359_cba_a5_shared_frontier.sql
 {
  sed '$d' supabase/tests/pr359_cba_composed_a2_positive_run.sql
  cat docs/security/pr359-cb-a-knowledge-seed-candidate-20261209.sql supabase/tests/fixtures/pr359_cba_knowledge_author_gate_local.sql
  cat supabase/tests/fixtures/pr359_cba_knowledge_seed_candidate_20261209.sql
  printf '\nROLLBACK;\n'
 } | runtime_sql
 runtime_sql -v cba_expected_correction_tables=5 < supabase/tests/pr359_cba_clean_start_boundary.sql
 runtime_sql -qAt <<'SQL'
DO $guard$
BEGIN
 IF EXISTS(SELECT 1 FROM auth.users) OR EXISTS(SELECT 1 FROM auth.identities)
 OR EXISTS(SELECT 1 FROM public.users) OR EXISTS(SELECT 1 FROM public.tenants)
 THEN RAISE EXCEPTION 'CB_A_INDEPENDENT_RUNTIME_IDENTITY_ROLLBACK_MISMATCH'; END IF;
END $guard$;
SQL
 runtime_sql -qAt < scripts/pr359-cba-reference-seed-payload.sql > "$work/runtime-clone-seed.json"
 cmp -s "$work/reference-seed-committed-observed.json" "$work/runtime-clone-seed.json"
 echo 'PR359_CBA_INDEPENDENT_INITIALIZED_RUNTIME_PASS; A1/A2/financial/knowledge rollback fixtures; no hosted acceptance'
 # Bootstrap in the same restored clone after rollback proof; the trap destroys it.
 for attempt in 1 2; do
  {
   printf 'BEGIN;\n'
   cat docs/security/pr359-cb-a-knowledge-seed-candidate-20261209.sql supabase/tests/fixtures/pr359_cba_knowledge_author_gate_local.sql
   cat supabase/tests/pr359_cba_identity_knowledge_bootstrap_local.sql
   printf '\nCOMMIT;\n'
  } | runtime_sql
  observed="$(runtime_sql -qAt -c "SELECT (SELECT count(*) FROM auth.users),(SELECT count(*) FROM public.users),(SELECT count(*) FROM public.chat_knowledge_articles),(SELECT count(*) FROM auth.identities),(SELECT count(*) FROM public.tenants),(SELECT count(*) FROM public.tenant_members),(SELECT count(*) FROM public.chat_knowledge_articles k JOIN public.users u ON u.id=k.created_by_user_id AND u.id=k.updated_by_user_id JOIN auth.users a ON a.id=u.auth_user_id WHERE a.email='cba-baseline-author@example.invalid' AND u.platform_role='platform_admin');" </dev/null)"
  [[ "$observed" == '1|1|27|0|0|0|27' ]] || { echo 'PR359_CBA_COMMITTED_IDENTITY_KNOWLEDGE_BOUNDARY_MISMATCH' >&2; exit 1; }
  runtime_sql -v cba_expected_correction_tables=5 < supabase/tests/pr359_cba_clean_start_boundary.sql
 done
 echo 'PR359_CBA_COMMITTED_IDENTITY_KNOWLEDGE_PASS; one synthetic author; 27 articles; replay=0; no tenant or historical identity transfer'
 echo 'PR359_CBA_COMMITTED_BOOTSTRAP_EMPTY_RUNTIME_PASS; initial and replay; hosted_egress_verified=false'
 # Independent multi-session protocol retains its branch, role and database guards.
 (
  kind=historical-candidate
  clone="$runtime_clone"
  sql(){ runtime_sql "$@"; }
  source scripts/pr359-cba-composed-payment-visibility.sh
  cba_payment_visibility
 )
 echo 'PR359_CBA_INDEPENDENT_PAYMENT_VISIBILITY_PASS; disposable committed payment and rollback'
 # Consume the real committed payments through the canonical queue, not a
 # synthetic page. Check the durable result from a separate connection.
 runtime_sql <<'SQL'
BEGIN;
-- Check privileged provider settings before dropping to the application role.
DO $guard$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_INDEPENDENT_QUEUE_DISPOSABLE_ONLY'; END IF;
END $guard$;
SET LOCAL ROLE service_role;
DO $queue$
DECLARE v_tenant bigint; v_site bigint; v_automation bigint; v_template bigint; v_actor bigint;
 v_page jsonb; v_attempt uuid:=gen_random_uuid(); v_occ text:='cba-independent-committed-queue';
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role'
 THEN RAISE EXCEPTION 'CB_A_INDEPENDENT_QUEUE_SERVICE_ROLE_REQUIRED'; END IF;
 SELECT t.id,s.id,a.id,a.template_id INTO STRICT v_tenant,v_site,v_automation,v_template
 FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id
 WHERE t.slug='cba-a2-vis-fixture' AND a.name='CB-A automatic payment';
 SELECT id INTO STRICT v_actor FROM public.users WHERE email='cba-baseline-author@example.invalid'
 AND role='admin' AND platform_role='platform_admin' AND account_status='active';
 IF EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.tenant_id=v_tenant)
 THEN RAISE EXCEPTION 'CB_A_INDEPENDENT_QUEUE_NOT_EMPTY'; END IF;
 IF public.powerhub_claim_unified_automation_run_v2(v_tenant,v_site,v_automation,v_occ,v_attempt) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_INDEPENDENT_QUEUE_CLAIM'; END IF;
 SELECT jsonb_agg(jsonb_build_object('subscriber_id',p.subscriber_id,'payment_id',p.id,
 'operation_key',format('automation:%s:payment:%s',v_automation,p.id),
 'event_type','payment_received','template_id',v_template,'recipient',s.phone,
 'scheduled_at',now(),'payload',jsonb_build_object('operationKey',format('automation:%s:payment:%s',v_automation,p.id),
 'automationId',v_automation,'occurrenceKey',v_occ,'renderedText','Disposable receipt')) ORDER BY p.id)
 INTO v_page FROM public.powerhub_payment_completion_page_v2(v_tenant,v_site,v_automation,v_occ,0) q
 JOIN public.payments p ON p.id=q.id AND p.tenant_id=v_tenant AND p.site_id=v_site
 JOIN public.subscribers s ON s.id=p.subscriber_id AND s.tenant_id=v_tenant AND s.site_id=v_site;
 IF jsonb_array_length(v_page) IS DISTINCT FROM 3 THEN RAISE EXCEPTION 'CB_A_INDEPENDENT_QUEUE_PAGE_COUNT'; END IF;
 PERFORM public.powerhub_queue_automation_page_v2(v_tenant,v_site,v_automation,v_occ,v_attempt,v_actor,v_page);
 PERFORM public.powerhub_queue_automation_page_v2(v_tenant,v_site,v_automation,v_occ,v_attempt,v_actor,v_page);
 IF (SELECT count(*) FROM public.notification_messages m WHERE m.tenant_id=v_tenant)<>3
 THEN RAISE EXCEPTION 'CB_A_INDEPENDENT_QUEUE_REPLAY_COUNT'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(v_tenant,v_site,v_automation,v_occ,v_attempt,'completed',3,3,0,0,NULL);
END $queue$;
COMMIT;
SQL
 runtime_sql <<'SQL'
DO $observed$
DECLARE v_tenant bigint; v_site bigint; v_automation bigint; v_template bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 THEN RAISE EXCEPTION 'CB_A_INDEPENDENT_QUEUE_OBSERVATION_DISPOSABLE_ONLY'; END IF;
 SELECT t.id,s.id,a.id,a.template_id INTO STRICT v_tenant,v_site,v_automation,v_template
 FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id
 WHERE t.slug='cba-a2-vis-fixture' AND a.name='CB-A automatic payment';
 IF (SELECT count(*) FROM public.payments p WHERE p.tenant_id=v_tenant AND p.site_id=v_site)<>3
 OR (SELECT sum(p.amount) FROM public.payments p WHERE p.tenant_id=v_tenant AND p.site_id=v_site) IS DISTINCT FROM 75::numeric
 OR (SELECT count(*) FROM public.notification_messages m WHERE m.tenant_id=v_tenant)<>3
 OR (SELECT count(DISTINCT m.payment_id) FROM public.notification_messages m WHERE m.tenant_id=v_tenant)<>3
 OR (SELECT count(*) FROM public.notification_messages m JOIN public.payments p ON p.id=m.payment_id
  JOIN public.subscribers s ON s.id=p.subscriber_id
  WHERE m.tenant_id=v_tenant AND p.tenant_id=v_tenant AND p.site_id=v_site
  AND s.tenant_id=v_tenant AND s.site_id=v_site AND m.subscriber_id=s.id AND m.recipient=s.phone
  AND m.automation_id=v_automation AND m.template_id=v_template AND m.channel='sms'
  AND m.event_type='payment_received' AND m.status='pending' AND m.invoice_id IS NULL
  AND m.operation_key=format('automation:%s:payment:%s',v_automation,p.id))<>3
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_message_automation_runs r WHERE r.automation_id=v_automation
  AND r.status='completed' AND r.requested=3 AND r.queued=3 AND r.skipped=0 AND r.failed=0)
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(v_tenant,v_site,v_automation,'cba-independent-next-occurrence',0))
 THEN RAISE EXCEPTION 'CB_A_INDEPENDENT_COMMITTED_QUEUE_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_INDEPENDENT_COMMITTED_PAYMENT_QUEUE_PASS payments=3 total=75 pending=3 replay=0; no delivery';
END $observed$;
SQL
 preflight_tenant="$(runtime_sql -qAt -c "SELECT id FROM public.tenants WHERE slug='cba-a2-vis-fixture'")"; [[ "$preflight_tenant" =~ ^[0-9]+$ ]]; runtime_sql -qAt -v cba_preflight_tenant_id="$preflight_tenant" < scripts/pr359-cba-a2-cutover-preflight.sql | awk -F'|' 'NF!=13 || $3!="0" || $4!="0" || $5!="0" || $6!="0" || $7!="0" || $8!="0" || $9!="0" || $10!="0" || $11 !~ /^[0-9]+$/ || $12!="NO_BLOCKER_OBSERVED_IN_SNAPSHOT" || $13!="f" {bad=1} {fenced+=$11; rows++} END {if(bad || !rows || fenced!=3) exit 1; printf "{\"format\":\"powerhub-cba-local-v2-preflight-v1\",\"observedAutomationRows\":%d,\"fencedMessages\":%d,\"legacyOrActiveRunBlockers\":0,\"unfencedMessages\":0,\"cutoverAuthorized\":false}\n",rows,fenced}' > "$work/local-v2-preflight.json"; echo PR359_CBA_COMMITTED_V2_PREFLIGHT_PASS; [[ "$(runtime_sql -qAt -v cba_preflight_tenant_id=-1 < scripts/pr359-cba-a2-cutover-preflight.sql)" == '-1||0|0|0|0|0|0|0|0|0|TENANT_NOT_FOUND|f' ]]; { printf 'BEGIN;\nINSERT INTO public.tenants(name,slug,status,package_code) VALUES (\x27CB-A empty preflight\x27,\x27cba-empty-preflight-scope\x27,\x27active\x27,\x27basic\x27) RETURNING id AS cba_preflight_tenant_id \\gset\n'; cat scripts/pr359-cba-a2-cutover-preflight.sql; printf 'ROLLBACK;\n'; } | runtime_sql -qAt | awk -F'|' 'NF!=13 || $1 !~ /^[0-9]+$/ || $2!="" || $3!="0" || $4!="0" || $5!="0" || $6!="0" || $7!="0" || $8!="0" || $9!="0" || $10!="0" || $11!="0" || $12!="NO_BLOCKER_OBSERVED_IN_SNAPSHOT" || $13!="f" {bad=1} END {exit (bad || NR!=1)}'; echo PR359_CBA_V2_PREFLIGHT_SCOPE_BOUNDARY_PASS
 # Bind each committed payment to its own cash movement, discovery event,
 # target, and fenced pending receipt rather than accepting aggregate equality.
 runtime_sql -qAt < supabase/tests/pr359_cba_a2_committed_source_crosswalk.sql
 # Source-level parity with the exact application read and estimate, on the
 # already committed three pending non-invoice messages. No gateway or actor
 # binding is added. The read-only SQL candidate emits aggregate booleans only.
 [[ "$(git hash-object server/invoice-due-query.ts)" == e5b2ce2e621dfff8945a339a665b1183a36a2595 ]]
 [[ "$(git hash-object server/invoice-scheduler-budget-candidate.ts)" == ae44310d5e4471904da14d46b4391daa59b9ce11 ]]
 [[ "$(git hash-object server/invoice-schedule-inspector-candidate.ts)" == b2edc1081ab822aec3a582b9fca42482e0271636 ]]
 runtime_sql -qAt < supabase/candidates/pr359_cba_invoice_due_preparation_read_v1.sql
 # Owner Jan 2 approved the isolated preparation-state binding. Reuse the
 # exact restored clone only, with private synthetic positive input distinct
 # from the actual empty application due page and no app producer changes.
 source scripts/pr359-cba-invoice-prepare-binding-local.sh
 cba_invoice_prepare_binding
 # Repeat the composed late-discovery and real documentation backlog
 # checks in this independent restore. The backlog itself rolls back.
 runtime_sql < supabase/tests/pr359_cba_composed_late_payment_fixture.sql
 late_evidence="$(runtime_sql < supabase/tests/pr359_cba_composed_late_payment.sql 2>&1)"
 printf '%s\n' "$late_evidence"
 for marker in PR359_CBA_COMPOSED_A2_LATE_ONLY_NEXT_OCCURRENCE_PASS PR359_CBA_COMPOSED_A2_DELAYED_DOCUMENTATION_BATCH_PASS; do
  grep -Fq "$marker" <<<"$late_evidence"
 done
 echo PR359_CBA_INDEPENDENT_A2_LATE_AND_BACKLOG_PASS
 runtime_sql -v cba_finance_restore=false < supabase/tests/pr359_cba_financial_family_epoch_rehearsal.sql
 # Exercise all three financial correction families on this independently
 # restored baseline, with real concurrent commits and exact retries.
 (
  kind=historical-candidate
  clone="$runtime_clone"
  sql(){ runtime_sql "$@"; }
  source scripts/pr359-cba-composed-correction-race.sh
  cba_correction_race independent-account-boundary
 )
 echo 'PR359_CBA_INDEPENDENT_CORRECTION_RACE_PASS; six commit/replay and rollback/retry pairs; no hosted authorization'
 # Use the exact locally running PostgREST image with a separate ephemeral
 # gateway bound only to loopback and the disposable clone. No hosted keys,
 # no new grants, no exposed service port, no application identity transfer.
 http_scope="$(runtime_sql -qAt -c "SELECT t.id,s.id,(SELECT id FROM public.users WHERE email='cba-correction-race-maker@example.invalid'),(SELECT id FROM public.users WHERE email='cba-correction-race-checker@example.invalid'),(SELECT s2.id FROM public.sites s2 JOIN public.tenants t2 ON t2.id=s2.tenant_id WHERE t2.slug='cba-a2-vis-fixture') FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-correction-race-fixture';" </dev/null)"
 [[ "$http_scope" =~ ^[0-9]+\|[0-9]+\|[0-9]+\|[0-9]+\|[0-9]+$ ]]
 runtime_sql < supabase/tests/pr359_cba_trpc_fresh_correction_sources.sql
 fresh_sources="$(runtime_sql -qAt -c "SELECT (SELECT p.id FROM public.payments p JOIN public.subscribers s ON s.id=p.subscriber_id AND s.tenant_id=p.tenant_id WHERE s.phone='0000000941' AND p.payment_purpose='security_deposit' AND s.tenant_id=t.id),(SELECT p.id FROM public.payments p JOIN public.subscribers s ON s.id=p.subscriber_id AND s.tenant_id=p.tenant_id WHERE s.phone='0000000942' AND p.payment_purpose='security_deposit_refund' AND s.tenant_id=t.id),(SELECT b.id FROM public.billing_adjustments b JOIN public.invoices i ON i.id=b.invoice_id AND i.tenant_id=b.tenant_id WHERE i.invoice_no='CBA-HTTP-FRESH-INVOICE-943' AND b.tenant_id=t.id AND b.adjustment_type='security_deposit_applied') FROM public.tenants t WHERE t.slug='cba-correction-race-fixture';" </dev/null)"
 [[ "$fresh_sources" =~ ^[0-9]+\|[0-9]+\|[0-9]+$ ]]
 (
  kind=historical-candidate
  clone="$runtime_clone"
  sql(){ runtime_sql "$@"; }
  source scripts/pr359-cba-composed-correction-race.sh
  cba_deposit_request_gl_fk_boundary "$http_scope" "$fresh_sources"
 )
 python3 - "$container" "$http_scope" "$fresh_sources" <<'PY'
import base64, hashlib, hmac, json, os, pathlib, secrets, subprocess, sys, tempfile, time, tomllib, uuid
import urllib.error, urllib.parse, urllib.request

db_id, scope, fresh_sources = sys.argv[1:]
tenant, site, maker, checker, other_site = map(int, scope.split("|"))
assert len({maker, checker}) == 2 and site != other_site
docker = ["docker", "--host", "unix:///var/run/docker.sock"]
def run(*args):
    return subprocess.check_output(docker + list(args), stderr=subprocess.DEVNULL, text=True).strip()
def inspect(name):
    return json.loads(run("inspect", name))[0]

db = inspect(db_id)
rest = inspect("supabase_rest_pr359-cba-independent-restore")
assert db["Name"] == "/supabase_db_pr359-cba-independent-restore"
assert db_id == db["Id"] and len(db_id) == 64 and all(c in "0123456789abcdef" for c in db_id)
assert rest["Name"] == "/supabase_rest_pr359-cba-independent-restore"
assert db["State"]["Running"] and rest["State"]["Running"]
nets = set(db["NetworkSettings"]["Networks"]) & set(rest["NetworkSettings"]["Networks"])
assert len(nets) == 1, "CB_A_HTTP_LOCAL_NETWORK_MISMATCH"
network = next(iter(nets))
env = dict(item.split("=", 1) for item in rest["Config"]["Env"] if "=" in item)
uri = urllib.parse.urlsplit(env["PGRST_DB_URI"])
aliases = set(db["NetworkSettings"]["Networks"][network].get("Aliases") or [])
aliases.add(db["Name"].lstrip("/"))
assert uri.scheme in ("postgres", "postgresql") and uri.username == "authenticator"
assert uri.hostname in aliases and uri.port in (None, 5432) and uri.path == "/postgres"
assert uri.password and not uri.fragment
clone_uri = urllib.parse.urlunsplit(uri._replace(path="/pr359_runtime_integration_test"))
secret = secrets.token_hex(32)
name = "cba-independent-rpc-" + secrets.token_hex(6)
gateway = None
clone_psql = docker + ["exec","-i",db_id,"psql","-X","-w","-h","/var/run/postgresql","-U","postgres","-d","pr359_runtime_integration_test","-v","ON_ERROR_STOP=1","-qAt"]
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
def b64(value):
    return base64.urlsafe_b64encode(value).decode().rstrip("=")
def token(role):
    parts = ".".join([b64(b'{"alg":"HS256","typ":"JWT"}'),
        b64(json.dumps({"role": role, "exp": int(time.time()) + 300}, separators=(",", ":")).encode())])
    return parts + "." + b64(hmac.new(secret.encode(), parts.encode(), hashlib.sha256).digest())
def rpc(base, function, args, role):
    headers = {"Content-Type": "application/json"}
    if role is not None:
        headers["Authorization"] = "Bearer " + token(role)
    req = urllib.request.Request(base + "/rpc/" + function, data=json.dumps(args).encode(), headers=headers)
    try:
        with opener.open(req, timeout=15) as response:
            return response.status, json.load(response)
    except urllib.error.HTTPError as exc:
        return exc.code, json.load(exc)

try:
    # Real GoTrue on this exact fresh unlinked stack. Only its generated
    # subject is mirrored into the application clone for FK integrity.
    project = pathlib.Path(os.environ["LOCAL_PROJECT"])
    assert not (project / "supabase/.temp/project-ref").exists()
    local_cfg = tomllib.loads((project / "supabase/config.toml").read_text())
    assert local_cfg["project_id"] == "pr359-cba-independent-restore"
    local_status = json.loads(subprocess.check_output(["supabase","status","-o","json"], cwd=project, stderr=subprocess.DEVNULL, text=True))
    auth_url = urllib.parse.urlsplit(local_status["API_URL"])
    assert auth_url.scheme == "http" and auth_url.hostname in ("localhost","127.0.0.1") and auth_url.port == local_cfg["api"]["port"]
    assert not auth_url.username and not auth_url.password and auth_url.path in ("","/") and not auth_url.query and not auth_url.fragment
    auth_base = "http://127.0.0.1:" + str(auth_url.port)
    auth_public = local_status["ANON_KEY"]
    auth_admin = local_status["SERVICE_ROLE_KEY"]
    assert auth_public and auth_admin and auth_public != auth_admin
    # The clone fence deliberately killed the source DB's client sessions.
    # Refresh the exact disposable GoTrue pool once before the first write;
    # a dead pooled connection previously returned SQLSTATE 57P01.
    auth_name = "supabase_auth_pr359-cba-independent-restore"
    auth = inspect(auth_name)
    auth_container = auth["Id"]
    assert auth["Name"] == "/" + auth_name and auth["State"]["Running"]
    assert len(auth_container) == 64 and all(c in "0123456789abcdef" for c in auth_container)
    assert network in auth["NetworkSettings"]["Networks"]
    run("restart", "--timeout", "15", auth_container)
    health = urllib.request.Request(auth_base + "/auth/v1/health", headers={"apikey": auth_public})
    for attempt in range(40):
        try:
            with opener.open(health, timeout=2) as response:
                if response.status == 200:
                    break
        except (OSError, urllib.error.HTTPError):
            pass
        time.sleep(0.5)
    else:
        raise AssertionError("CB_A_REAL_AUTH_FRESH_POOL_NOT_READY")
    print("PR359_CBA_REAL_AUTH_FRESH_POOL_READY")
    def create_disposable_reader(email):
        reader_password = secrets.token_urlsafe(48)
        req = urllib.request.Request(auth_base + "/auth/v1/admin/users",
            data=json.dumps({"email":email,"password":reader_password,"email_confirm":True}).encode(),
            headers={"Content-Type":"application/json","apikey":auth_admin,"Authorization":"Bearer "+auth_admin})
        try:
            with opener.open(req, timeout=15) as response:
                assert response.status in (200,201)
                identity = json.load(response)
        except urllib.error.HTTPError as exc:
            raise AssertionError("CB_A_REAL_AUTH_CREATE_FAILED status="+str(exc.code)) from None
        assert identity["email"] == email
        return str(uuid.UUID(identity["id"])), reader_password
    auth_id, password = create_disposable_reader("cba-mobile-http-reader@example.invalid")
    field_auth_id, field_password = create_disposable_reader("cba-mounted-field-reader@example.invalid")
    assert field_auth_id != auth_id
    subprocess.run(docker + ["exec","-i",db_id,"psql","-X","-w","-h","/var/run/postgresql","-U","postgres","-d","pr359_runtime_integration_test","-v","ON_ERROR_STOP=1","-v","cba_auth_user_id="+auth_id,"-v","cba_field_auth_user_id="+field_auth_id],
        input=pathlib.Path("supabase/tests/pr359_cba_mobile_http_fixture.sql").read_bytes(), check=True)
    with tempfile.TemporaryDirectory(prefix="cba-http-") as tmp:
        path = pathlib.Path(tmp) / "gateway.env"
        config = {
            "PGRST_DB_URI": clone_uri,
            "PGRST_DB_SCHEMAS": "public",
            "PGRST_DB_ANON_ROLE": "anon",
            "PGRST_DB_EXTRA_SEARCH_PATH": "public,extensions",
            "PGRST_JWT_SECRET": secret,
            "PGRST_SERVER_HOST": "0.0.0.0",
            "PGRST_SERVER_PORT": "3000",
        }
        assert all("\n" not in v and "\r" not in v for v in config.values())
        path.write_text("".join(k + "=" + v + "\n" for k,v in config.items()))
        path.chmod(0o600)
        gateway = run("run", "--detach", "--rm", "--pull", "never", "--name", name,
                      "--network", network, "--publish", "127.0.0.1::3000",
                      "--env-file", str(path), rest["Image"])
    assert inspect(gateway)["Name"] == "/" + name
    binding = run("port", gateway, "3000/tcp")
    assert binding.startswith("127.0.0.1:") and binding[10:].isdigit()
    base = "http://" + binding
    for _ in range(60):
        try:
            with opener.open(base + "/", timeout=2) as response:
                if response.status == 200:
                    break
        except (OSError, urllib.error.HTTPError):
            pass
        time.sleep(0.5)
    else:
        raise AssertionError("CB_A_HTTP_GATEWAY_NOT_READY")
    for family, suffix, expected in (
        ("receipt_correction", 931, "compensated"),
        ("refund_recovery", 933, "recovered"),
        ("application_correction", 935, "corrected"),
    ):
        fn = "powerhub_cba_deposit_" + family + "_approve"
        op = f"cba00000-0000-4000-8000-000000000{suffix}"
        args = dict(p_tenant=tenant, p_site=site, p_operation=op, p_checker=checker)
        for role in (None, "authenticated"):
            code, body = rpc(base, fn, args, role)
            assert code in (401, 403, 404) and body.get("code") in ("42501", "PGRST202"), (family, "ACL", code, body.get("code"))
        code, body = rpc(base, fn, {**args, "p_site": other_site}, "service_role")
        assert code == 403 and body.get("code") == "42501", (family, "scope", code, body.get("code"))
        code, body = rpc(base, fn, {**args, "p_checker": maker}, "service_role")
        assert code == 400 and body.get("code") == "22023", (family, "maker", code, body.get("code"))
        code, body = rpc(base, fn, args, "service_role")
        assert code == 200 and body.get("operationId") == op and body.get("status") == expected and body.get("replayed") is True and body.get("accountingCertification") == "NOT_CERTIFIED", (family, "replay", code)
        print("PR359_CBA_RESTORED_HTTP_CORRECTION_REPLAY_PASS family=" + family + " anonymous/authenticated denied; cross-site and self-approval rejected")
    # The persistent candidate fence RPC is already in the restored schema.
    # Browser and SQL callers cannot access the underlying private table directly.
    # Retain the same verified gateway while exercising the real application adapter.
    child_env = {**os.environ, "CBA_TRPC_GATEWAY": base, "CBA_TRPC_SCOPE": scope,
                 "CBA_TRPC_LOCAL_JWT": token("service_role"), "CBA_TRPC_FRESH_SOURCES": fresh_sources, "CBA_OFFLINE_PROOF_DB_ID": db_id,
                 "CBA_LOCAL_AUTH_URL": auth_base, "CBA_LOCAL_AUTH_PUBLIC_KEY": auth_public, "CBA_LOCAL_AUTH_ADMIN_KEY": auth_admin, "CBA_MOBILE_AUTH_PASSWORD": password,
                 "CBA_MOUNTED_FIELD_AUTH_PASSWORD": field_password}
    subprocess.run(["pnpm", "exec", "tsx", "scripts/pr359-cba-correction-trpc-http.ts"],
                   env=child_env, check=True, timeout=240)
    __import__("runpy").run_path("scripts/pr359-cba-provisioning-postgrest.py")["prove_provisioning"](base, rpc, clone_psql, create_disposable_reader)
finally:
    if gateway is not None:
        subprocess.run(docker + ["rm", "-f", gateway], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
PY
 # Reconcile all committed fresh HTTP writes and exact retries from a new SQL session.
 runtime_sql -qAt <<'SQL'
BEGIN;
SET LOCAL ROLE service_role;
DO $http_reconcile$
DECLARE t bigint; s bigint; report jsonb;
BEGIN
 SELECT x.id,y.id INTO STRICT t,s FROM public.tenants x JOIN public.sites y ON y.tenant_id=x.id WHERE x.slug='cba-correction-race-fixture';
 report:=public.powerhub_financial_gl_subledger_reconciliation(t,s,to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM'));
 IF (SELECT count(*) FROM public.payments p WHERE p.tenant_id=t AND p.site_id=s)<>18
 OR (SELECT count(*) FROM public.account_transactions a WHERE a.tenant_id=t AND a.site_id=s)<>18
 OR (SELECT count(*) FROM public.financial_gl_entries g WHERE g.tenant_id=t AND g.site_id=s AND g.source_type='payment')<>18
 OR (SELECT count(*) FROM public.financial_gl_entries g WHERE g.tenant_id=t AND g.site_id=s AND g.source_type='deposit_application_reversal')<>3
 OR (SELECT count(*) FROM public.financial_deposit_receipt_corrections_cba c WHERE c.tenant_id=t AND c.site_id=s AND c.approved_by IS NOT NULL)<>3
 OR (SELECT count(*) FROM public.financial_deposit_refund_recoveries_cba c WHERE c.tenant_id=t AND c.site_id=s AND c.approved_by IS NOT NULL)<>3
 OR (SELECT count(*) FROM public.financial_deposit_application_executions_cba x JOIN public.financial_deposit_application_corrections_cba c ON c.operation_id=x.operation_id WHERE c.tenant_id=t AND c.site_id=s)<>3
 OR (SELECT count(*) FROM public.invoices i WHERE i.tenant_id=t AND i.site_id=s AND i.balance_due=80 AND i.credit_applied_amount=0 AND i.paid_amount=0)<>3
 OR (report->'securityDepositAccounting'->>'candidateNumericallyMatched')::boolean IS DISTINCT FROM true
 OR (report->'securityDepositAccounting'->>'ledgerNet')::numeric IS DISTINCT FROM 223::numeric
 OR (report->'securityDepositAccounting'->>'glLiabilityNet')::numeric IS DISTINCT FROM 223::numeric
 OR (public.powerhub_financial_gl_source_integrity(t,s,to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM'))->>'isClean')::boolean IS DISTINCT FROM true
 OR EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.tenant_id=t)
 THEN RAISE EXCEPTION 'CB_A_RESTORED_HTTP_FRESH_LIFECYCLE_RECONCILIATION'; END IF;
 -- Match the independently recorded cash/electronic account movements to
 -- the GL; the wallet case is a genuine fresh refund/recovery via HTTP.
 IF (SELECT count(*) FROM public.account_transactions a JOIN public.company_accounts ca ON ca.id=a.account_id AND ca.tenant_id=a.tenant_id WHERE a.tenant_id=t AND a.site_id=s AND ca.name='CB-A fresh correction wallet')<>3
 OR (SELECT coalesce(sum(CASE WHEN a.transaction_type='deposit' THEN a.amount WHEN a.transaction_type='withdrawal' THEN -a.amount ELSE NULL END),0) FROM public.account_transactions a JOIN public.company_accounts ca ON ca.id=a.account_id AND ca.tenant_id=a.tenant_id WHERE a.tenant_id=t AND a.site_id=s AND ca.name='CB-A fresh correction wallet') IS DISTINCT FROM 42::numeric
 OR (SELECT coalesce(sum(CASE WHEN l.side='debit' THEN l.amount ELSE -l.amount END),0) FROM public.financial_gl_lines l JOIN public.financial_gl_entries e ON e.id=l.entry_id AND e.tenant_id=l.tenant_id AND e.site_id=l.site_id WHERE e.tenant_id=t AND e.site_id=s AND e.source_type='payment' AND l.account_code='1020') IS DISTINCT FROM 42::numeric
 OR (SELECT coalesce(sum(CASE WHEN a.transaction_type='deposit' THEN a.amount WHEN a.transaction_type='withdrawal' THEN -a.amount ELSE NULL END),0) FROM public.account_transactions a JOIN public.company_accounts ca ON ca.id=a.account_id AND ca.tenant_id=a.tenant_id WHERE a.tenant_id=t AND a.site_id=s AND ca.account_type='cash') IS DISTINCT FROM 181::numeric
 OR (SELECT coalesce(sum(CASE WHEN l.side='debit' THEN l.amount ELSE -l.amount END),0) FROM public.financial_gl_lines l JOIN public.financial_gl_entries e ON e.id=l.entry_id AND e.tenant_id=l.tenant_id AND e.site_id=l.site_id WHERE e.tenant_id=t AND e.site_id=s AND e.source_type='payment' AND l.account_code='1010') IS DISTINCT FROM 181::numeric
 OR EXISTS(SELECT 1 FROM public.payments p WHERE p.tenant_id=t AND p.site_id=s AND p.payment_purpose IN ('invoice_collection','invoice_collection_with_credit','subscriber_credit'))
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_events_v2 ev JOIN public.payments p ON p.id=ev.payment_id AND p.tenant_id=ev.tenant_id AND p.site_id=ev.site_id WHERE ev.tenant_id=t AND ev.site_id=s AND p.payment_purpose='security_deposit_refund')
 THEN RAISE EXCEPTION 'CB_A_RESTORED_HTTP_CASH_WALLET_REPORT_BOUNDARY'; END IF;
 RAISE NOTICE 'PR359_CBA_RESTORED_HTTP_CASH_WALLET_REPORT_PASS cash=181 wallet=42 liability=223 operating_collections=0 refund_events=0';
 RAISE NOTICE 'PR359_CBA_RESTORED_TRPC_FRESH_RECONCILIATION_PASS payments=18 liability=223 three approvals per family; no delivery';
END $http_reconcile$;
ROLLBACK;
SQL
 runtime_sql -qAt < supabase/tests/pr359_cba_accounting_document_closure.sql > "$work/local-accounting-document-closure.json"; echo 'PR359_CBA_INDEPENDENT_CORRECTION_HTTP_REPLAY_PASS; real loopback PostgREST; no hosted or tRPC acceptance'
 sed '/^-- @CBA_MOBILE_CHRONOLOGY_CANDIDATE@$/r supabase/tests/fixtures/pr359_cba_mobile_chronology_candidate.sql' supabase/tests/pr359_cba_mobile_chronology_boundary.sql | runtime_sql
 sed '/^-- @CBA_MOBILE_APPROVAL_CHRONOLOGY_CANDIDATE@$/r supabase/tests/fixtures/pr359_cba_mobile_approval_chronology_candidate.sql' supabase/tests/pr359_cba_mobile_approval_chronology_boundary.sql | runtime_sql
 runtime_sql < supabase/tests/pr359_cba_sms_receipt_claim_boundary.sql
 sed -e '/^-- @CBA_SMS_PROVIDER_CONFIG_LEASE_CANDIDATE@$/r supabase/tests/fixtures/pr359_cba_sms_provider_config_lease_candidate.sql' \
  -e '/^-- @CBA_SMS_STARTED_CONFIG_CUSTODY_BOUNDARY@$/r supabase/tests/pr359_cba_sms_started_config_custody_boundary.sql' \
  supabase/tests/pr359_cba_sms_provider_config_lease_boundary.sql | \
  sed '/^-- @CBA_SMS_STARTED_CONFIG_CUSTODY_CANDIDATE@$/r supabase/tests/fixtures/pr359_cba_sms_started_config_custody_candidate.sql' | runtime_sql
 sed -e '/^-- @CBA_SMS_PROVIDER_CONFIG_LEASE_CANDIDATE@$/r supabase/tests/fixtures/pr359_cba_sms_provider_config_lease_candidate.sql' \
  -e '/^-- @CBA_SMS_STARTED_CONFIG_CUSTODY_CANDIDATE@$/r supabase/tests/fixtures/pr359_cba_sms_started_config_custody_candidate.sql' \
  -e '/^-- @CBA_SMS_UNRESOLVED_CLAIM_CANDIDATE@$/r supabase/tests/fixtures/pr359_cba_sms_unresolved_claim_candidate.sql' \
  supabase/tests/pr359_cba_sms_unresolved_claim_boundary.sql | runtime_sql
 sed -e '/^-- @CBA_SMS_PROVIDER_CONFIG_LEASE_CANDIDATE@$/r supabase/tests/fixtures/pr359_cba_sms_provider_config_lease_candidate.sql' \
  -e '/^-- @CBA_SMS_STARTED_CONFIG_CUSTODY_CANDIDATE@$/r supabase/tests/fixtures/pr359_cba_sms_started_config_custody_candidate.sql' \
  -e '/^-- @CBA_SMS_UNRESOLVED_CLAIM_CANDIDATE@$/r supabase/tests/fixtures/pr359_cba_sms_unresolved_claim_candidate.sql' \
  -e '/^-- @CBA_SMS_AUTOMATION_PROVENANCE_CANDIDATE@$/r supabase/tests/fixtures/pr359_cba_sms_automation_provenance_candidate.sql' \
  supabase/tests/pr359_cba_sms_automation_provenance_boundary.sql | runtime_sql
 overdue_projection_anchor='FROM public.notification_messages m JOIN scope s'
 [[ "$(grep -Fc "$overdue_projection_anchor" scripts/pr359-cba-a2-cutover-preflight.sql)" == 1 ]]
 sed "s/$overdue_projection_anchor/FROM pg_temp.cba_overdue_malformed_projection m JOIN scope s/" \
  scripts/pr359-cba-a2-cutover-preflight.sql > "$work/local-a2-overdue-projected.sql"
 # The outer disposable transaction supplies the fixtures; the hosted
 # command's own read-only visibility guard is covered in the collector run.
 legacy_queue_count_anchor='FROM public.sms_dispatch_queue)'
 [[ "$(grep -Fc "$legacy_queue_count_anchor" scripts/pr359-cba-a2-hosted-legacy-preflight.sql)" == 1 ]]
 sed -n '/^WITH fencing AS (/,/^ROLLBACK;/{ /^ROLLBACK;/!p; }' scripts/pr359-cba-a2-hosted-legacy-preflight.sql \
  | sed "s/$legacy_queue_count_anchor/FROM pg_temp.cba_archived_sms_queue_count_fixture)/" \
  > "$work/local-a2-hosted-legacy-counts.sql"
 sed -e '/^-- @CBA_PREFLIGHT_QUERY@$/r scripts/pr359-cba-a2-cutover-preflight.sql' \
  -e "/^-- @CBA_PROJECTED_PREFLIGHT_QUERY@$/r $work/local-a2-overdue-projected.sql" \
  -e "/^-- @CBA_HOSTED_LEGACY_COUNTS_QUERY@$/r $work/local-a2-hosted-legacy-counts.sql" \
  supabase/tests/pr359_cba_committed_queue_dispatch_boundary.sql | runtime_sql | tee "$work/local-a2-dispatch-boundary.log"
 rm -f -- "$work/local-a2-overdue-projected.sql" "$work/local-a2-hosted-legacy-counts.sql"
 grep -Fxq 'PR359_CBA_HOSTED_LEGACY_COUNTS_JSON_ONLY_PASS exact_key_counted=true malformed_ignored=true no_provider_call=true' "$work/local-a2-dispatch-boundary.log"
 grep -Fxq 'PR359_CBA_RESTORED_PREFLIGHT_JSON_ONLY_LEGACY_RECEIPT_PASS exact_key_detected=true malformed_ignored=true isolated_rollback=true no_provider_call=true' "$work/local-a2-dispatch-boundary.log"
 sed -e '/^-- @CBA_LEGACY_PAYMENT_WINDOW_QUERY@$/r scripts/pr359-cba-a2-legacy-payment-window.sql' \
  -e '/^-- @CBA_REFUND_EVENT_PREFLIGHT_QUERY@$/r scripts/pr359-cba-a2-cutover-preflight.sql' supabase/tests/pr359_cba_a2_legacy_payment_window.sql \
  | runtime_sql | tee "$work/local-a2-legacy-window.log"
 grep -Fxq 'PR359_CBA_LEGACY_FUTURE_WINDOW_DENIED_PASS snapshot_cutoff=true cutover_authorized=false' "$work/local-a2-legacy-window.log"
 grep -Fxq 'PR359_CBA_REFUND_EVENT_REQUIRES_REVIEW_PASS targetless_refund_detected=true rollback_clean=true cutover_authorized=false' "$work/local-a2-legacy-window.log"
 grep '^PR359_CBA_LEGACY_REFUND_RECEIPT_ANOMALY_PASS ' "$work/local-a2-legacy-window.log" > "$work/local-a2-legacy-refund-proof.txt"
 grep -Fxq 'PR359_CBA_LEGACY_PAYMENT_AUTOMATION_TARGET_BOUNDARY_PASS event_alone_not_coverage=true other_automation_not_coverage=true no_provider_call=true cutover_authorized=false' "$work/local-a2-legacy-window.log"
 grep -Fxq 'PR359_CBA_LEGACY_PAYMENT_V2_OVERLAP_PASS matching_scope_detected=true unrelated_key_ignored=true no_provider_call=true cutover_authorized=false' "$work/local-a2-legacy-window.log"
 runtime_sql < supabase/tests/pr359_cba_collector_lock_boundary.sql
 # Run the exact target-readiness query against the independently restored peer.
 # Export only catalog evidence; a disposable peer cannot approve hosted pairing.
 runtime_sql -qAt < scripts/pr359-cba-target-catalog-readiness.sql > "$work/restored-target-catalog-readiness.json"
 node --input-type=module -e '
  import assert from "node:assert/strict";
  import fs from "node:fs";
  const j=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));
  assert.equal(j.format,"powerhub-cba-target-catalog-readiness-v2");
  assert.equal(j.extensionSchemas.pg_trgm,"extensions");
  assert.deepEqual(Object.keys(j.extensionSchemas).sort(),Object.keys(j.extensions).sort());
  assert.equal(j.snapshotReadOnly,true);
  assert.equal(j.catalogInputsPresent,true);
  assert.equal(j.producerAttemptUuidPresent,true);
  assert.equal(j.session.cronLauncherOff,true);
  for (const k of ["appDatabasePairingVerified","hostedCompatibilityApproved","restoreOrReleaseAuthorized"])
   assert.equal(j[k],false,k);
 ' "$work/restored-target-catalog-readiness.json"
 echo 'PR359_CBA_RESTORED_TARGET_CATALOG_READINESS_PASS exact_probe=true catalog_only=true hosted_compatibility_approved=false'
 # Run the identical read-only query used for the hosted catalog comparison.
 runtime_sql -qAt < scripts/pr359-cba-target-lock-cohort.sql > "$work/restored-lock-cohort.txt"
 awk -F'|' '
    NF!=4 || $3 !~ /^[a-f0-9]+$/ || length($3)!=64 || $2 !~ /^[1-9][0-9]*$/ {bad=1}
    $1=="relation" && $2==14 && $4=="" {relations++}
    $1=="routine" && $2>=10 && $4=="" {routines++; routine_count=$2; routine_hash=$3}
    $1=="routine_detail" && $4 ~ /^\[/ {details++; detail_count=$2; detail_hash=$3}
    $1=="trigger" && $4=="" {triggers++; trigger_count=$2} $1=="trigger_detail" && $4 ~ /^\[/ {trigger_details++; trigger_detail_count=$2}
    $1=="foreign_key" && $4=="" {fks++; fk_count=$2}
    $1=="local_fk_detail" && $4 ~ /^\[/ {local_details++; local_detail_count=$2}
    $1=="incoming_external_foreign_key" && $4=="" {incoming_fks++; incoming_count=$2}
    $1=="incoming_fk_detail" && $4 ~ /^\[/ {incoming_details++; incoming_detail_count=$2}
    $1=="adjacent_relation_triggers" && $4 ~ /^\[/ {adjacent_details++}
    END {exit(bad || NR!=10 || adjacent_details!=1 || local_details!=1 || local_detail_count!=fk_count || trigger_details!=1 || trigger_detail_count!=trigger_count || incoming_details!=1 || incoming_count!=incoming_detail_count || relations!=1 || routines!=1 || details!=1 || routine_count!=detail_count || routine_hash!=detail_hash || triggers!=1 || fks!=1 || incoming_fks!=1)}
 ' "$work/restored-lock-cohort.txt"
 echo 'PR359_CBA_RESTORED_LOCK_COHORT_FINGERPRINTS catalog_only=true hosted_compatibility_approved=false'
 awk -F'|' 'BEGIN {OFS="|"} {print $1,$2,$3}' "$work/restored-lock-cohort.txt"
 runtime_sql < supabase/tests/fixtures/pr359_cba_invoice_share_idempotency_candidate_20261216.sql
 [[ "$(runtime_sql -qAt -c "SELECT to_regprocedure('public.powerhub_create_invoice_share_link(bigint,bigint,bigint,bigint,text,text,timestamptz,text)') IS NULL;" </dev/null)" == t ]]
 echo 'PR359_CBA_SHARE_8ARG_ROLLBACK_BOUNDARY_PASS; no historical overload installed in baseline'
 (
  kind=historical-candidate
  clone="$runtime_clone"
  sql(){ runtime_sql "$@"; }
  source scripts/pr359-cba-mobile-session-race.sh
  cba_mobile_session_race
 )
 (
  kind=historical-candidate
  clone="$runtime_clone"
  sql(){ runtime_sql "$@"; }
  source scripts/pr359-cba-settlement-source-race.sh
  cba_settlement_source_race
 )
 (
  kind=historical-candidate
  clone="$runtime_clone"
  sql(){ runtime_sql "$@"; }
  source scripts/pr359-cba-collector-lock-race.sh
  cba_collector_lock_race
 ) > "$work/local-collector-race.json"
 (sql(){ runtime_sql "$@"; }; source scripts/pr359-cba-whatsapp-status-parent-lock.sh; cba_whatsapp_status_parent_lock)
 # This race commits synthetic identities. Run it last, before dropping the
 # disposable clone, so earlier empty and rollback assertions stay strict.
 (kind=historical-candidate; clone="$runtime_clone"; sql(){ runtime_sql "$@"; }; source scripts/pr359-cba-staff-capacity-race.sh; cba_staff_capacity_race) > "$work/local-staff-capacity-race.json"
 # Run the finance witness after all readers of the original single-site
 # fixture. It commits a second site so two sessions can access its rows.
 source scripts/pr359-cba-finance-fk-replay.sh
 cba_finance_fk_replay | tee "$work/local-finance-fk-replay.log"
 grep -Fxq "PR359_COMPANY_TRANSFER_OFFLINE_EXPENSE_FK_PARENT_REPLAY_PASS parents=4 unchanged_ids=true postings=3 expenses=1" "$work/local-finance-fk-replay.log"
 # Commit the support repair only on the disposable runtime peer. The
 # original import and its previously collected parity evidence stay untouched.
 (
  [[ "$(runtime_sql -qAt -c "SELECT current_database()='pr359_runtime_integration_test' AND current_user='postgres' AND session_user='postgres' AND inet_server_addr() IS NULL AND NOT pg_is_in_recovery() AND current_setting('cron.launch_active_jobs',true) IS NOT DISTINCT FROM 'off' AND current_setting('cron.database_name',true) IS NOT DISTINCT FROM 'pr359_cba_cron_idle' AND current_setting('pg_net.database_name',true) IS NOT DISTINCT FROM 'pr359_cba_cron_idle';")" == t ]]
  support_catalog="$(mktemp -d)"
  trap 'rm -f "$support_catalog/before.json" "$support_catalog/after.json"; rmdir "$support_catalog"' EXIT
  runtime_sql -qAt < scripts/pr359-cba-candidate-catalog.sql > "$support_catalog/before.json"
  {
   printf 'BEGIN;\n'
   cat scripts/pr359-cba-support-inbox-repair.sql
   printf '\nCOMMIT;\n'
  } | runtime_sql
  runtime_sql -qAt < scripts/pr359-cba-candidate-catalog.sql > "$support_catalog/after.json"
  node --input-type=module - "$support_catalog/before.json" "$support_catalog/after.json" <<'JS'
  import assert from "node:assert/strict";
  import {readFileSync} from "node:fs";
  const [before,after]=process.argv.slice(2).map(path=>JSON.parse(readFileSync(path,"utf8")));
  const exact=x=>x.kind==="function" && x.schema==="private" && x.id==="private.chat_create_inbox_notification_for_message()";
  const [oldFn,...otherOld]=before.objects.filter(exact);
  const [newFn,...otherNew]=after.objects.filter(exact);
  assert.ok(oldFn && newFn && !otherOld.length && !otherNew.length,"exactly one support trigger routine");
  const {definition_sha256:oldDigest,...oldMetadata}=oldFn;
  const {definition_sha256:newDigest,...newMetadata}=newFn;
  for(const digest of [oldDigest,newDigest]) assert.match(digest,/^[0-9a-f]{64}$/);
  assert.notEqual(oldDigest,newDigest,"support function must change from the archive");
  assert.deepEqual(oldMetadata,newMetadata,"support function owner/ACL/metadata drift");
  const withoutSupport=catalog=>({...catalog,objects:catalog.objects.filter(x=>!exact(x))});
  assert.deepEqual(withoutSupport(before),withoutSupport(after),"unrelated support overlay catalog drift");
  console.log("PR359_CBA_SUPPORT_INBOX_COMMITTED_PEER_PASS definition_deltas=1 metadata_unchanged=true other_catalog_unchanged=true hosted=false");
JS
 )
 # Exercise the exact scoped repair twice as an idempotent replay inside the
 # rollback-only support fixture, then verify customer and operator behavior.
 node --input-type=module - <<'JS' | runtime_sql
 import {readFileSync} from "node:fs";
 const fixture=readFileSync("supabase/tests/pr359_cba_owner_support_handoff.sql","utf8");
 const candidate=readFileSync("scripts/pr359-cba-support-inbox-repair.sql","utf8");
 const marker="-- CBA_SUPPORT_INBOX_REPAIR_IN_TRANSACTION";
 if(fixture.split(marker).length!==2 || !candidate.trim() || /^\s*\\/m.test(candidate))
   throw new Error("Support inbox rehearsal include contract changed");
 process.stdout.write(fixture.replace(marker,()=>candidate+"\n"+candidate));
JS
 runtime_sql -v cba_finance_restore=true < supabase/tests/pr359_cba_financial_family_epoch_rehearsal.sql
 # Repeat the same ordinary refund contract on the very same disposable DB
 # after a name-only change. Rename is last; cleanup drops the renamed clone.
 runtime_sql < supabase/tests/pr359_cba_refund_database_name_boundary.sql
 # The committed SMS custody overlay and synthetic rows remain within the
 # runtime clone, after its prior parity and business proofs. Clone trap
 # removes them even on failure; the following refund-only probes are rollback.
 (kind=historical-candidate; clone="$runtime_clone"; sql(){ runtime_sql "$@"; }; source scripts/pr359-cba-sms-custody-race.sh; cba_sms_custody_race)
 # Synthetic retention defect reproduction and scoped correction roll back in full.
 runtime_sql < supabase/tests/pr359_cba_retention_cross_entity_journal.sql
 # Observe original payment-number inversion and repaired rank only in this clone.
 (kind=historical-candidate; clone="$runtime_clone"; sql(){ runtime_sql "$@"; }; source scripts/pr359-cba-payment-number-race.sh; cba_payment_number_race)
 [[ "$(admin_local -c "SELECT NOT EXISTS(SELECT 1 FROM pg_database WHERE datname='pr359_cba_refund_name_only') AND NOT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname='pr359_runtime_integration_test');" </dev/null)" == t ]]
 admin_local -c 'ALTER DATABASE pr359_runtime_integration_test RENAME TO pr359_cba_refund_name_only;' </dev/null
 runtime_clone=pr359_cba_refund_name_only
 runtime_sql < supabase/tests/pr359_cba_refund_database_name_boundary.sql
 runtime_sql -v cba_refund_local_overlay=true -v cba_refund_epoch_match=false < supabase/tests/pr359_cba_refund_database_name_boundary.sql
 runtime_sql -v cba_refund_local_overlay=true < supabase/tests/pr359_cba_refund_database_name_boundary.sql
 runtime_sql < supabase/tests/pr359_cba_refund_database_name_boundary.sql
)

# Preserve the exact independently exercised import and its evidence, not a
# newly generated approximation. Publish only after strict parity and the
# full empty-table boundary both succeed. No hosted credentials or data.
verified="$RUNNER_TEMP/cba-verified-baseline-candidate"
mkdir -m 700 "$verified"
# Ship the exact source-verified knowledge candidate separately from the
# empty schema. Its local database guard stays intact; production author
# selection and installation remain separately gated.
node scripts/pr359-cba-knowledge-source-check.mjs
install -m 600 docs/security/pr359-cb-a-knowledge-seed-candidate-20261209.sql "$verified/knowledge-seed-candidate.sql"
install -m 600 supabase/tests/fixtures/pr359_cba_knowledge_author_gate_local.sql "$verified/knowledge-author-gate-local.sql"
install -m 600 supabase/tests/fixtures/pr359_cba_knowledge_seed_candidate_20261209.sql "$verified/knowledge-seed-local-verification.sql"
for name in application-schema.sql public-schema.sql candidate-catalog.json candidate-identity-comparison.json manifest.txt source-inventory.json reference-seed-candidate.json; do
  install -m 600 "$package/$name" "$verified/$name"
done
install -m 600 "$package/SHA256SUMS" "$verified/source-SHA256SUMS"
install -m 600 "$work/import.sql" "$verified/verified-import.sql"
install -m 600 "$RUNNER_TEMP/cba-package-repair-disposable-restore.json" "$verified/repaired-package-disposable-receipt.json"
install -m 600 scripts/pr359-cba-provisioning-package-repair-rehearsal.sql "$verified/disposable-provisioning-overlay.sql"
install -m 600 "$work/provisioning-overlay-evidence.json" "$verified/local-provisioning-overlay-evidence.json"
install -m 600 scripts/pr359-cba-support-inbox-repair.sql "$verified/support-inbox-repair-candidate.sql"
install -m 600 "$work/baseline-public.sql" "$verified/fresh-provider-public.sql"
install -m 600 "$work/baseline-catalog.json" "$verified/fresh-provider-catalog.json"
install -m 600 scripts/pr359-cba-provider-fingerprint.sql "$verified/provider-fingerprint.sql"
install -m 600 "$work/provider-restore-evidence.json" "$verified/provider-restore-evidence.json"; install -m 600 "$work/provider-components-after.json" "$verified/provider-components.json"
install -m 600 "$RUNNER_TEMP/cba-independent-parity-report.json" "$verified/independent-parity-report.json"
install -m 600 "$RUNNER_TEMP/cba-a5-disposition.json" "$verified/a5-disposition.json"
install -m 600 "$RUNNER_TEMP/cba-local-browser-evidence.json" "$verified/local-browser-evidence.json"
install -m 600 "$RUNNER_TEMP/cba-local-company-evidence.json" "$verified/local-company-evidence.json"
install -m 600 "$RUNNER_TEMP/cba-local-financial-evidence.json" "$verified/local-financial-evidence.json"; install -m 600 "$work/local-accounting-document-closure.json" "$verified/local-accounting-document-closure.json"; install -m 600 "$RUNNER_TEMP/cba-local-mobile-suspension-evidence.json" "$verified/local-mobile-suspension-evidence.json"; install -m 600 "$work/local-v2-preflight.json" "$verified/local-v2-preflight.json"; install -m 600 "$work/local-realtime-rollback.json" "$verified/local-realtime-rollback.json"; install -m 600 "$work/local-staff-capacity-race.json" "$verified/local-staff-capacity-race.json"; install -m 600 "$work/local-offline-issuer-fence.json" "$verified/local-offline-issuer-fence.json"; install -m 600 "$work/local-offline-issuer-race.json" "$verified/local-offline-issuer-race.json"
install -m 600 docs/security/pr359-cba-historical-live-source-archive-20261216.json "$verified/historical-live-source-archive.json"
install -m 600 "$work/reference-seed-committed-counts.json" "$verified/reference-seed-committed-counts.json"
install -m 600 scripts/pr359-cba-reference-seed-payload.sql "$verified/reference-seed-projection.sql"
install -m 600 supabase/tests/pr359_cba_reference_seed_restore.sql "$verified/reference-seed-rollback-proof.sql"
# Ship the same committed local installer used above, including its projection.
{
 printf 'BEGIN;\nCREATE TEMP VIEW cba_reference_seed_observed AS\n'
 cat scripts/pr359-cba-reference-seed-payload.sql
 cat "$work/reference-seed-committed-local.sql"
} > "$verified/reference-seed-install-local.sql"
chmod 600 "$verified/reference-seed-install-local.sql"
install -m 600 "$work/local-a2-legacy-refund-proof.txt" "$verified/local-a2-legacy-refund-proof.txt"
install -m 600 supabase/tests/pr359_cba_public_url_bootstrap_local.sql "$verified/public-url-bootstrap-local.sql"
install -m 600 supabase/tests/pr359_cba_identity_knowledge_bootstrap_local.sql "$verified/identity-knowledge-bootstrap-local.sql"
printf '%s\n' "commit=$(git rev-parse HEAD)" "empty_application_tables=$actual_tables" \
  'independent_restore_passed=true' 'independent_initialized_runtime_passed=true' 'local_public_url_bootstrap_passed=true' 'local_identity_knowledge_bootstrap_passed=true' 'independent_payment_visibility_passed=true' 'independent_committed_payment_queue_passed=true' 'independent_a2_committed_source_crosswalk_passed=true' 'independent_a2_late_and_backlog_passed=true' 'independent_correction_race_passed=true' 'independent_correction_http_replay_passed=true' 'independent_correction_trpc_replay_passed=true' 'independent_correction_trpc_fresh_lifecycle_passed=true' 'local_mixed_correction_concurrency_passed=true' 'local_invoice_share_8arg_trial_passed=true' 'local_mobile_session_sql_concurrency_passed=true' 'local_mobile_http_refresh_reading_delta_passed=true' 'local_mobile_password_login_single_device_passed=true' 'local_cash_wallet_report_passed=true' 'local_sms_receipt_claim_boundary_passed=true' 'independent_committed_queue_dispatch_boundary_passed=true' 'independent_settlement_source_race_passed=true' 'candidate_only=true' 'release_authorized=false' \
  'independent_a2_legacy_scope_and_custody_passed=true' 'independent_finance_fk_parent_replay_passed=true' 'ownership_approved=false' 'historical_replay_accepted=false' \
  'seed_data_accepted=false' 'identity_transfer_accepted=false' \
  'reference_seed_candidate=package catalog, feature policies, public support/SMS rows, exact disabled-AI/support-role and payment documentation/plan visibility defaults; independent rollback and committed disposable proof; public URL environment-specific and excluded' \
  'knowledge_candidate_payload=source_verified_disposable_only; authorized production author required' \
  'provisioning_repair_evidence=committed_disposable_peer_only; original_import_does_not_include_overlay' \
  'support_inbox_repair_evidence=rollback_only; original_import_does_not_include_overlay' \
  'provider_prerequisite=pg_trgm_in_extensions; exact fresh provider defaults required' \
  > "$verified/verified-candidate-manifest.txt"
install -m 600 "$work/local-collector-race.json" "$verified/local-collector-race.json"
install -m 600 "$work/restored-lock-cohort.txt" "$verified/restored-lock-cohort.txt"
install -m 600 scripts/pr359-cba-target-lock-cohort.sql "$verified/lock-cohort-probe.sql"
install -m 600 scripts/pr359-cba-target-catalog-readiness.sql "$verified/target-readiness-probe.sql"
install -m 600 "$work/restored-target-catalog-readiness.json" "$verified/restored-target-catalog-readiness.json"
node scripts/pr359-cba-finalize-clean-build.mjs "$verified"
(cd "$verified" && sha256sum application-schema.sql public-schema.sql candidate-catalog.json candidate-identity-comparison.json manifest.txt source-inventory.json reference-seed-candidate.json source-SHA256SUMS verified-import.sql repaired-package-disposable-receipt.json disposable-provisioning-overlay.sql local-provisioning-overlay-evidence.json support-inbox-repair-candidate.sql fresh-provider-public.sql fresh-provider-catalog.json provider-fingerprint.sql provider-restore-evidence.json provider-components.json independent-parity-report.json a5-disposition.json historical-live-source-archive.json knowledge-seed-candidate.sql knowledge-author-gate-local.sql knowledge-seed-local-verification.sql reference-seed-committed-counts.json reference-seed-projection.sql reference-seed-rollback-proof.sql reference-seed-install-local.sql public-url-bootstrap-local.sql identity-knowledge-bootstrap-local.sql verified-candidate-manifest.txt local-browser-evidence.json local-company-evidence.json local-financial-evidence.json local-accounting-document-closure.json local-mobile-suspension-evidence.json local-v2-preflight.json local-a2-legacy-refund-proof.txt local-realtime-rollback.json local-staff-capacity-race.json local-offline-issuer-fence.json local-offline-issuer-race.json local-collector-race.json restored-lock-cohort.txt lock-cohort-probe.sql target-readiness-probe.sql restored-target-catalog-readiness.json clean-build-acceptance.json > SHA256SUMS && sha256sum --strict -c SHA256SUMS)
# Extra non-authorizing same-revision comparator evidence. Keep the existing
# strict historical restore and verified baseline package unchanged.
parked_join="$RUNNER_TEMP/cba-parked-schema-join"
mkdir -m 700 "$parked_join"
install -m 600 "$work/catalog.json" "$parked_join/parked-original-catalog.json"
install -m 600 "$work/repaired-peer-catalog.json" "$parked_join/parked-repaired-catalog.json"
node --input-type=module - "$work" "$verified" "$parked_join" "$(docker_local inspect -f '{{.Image}}' "$container")" <<'JS'
import assert from 'node:assert/strict';import {readFileSync,writeFileSync} from 'node:fs';import {createHash} from 'node:crypto';
import {verifyPeerCatalog,verifyRepairedPackageReceipt} from './scripts/pr359-cba-verify-repaired-peer.mjs';import {composePackageRepairs} from './scripts/pr359-cba-compose-package-repairs.mjs';import {schemaComparisonDigest} from './scripts/pr359-cba-compare-schema-packages.mjs';
const [w,v,out,imageId]=process.argv.slice(2),b=(d,n)=>readFileSync(d+'/'+n),j=(d,n)=>JSON.parse(b(d,n)),h=x=>createHash('sha256').update(x).digest('hex'),revision=process.env.GITHUB_SHA;
assert.match(revision,/^[a-f0-9]{40}$/);assert.match(imageId,/^sha256:[a-f0-9]{64}$/);
const source=b(v,'application-schema.sql'),archive=b(v,'verified-import.sql'),sourceCatalog=b(v,'candidate-catalog.json'),old=b(out,'parked-original-catalog.json'),repaired=b(out,'parked-repaired-catalog.json'),receipt=j(v,'repaired-package-disposable-receipt.json');
assert.equal(h(archive),h(b(w,'import.sql')));
assert.equal(h(old),h(b(w,'catalog.json')));assert.equal(h(repaired),h(b(w,'repaired-peer-catalog.json')));
const verified=verifyRepairedPackageReceipt(revision,archive,JSON.parse(old),receipt);
const deltas=verifyPeerCatalog(JSON.parse(old),JSON.parse(repaired));assert.deepEqual(deltas,receipt.catalogDefinitionDeltas);
const restored=b(w,'restored.sql'),actualDump=schemaComparisonDigest(b(w,'repaired-peer-dump.sql'));
assert.equal(schemaComparisonDigest(source),schemaComparisonDigest(restored));
assert.equal(actualDump,schemaComparisonDigest(Buffer.from(composePackageRepairs(restored,h(restored)).draftSql)));
writeFileSync(out+'/parked-schema-join-receipt.json',JSON.stringify({format:'powerhub-cba-parked-schema-join-v1',revision,imageId,sourceApplicationSha256:h(source),sourceCatalogSha256:h(sourceCatalog),archiveSha256:verified.archivedImportSha256,draftSha256:verified.repairedDraftSha256,originalCatalogSha256:h(old),repairedCatalogSha256:h(repaired),independentRepairedReceiptSha256:h(b(v,'repaired-package-disposable-receipt.json')),verifiedPackageChecksumsSha256:h(b(v,'SHA256SUMS')),sourcePackageChecksumsSha256:h(b(v,'source-SHA256SUMS')),repairedDumpComparisonSha256:actualDump,emptyTables:verified.emptyTables,deltas,hosted:false,releaseAuthorized:false},null,2)+'\n',{flag:'wx',mode:0o600});
JS
(cd "$parked_join" && sha256sum parked-original-catalog.json parked-repaired-catalog.json parked-schema-join-receipt.json > SHA256SUMS && sha256sum --strict -c SHA256SUMS)
echo 'PR359_CBA_VERIFIED_BASELINE_CANDIDATE_PACKAGE_PASS; no release authorization'
