#!/usr/bin/env bash
# Restore the exact composed draft into a fresh provider peer on unlinked CI.
# Never replaces the archived import; deliberately leaves all 12 guards intact.
set -euo pipefail
cd "$(dirname "$0")/.."
project=pr359-cba-independent-restore
[[ $# -eq 1 && "${GITHUB_ACTIONS:-}" == true &&
 "${GITHUB_REF:-}" == refs/heads/test/cba-runtime-integration-20261207 &&
 -n "${RUNNER_TEMP:-}" && "${LOCAL_PROJECT:-}" == "$RUNNER_TEMP/$project" &&
 -f "$LOCAL_PROJECT/supabase/config.toml" &&
 ! -e "$LOCAL_PROJECT/supabase/.temp/project-ref" &&
 ! -L "$LOCAL_PROJECT/supabase/.temp/project-ref" ]] || exit 2
grep -Fxq "project_id = \"$project\"" "$LOCAL_PROJECT/supabase/config.toml"
work="$1"
[[ "$work" == "$RUNNER_TEMP"/cba-import.* && "${work#"$RUNNER_TEMP/"}" != */* &&
 -d "$work" && ! -L "$work" && -s "$work/import.sql" && ! -L "$work/import.sql" ]] || exit 2
docker_local() { docker --host unix:///var/run/docker.sock "$@"; }
name="supabase_db_$project"
container="$(docker_local inspect -f '{{.Id}}' "$name")"
[[ "$container" =~ ^[a-f0-9]{64}$ &&
 "$(docker_local inspect -f '{{.Name}}|{{.State.Running}}' "$container")" == "/$name|true" ]] || exit 2
admin() { docker_local exec -i "$container" psql -X -w -h /var/run/postgresql -U supabase_admin -d template1 -v ON_ERROR_STOP=1 -qAt "$@" </dev/null; }
peer=pr359_cba_repaired_package_peer
sql() { docker_local exec -i "$container" psql -X -w -h /var/run/postgresql -U postgres -d "$peer" -v ON_ERROR_STOP=1 "$@"; }
[[ "$(admin -c "SELECT current_user='supabase_admin' AND session_user=current_user AND inet_server_addr() IS NULL AND NOT pg_is_in_recovery()
  AND current_setting('cron.launch_active_jobs',true)='off' AND current_setting('cron.database_name',true)='pr359_cba_cron_idle'
  AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle'
  AND EXISTS(SELECT 1 FROM pg_database WHERE datname='postgres' AND datallowconn)
  AND NOT EXISTS(SELECT 1 FROM pg_database WHERE datname='$peer');")" == t ]] || exit 2
draft="$(mktemp "$work/repaired-draft.XXXXXX")"
fenced=false
created=false
cleanup() {
 local status=$?
 trap - EXIT
 if [[ "$fenced" == true ]]; then admin -c 'ALTER DATABASE postgres ALLOW_CONNECTIONS true;' || status=1; fi
 if [[ "$created" == true ]]; then admin -c "DROP DATABASE $peer;" || status=1; fi
 rm -f -- "$draft" || status=1
 exit "$status"
}
trap cleanup EXIT
node --input-type=module - "$work" "$draft" <<'JS'
import {readFileSync,writeFileSync} from "node:fs";
import {createHash} from "node:crypto";
import {composePackageRepairs} from "./scripts/pr359-cba-compose-package-repairs.mjs";
const [work,draft]=process.argv.slice(2);
const bytes=readFileSync(work+"/import.sql");
const {draftSql,...evidence}=composePackageRepairs(bytes,createHash("sha256").update(bytes).digest("hex"));
writeFileSync(draft,draftSql,{mode:0o600});
writeFileSync(work+"/repaired-source.json",JSON.stringify(evidence),{flag:"wx",mode:0o600});
JS
# Audit the exact draft bytes before allowing any draft SQL into PostgreSQL.
# Composition separately pins the exact changed function bodies; this only
# proves the ordered top-level statement classes did not change.
read -r archive_sha repaired_sha < <(node -e '
 const j=JSON.parse(require("node:fs").readFileSync(process.argv[1]));
 process.stdout.write(j.inputSha256+" "+j.draftSha256+"\n");
' "$work/repaired-source.json")
[[ "$archive_sha" =~ ^[0-9a-f]{64}$ && "$repaired_sha" =~ ^[0-9a-f]{64}$ ]]
python3 scripts/pr359-cba-audit-inert-import.py "$work/import.sql" "$archive_sha" --repaired "$draft" "$repaired_sha"
admin -c 'ALTER DATABASE postgres ALLOW_CONNECTIONS false;'
fenced=true
# No background worker signals. If a worker won't leave, abort the experiment.
drained="$(admin -c "SELECT coalesce(bool_and(pg_terminate_backend(pid,5000)),true) FROM pg_stat_activity WHERE datname='postgres' AND backend_type='client backend';")"
[[ "$drained" == t || "$drained" == f ]]
for ((i=0;i<100;i++)); do
 remaining="$(admin -c "SELECT count(*) FROM pg_stat_activity WHERE datname='postgres';")"
 [[ "$remaining" =~ ^[0-9]+$ ]]
 [[ "$remaining" != 0 ]] || break
 sleep .2
done
[[ "$remaining" == 0 ]] || { echo 'PR359_CBA_REPAIRED_PEER_TEMPLATE_BUSY' >&2; exit 1; }
admin -c "CREATE DATABASE $peer WITH TEMPLATE postgres OWNER postgres;"
created=true
admin -c 'ALTER DATABASE postgres ALLOW_CONNECTIONS true;'
fenced=false
[[ "$(sql -qAt -c "SELECT current_database()='$peer' AND inet_server_addr() IS NULL AND NOT pg_is_in_recovery()
  AND to_regclass('auth.users') IS NOT NULL AND to_regclass('public.tenants') IS NULL
  AND NOT EXISTS(SELECT 1 FROM pg_namespace WHERE nspname IN ('private','powerhub_private'));" </dev/null)" == t ]]
sql -qAt < scripts/pr359-cba-provider-fingerprint.sql | cmp -s "$work/provider-before.json" -
cat scripts/pr359-cba-import-role-observation.sql "$draft" | sql --single-transaction -q -f -
# These queries run on fresh connections, proving the candidate DDL committed.
sql -qAt < scripts/pr359-cba-provider-fingerprint.sql | cmp -s "$work/provider-before.json" -
sql -qAt < scripts/pr359-cba-candidate-catalog.sql > "$work/repaired-peer-catalog.json"
docker_local exec "$container" pg_dump -w -h /var/run/postgresql -U postgres -d "$peer" \
 --schema-only --schema=public --schema=private --schema=powerhub_private --strict-names --format=plain --no-comments --no-security-labels > "$work/repaired-peer-dump.sql"
sql -qAt <<'SQL' > "$work/repaired-peer-empty.txt"
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SELECT format('SELECT %L WHERE EXISTS(SELECT 1 FROM %I.%I LIMIT 1);',n.nspname||'.'||c.relname,n.nspname,c.relname)
 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname IN ('public','private','powerhub_private') AND c.relkind IN ('r','p')
 AND NOT EXISTS(SELECT 1 FROM pg_depend d WHERE d.classid='pg_class'::regclass AND d.objid=c.oid AND d.deptype='e')
\gexec
SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname IN ('public','private','powerhub_private') AND c.relkind IN ('r','p')
 AND NOT EXISTS(SELECT 1 FROM pg_depend d WHERE d.classid='pg_class'::regclass AND d.objid=c.oid AND d.deptype='e');
ROLLBACK;
SQL
[[ "$(cat "$work/repaired-peer-empty.txt")" =~ ^[1-9][0-9]*$ ]]
echo 'PR359_CBA_REPAIRED_PEER_COMMIT_OBSERVED disposable=true hosted=false'
# Exercise the already restored real trigger without leaving a seal or a queue
# row. The independently verified reference catalogue supplies package codes.
reference="$RUNNER_TEMP/cba-independent-input/reference-seed-candidate.json"
[[ -s "$reference" && ! -L "$reference" && "$(wc -c < "$reference")" -le 100000 ]]
# The app-only archive deliberately excludes provider-owned attachments.
# Rehearse exact latest historical Storage and Realtime policy statements and
# private bucket metadata in a separate disposable rollback transaction.
node --test scripts/pr359-cba-managed-feature-source.test.mjs
managed_scope_sql="SELECT jsonb_build_object('tables',(SELECT jsonb_agg(jsonb_build_array(c.oid,c.relowner,c.relacl,c.relrowsecurity,c.relforcerowsecurity) ORDER BY c.oid) FROM pg_class c WHERE c.oid IN ('storage.objects'::regclass,'storage.buckets'::regclass,'realtime.messages'::regclass) OR c.oid=to_regclass('storage.buckets_analytics')),'policies',(SELECT count(*) FROM pg_policy WHERE polrelid IN ('storage.objects'::regclass,'realtime.messages'::regclass)),'buckets',(SELECT count(*) FROM storage.buckets),'objects',(SELECT count(*) FROM storage.objects));"
sql -qAt -c "$managed_scope_sql" </dev/null > "$work/managed-feature-before.json"
node scripts/pr359-cba-managed-feature-source.mjs > "$work/managed-feature-source.json"
node scripts/pr359-cba-managed-feature-source.mjs --report-rls-only > "$work/managed-feature-rls-alternative-source.json"
# A managed-provider permission blocker must be explicit, but should not
# discard unrelated independent finance/browser/readings evidence.
if managed_proof="$({ cat supabase/tests/pr359_cba_managed_feature_rollback_before.sql; node scripts/pr359-cba-managed-feature-source.mjs --emit-disposable; cat supabase/tests/pr359_cba_managed_feature_rollback_after.sql; } | sql -qAt -f - 2>&1)" && grep -Fxq 'PR359_CBA_MANAGED_FEATURE_SOURCE_ROLLBACK_PASS policies=7 dependencies=12 private_bucket_metadata=true storage_acl_exact=true no_objects=true hosted=false' <<< "$managed_proof"; then
 printf '%s\n' "$managed_proof"
 printf '%s\n' success > "$work/managed-feature-outcome.txt"
else
 printf '%s\n' "$managed_proof" | grep -E 'ERROR:|WARNING:' | tail -8 || :
 printf '%s\n' failure > "$work/managed-feature-outcome.txt"
 echo 'PR359_CBA_MANAGED_FEATURE_SOURCE_ROLLBACK_PENDING hosted=false release_authorized=false'
fi
sql -qAt -c "$managed_scope_sql" </dev/null | cmp -s "$work/managed-feature-before.json" -
node --test scripts/pr359-cba-managed-feature-access-compose.test.mjs
# Behavioral policy access is distinct from source/ACL/catalog composition.
# Reuse the exact existing privacy transaction only after its managed metadata
# prerequisite succeeds, and keep the mandatory original privacy proof below.
if [[ "$(cat "$work/managed-feature-outcome.txt")" == success ]]; then
 if access_proof="$(node scripts/pr359-cba-managed-feature-access-compose.mjs | sql -qAt -v cba_reference_seed_json="$(cat "$reference")" -f - 2>&1)" && grep -Fxq 'PR359_CBA_MANAGED_FEATURE_ACCESS_LOCAL_PASS owner_storage=true owner_realtime=true orphan_denied=true foreign_denied=true anon_denied=true direct_storage_write_denied=true metadata_only=true hosted=false' <<< "$access_proof"; then
  printf '%s\n' "$access_proof"
  printf '%s\n' success > "$work/managed-feature-access-outcome.txt"
 else
  printf '%s\n' "$access_proof" | grep -E 'ERROR:|WARNING:' | tail -8 || :
  printf '%s\n' failure > "$work/managed-feature-access-outcome.txt"
  echo 'PR359_CBA_MANAGED_FEATURE_ACCESS_LOCAL_PENDING hosted=false release_authorized=false'
 fi
else
 printf '%s\n' blocked_on_metadata > "$work/managed-feature-access-outcome.txt"
 echo 'PR359_CBA_MANAGED_FEATURE_ACCESS_BLOCKED_ON_METADATA hosted=false'
fi
sql -qAt -c "$managed_scope_sql" </dev/null | cmp -s "$work/managed-feature-before.json" -
# Provider-owned ACLs can be grantor-sensitive. Keep the strict result above;
# a separate restrictive RLS witness does NOT authorize semantic substitution.
if [[ "$(cat "$work/managed-feature-outcome.txt")" == failure ]]; then
 if rls_proof="$(node scripts/pr359-cba-managed-feature-access-compose.mjs --rls-alternative | sql -qAt -v cba_reference_seed_json="$(cat "$reference")" -f - 2>&1)" && grep -Fxq 'PR359_CBA_MANAGED_FEATURE_RLS_ALTERNATIVE_ACCESS_PASS owner_storage=true owner_realtime=true orphan_denied=true foreign_denied=true anon_denied=true direct_storage_write_denied=true service_role_reads=true provider_acl_unchanged=true historical_acl_matched=false semantic_acceptance=false metadata_only=true hosted=false' <<< "$rls_proof"; then
  printf '%s\n' "$rls_proof"
  printf '%s\n' success > "$work/managed-feature-rls-alternative-outcome.txt"
 else
  printf '%s\n' "$rls_proof" | grep -E 'ERROR:|WARNING:' | tail -8 || :
  printf '%s\n' failure > "$work/managed-feature-rls-alternative-outcome.txt"
  echo 'PR359_CBA_MANAGED_FEATURE_RLS_ALTERNATIVE_PENDING historical_acl_matched=false semantic_acceptance=false hosted=false'
 fi
else
 printf '%s\n' not_needed > "$work/managed-feature-rls-alternative-outcome.txt"
fi
sql -qAt -c "$managed_scope_sql" </dev/null | cmp -s "$work/managed-feature-before.json" -
rm -f -- "$work/managed-feature-before.json"
sql -qAt -v cba_reference_seed_json="$(cat "$reference")" < supabase/tests/pr359_cba_repaired_peer_chat_privacy.sql
queue_proof="$(sql -qAt -v cba_reference_seed_json="$(cat "$reference")" < supabase/tests/pr359_cba_repaired_peer_queue_epoch.sql)"
printf '%s\n' "$queue_proof"
grep -Fxq 'PR359_CBA_QUEUE_REAL_CLAIM_DENIED_PASS actual_rpc=true queue_unchanged=true hosted=false' <<< "$queue_proof"
grep -Fxq 'PR359_CBA_REPAIRED_PEER_QUEUE_READY_PASS manual_and_invoice=true provider_state_denied=true hosted=false' <<< "$queue_proof"
grep -Fxq 'PR359_CBA_REPAIRED_PEER_QUEUE_EPOCH_PASS prepared_denied=true runtime_seal_read_only=true wrong_project_denied=true manual_and_invoice=true old_writer_denied=true no_provider_attempt=true hosted=false' <<< "$queue_proof"
# Use the actual restored reservation RPC and a separate rollback transaction.
offline_proof="$(sql -qAt < supabase/tests/pr359_cba_repaired_peer_offline_epoch.sql)"
printf '%s\n' "$offline_proof"
grep -Fxq 'PR359_CBA_REPAIRED_PEER_OFFLINE_EPOCH_PASS prepared_denied=true wrong_revision_denied=true window_48h=true nonshortening=true second_device_denied=true online_unchanged=true no_grant_issued=true hosted=false' <<< "$offline_proof"
# Prove all twelve reviewed boundaries are default-closed and lane-scoped
# simultaneously, against the exact already restored SHA, never a live project.
[[ "$repaired_sha" =~ ^[0-9a-f]{64}$ && "$GITHUB_SHA" =~ ^[0-9a-f]{40}$ ]]
# Send the source through stdin: the CI container has no checkout mount.
kernel='supabase/tests/pr359_cba_repaired_peer_prepare_kernel.sql'
continuation='supabase/tests/pr359_cba_repaired_peer_combined_admission.sql'
[[ -s "$kernel" && -s "$continuation" ]]
combined_proof="$(cat "$kernel" "$continuation" | sql -qAt -v cba_observed_revision="$GITHUB_SHA" -v cba_observed_repaired_sha="$repaired_sha")"
printf '%s\n' "$combined_proof"
grep -Fxq 'PR359_CBA_REPAIRED_PEER_COMBINED_ADMISSION_PASS default_denied=12 lane_isolated=true wrong_package_denied=true revoked_denied=true acl_preserved=true rolled_back=true hosted=false' <<< "$combined_proof"
# Prove committed revocation ordering and restore catalog parity before finance preparation.
source scripts/pr359-cba-offline-revocation-race.sh
cba_offline_revocation_race
sql -qAt < scripts/pr359-cba-candidate-catalog.sql | cmp -s "$work/repaired-peer-catalog.json" -
echo 'PR359_CBA_REPAIRED_PEER_POST_REHEARSAL_PARITY_PASS catalog_unchanged=true hosted=false'

# After catalog parity, commit only the default-closed preparation on the same
# disposable peer. Every sql call below uses a fresh connection; the EXIT trap
# drops the entire peer. No prepared registry or modified routine is exported.
# Replay the exact file published by this job, not another source copy.
bundle="$RUNNER_TEMP/cba-disposable-preparation-package"
mkdir -m 700 "$bundle"
{
 printf '%s\n' '\set ON_ERROR_STOP on'
 cat "$kernel"
 printf '%s\n' 'COMMIT;' '\echo PR359_CBA_COMBINED_PREPARATION_COMMITTED_DISPOSABLE'
} > "$bundle/prepare-disposable.sql"
prepared="$(sql -qAt -v cba_observed_revision="$GITHUB_SHA" \
  -v cba_observed_repaired_sha="$repaired_sha" < "$bundle/prepare-disposable.sql")"
grep -Fxq 'PR359_CBA_COMBINED_PREPARATION_COMMITTED_DISPOSABLE' <<< "$prepared"
# Capture from a new connection, before any approval update. An exact,
# non-executable inventory for composing the reviewed preparation package.
sql -qAt < scripts/pr359-cba-prepared-lane-inventory.sql > "$RUNNER_TEMP/cba-prepared-lane-inventory.json"
node --input-type=module - "$RUNNER_TEMP/cba-prepared-lane-inventory.json" "$GITHUB_SHA" "$repaired_sha" <<'JS'
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
const [file,revision,draftSha256]=process.argv.slice(2);
const j=JSON.parse(readFileSync(file,"utf8"));
assert.deepEqual([j.format,j.revision,j.draftSha256,j.schemaEpoch],["powerhub-prepared-lane-inventory-v1",revision,draftSha256,2]);
for(const k of ["hosted","activationAuthorized","installAuthorized","releaseAuthorized"]) assert.equal(j[k],false);
assert.deepEqual(j.decisions,[{lane:"finance",approved:false},{lane:"offline",approved:false},{lane:"queue",approved:false}]);
assert.equal(j.routines.length,15);
assert.equal(new Set(j.routines.map(x=>x.identity)).size,15);
for (const [lane,n] of [["finance",13],["offline",1],["queue",1]]) assert.equal(j.routines.filter(x=>x.lane===lane).length,n);
for(const [name,definer] of [["powerhub_refund_subscriber_security_deposit",true],["powerhub_financial_gl_post_source",false],["powerhub_financial_gl_recognize_billed_service",false]]){
 const root=j.routines.filter(x=>x.identity.startsWith("public."+name+"("));
 assert.equal(root.length,1);assert.equal(root[0].lane,"finance");assert.equal(root[0].securityDefiner,definer);
}

for (const f of j.routines) {
 assert.match(f.bodySha256,/^[a-f0-9]{64}$/);
 assert.equal(f.owner,"postgres");
 assert.equal(f.browserExecute,false);
 assert.equal(f.serviceExecute,f.lane!=="queue");
}
console.log("PR359_CBA_PREPARED_LANE_INVENTORY_PASS committed=true lanes=3 routines=15 original=12 scoped_finance_writers=3 approved=0 hosted=false");
JS
# Add the measured post-commit closed state to the replay package.
install -m 600 "$RUNNER_TEMP/cba-prepared-lane-inventory.json" "$bundle/prepared-inventory.json"
install -m 600 "$work/managed-feature-source.json" "$bundle/managed-feature-source.json"
install -m 600 "$work/managed-feature-outcome.txt" "$bundle/managed-feature-outcome.txt"
install -m 600 "$work/managed-feature-access-outcome.txt" "$bundle/managed-feature-access-outcome.txt"
install -m 600 "$work/managed-feature-rls-alternative-outcome.txt" "$bundle/managed-feature-rls-alternative-outcome.txt"
install -m 600 "$work/managed-feature-rls-alternative-source.json" "$bundle/managed-feature-rls-alternative-source.json"
rm -f -- "$work/managed-feature-source.json" "$work/managed-feature-outcome.txt" "$work/managed-feature-access-outcome.txt" "$work/managed-feature-rls-alternative-outcome.txt" "$work/managed-feature-rls-alternative-source.json"
printf '%s\n' 'disposable_only=true' 'hosted_install_authorized=false' 'activation_authorized=false' 'release_authorized=false' > "$bundle/scope.txt"
(cd "$bundle" && sha256sum prepare-disposable.sql prepared-inventory.json scope.txt managed-feature-source.json managed-feature-outcome.txt managed-feature-access-outcome.txt managed-feature-rls-alternative-source.json managed-feature-rls-alternative-outcome.txt > SHA256SUMS && sha256sum -c SHA256SUMS)
# Convert the exact measured 15 prepared routines to permanent candidate
# guard names on this disposable peer, then roll back everything. The
# permanent registry has no target or decision rows and cannot be activated.
launch_pins="$(node --input-type=module - "$draft" "$kernel" "$RUNNER_TEMP/cba-prepared-lane-inventory.json" "$GITHUB_SHA" "$repaired_sha" <<'JS'
import {readFileSync} from 'node:fs';import {derivePermanentLaunchBodyPins} from './scripts/pr359-cba-launch-candidate-manifest.mjs';
const [draft,kernel,inventory,revision,repaired]=process.argv.slice(2);process.stdout.write(JSON.stringify(derivePermanentLaunchBodyPins(readFileSync(draft),readFileSync(kernel,'utf8'),JSON.parse(readFileSync(inventory,'utf8')),revision,repaired)));
JS
)"
sql -qAt < scripts/pr359-cba-candidate-catalog.sql > "$work/permanent-before-catalog.json"
launch_proof="$(sql -qAt -v cba_launch_pins="$launch_pins" < supabase/tests/pr359_cba_launch_registry_closed.sql)"
grep -Fxq 'PR359_CBA_PERMANENT_REGISTRY_CLOSED_PASS routines=15 unbound=true owner_only=true body_acl_exact=true actual_refund_offline_queue_denied=true rollback=true hosted=false' <<< "$launch_proof"
printf '%s\n' "$launch_proof"
sql -qAt < scripts/pr359-cba-prepared-lane-inventory.sql | cmp -s "$RUNNER_TEMP/cba-prepared-lane-inventory.json" -
sql -qAt < scripts/pr359-cba-candidate-catalog.sql | cmp -s "$work/permanent-before-catalog.json" -
rm -f -- "$work/permanent-before-catalog.json"
sql -qAt -v cba_observed_revision="$GITHUB_SHA" -v cba_observed_repaired_sha="$repaired_sha" <<'SQL'
BEGIN;
SELECT count(*)=1 AS exact_target FROM cba_combined_admission_probe.target
 WHERE revision=:'cba_observed_revision' AND repaired_sha=:'cba_observed_repaired_sha'
  AND epoch=2 AND database_oid=(SELECT oid FROM pg_database WHERE datname=current_database())
\gset
\if :exact_target
\else
SELECT 1/0;
\endif
SET LOCAL ROLE service_role;
DO $prepared$
BEGIN
 IF cba_combined_admission_probe.admits('finance') OR cba_combined_admission_probe.admits('offline')
 OR cba_combined_admission_probe.admits('queue') THEN
  RAISE EXCEPTION 'CB_A_COMMITTED_PREPARATION_ACTIVATED_LANE';
 END IF;
 BEGIN
  PERFORM public.powerhub_cba_deposit_application_correction_approve(NULL::bigint,NULL::bigint,NULL::uuid,NULL::bigint);
  RAISE EXCEPTION 'CB_A_COMMITTED_PREPARATION_ADMITTED_FINANCE';
 EXCEPTION WHEN insufficient_privilege THEN
  IF SQLERRM<>'CB_A_COMBINED_LANE_NOT_APPROVED' THEN RAISE; END IF;
 END;
END $prepared$;
ROLLBACK;
SQL
# Even a separately committed approval for the wrong package stays denied.
sql -qAt <<'SQL'
BEGIN;
SELECT 1 FROM cba_combined_admission_probe.target WHERE singleton FOR SHARE;
UPDATE cba_combined_admission_probe.decision
 SET approved=true,repaired_sha=CASE WHEN repaired_sha=repeat('e',64) THEN repeat('d',64) ELSE repeat('e',64) END WHERE lane='finance';
COMMIT;
SQL
[[ "$(sql -qAt -c "SET ROLE service_role; SELECT cba_combined_admission_probe.admits('finance');")" == f ]]
# The exact tuple is admitted only after a distinct owner transaction commits;
# no finance operation or external send is performed under approval.
sql -qAt <<'SQL'
BEGIN;
SELECT 1 FROM cba_combined_admission_probe.target WHERE singleton FOR SHARE;
UPDATE cba_combined_admission_probe.decision d SET repaired_sha=t.repaired_sha
 FROM cba_combined_admission_probe.target t WHERE d.lane='finance' AND t.singleton;
COMMIT;
SQL
[[ "$(sql -qAt -c "SET ROLE service_role; SELECT cba_combined_admission_probe.admits('finance') AND NOT cba_combined_admission_probe.admits('offline') AND NOT cba_combined_admission_probe.admits('queue');")" == t ]]
echo 'PR359_CBA_FINANCE_COMMITTED_PREPARATION_PASS prepared_denied=true wrong_package_denied=true separate_owner_commit=true other_lanes_closed=true hosted=false'

# A real readonly balance call, not only a Boolean lane check.
sql -qAt -v cba_reference_seed_json="$(cat "$reference")" < supabase/tests/pr359_cba_repaired_peer_finance_approval_sample.sql
lot_snapshot() {
 sql -qAt -c "SELECT jsonb_agg(to_jsonb(l) ORDER BY id) FROM public.subscriber_balance_ledger l;" </dev/null
}
finance_rows="$(lot_snapshot)"
[[ -n "$finance_rows" ]]
sql -qAt <<'SQL'
BEGIN READ ONLY;
SET LOCAL ROLE service_role;
DO $approved$
DECLARE r public.subscriber_balance_ledger%ROWTYPE;
BEGIN
 SELECT * INTO STRICT r FROM public.subscriber_balance_ledger WHERE idempotency_key='cba-finance-activation-receipt';
 IF public.powerhub_cba_deposit_receipt_lot_balance(r.tenant_id,r.site_id,r.subscriber_id,r.id,'infinity') IS DISTINCT FROM 27.50
 THEN RAISE EXCEPTION 'CB_A_FINANCE_APPROVED_BALANCE_MISMATCH'; END IF;
END $approved$;
ROLLBACK;
SQL
sql -qAt -c "BEGIN;SELECT 1 FROM cba_combined_admission_probe.target WHERE singleton FOR SHARE;UPDATE cba_combined_admission_probe.decision SET approved=false WHERE lane='finance';COMMIT;" </dev/null
sql -qAt <<'SQL'
BEGIN READ ONLY;
SET LOCAL ROLE service_role;
DO $revoked$
DECLARE r public.subscriber_balance_ledger%ROWTYPE;
BEGIN
 SELECT * INTO STRICT r FROM public.subscriber_balance_ledger WHERE idempotency_key='cba-finance-activation-receipt';
 BEGIN
  PERFORM public.powerhub_cba_deposit_receipt_lot_balance(r.tenant_id,r.site_id,r.subscriber_id,r.id,'infinity');
  RAISE EXCEPTION 'CB_A_FINANCE_REVOKED_BALANCE_ADMITTED';
 EXCEPTION WHEN insufficient_privilege THEN
  IF SQLERRM<>'CB_A_COMBINED_LANE_NOT_APPROVED' THEN RAISE; END IF;
 END;
END $revoked$;
ROLLBACK;
SQL
[[ "$finance_rows" == "$(lot_snapshot)" ]]
echo 'PR359_CBA_FINANCE_REAL_APPROVAL_PASS balance=27.50 revoked_denied=true ledger_unchanged=true hosted=false'

# Exercise actual offline and queue calls using the same committed registry.
# Leave finance read-only custody unchanged and every decision revoked.
source scripts/pr359-cba-combined-lane-real-race.sh
cba_combined_lane_real_race
[[ "$finance_rows" == "$(lot_snapshot)" ]]
cba_combined_finance_refund_race
