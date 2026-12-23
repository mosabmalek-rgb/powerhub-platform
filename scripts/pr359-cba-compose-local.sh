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
source_fenced=false
snapshot_requested=false
snapshot_stage=''
if [[ -n "${CBA_SCHEMA_SNAPSHOT:-}" ]]; then
  [[ "$kind" == historical-candidate &&
     "${GITHUB_ACTIONS:-}" == true &&
     "${GITHUB_REF:-}" == refs/heads/test/cba-runtime-integration-20261207 &&
     -n "${RUNNER_TEMP:-}" &&
     "$CBA_SCHEMA_SNAPSHOT" == "$RUNNER_TEMP/cba-public-schema-candidate" &&
     ! -e "$CBA_SCHEMA_SNAPSHOT" && ! -L "$CBA_SCHEMA_SNAPSHOT" ]] || exit 2
  snapshot_requested=true
fi
# Only the historical candidate may use the privileged local maintenance
# session. It is needed to preserve Supabase-owned objects and pg_cron
# extension membership rather than changing owners to make pg_restore pass.
admin_local() { docker_local exec -i "$source" psql -X -w -h /var/run/postgresql -U supabase_admin -d template1 -v ON_ERROR_STOP=1 -qAt "$@"; }
restore_source_connections() {
  if [[ "$source_fenced" == true ]]; then
    admin_local -c 'ALTER DATABASE postgres ALLOW_CONNECTIONS true;' || return 1
    source_fenced=false
  fi
}
cleanup() {
  if [[ -n "$snapshot_stage" ]]; then
    rm -f -- "$snapshot_stage/public-schema.sql" "$snapshot_stage/manifest.txt" "$snapshot_stage/SHA256SUMS" "$snapshot_stage/source-inventory.json" "$snapshot_stage/application-schema.sql" "$snapshot_stage/candidate-catalog.json" "$snapshot_stage/candidate-identity-comparison.json" "$snapshot_stage/reference-seed-candidate.json"
    rmdir -- "$snapshot_stage" || return 1
    snapshot_stage=''
  fi
  restore_source_connections || return 1
  if [[ "$created" == true ]]; then
    docker_local exec "$source" dropdb -w -h /var/run/postgresql -U postgres "$clone" || return 1
  fi
}
trap cleanup EXIT
if [[ "$kind" == historical-candidate ]]; then
  # Run 48147955847 proved logical restore as postgres fails on
  # ALTER SCHEMA auth OWNER TO supabase_admin. Use a physical database
  # template copy in the already verified disposable local cluster:
  # no ownership/ACL stripping and no recreation of managed extensions.
  [[ "$name" == /supabase_db_pr359-cba-local-schema &&
     "${GITHUB_ACTIONS:-}" == true &&
     "${GITHUB_REF:-}" == refs/heads/test/cba-runtime-integration-20261207 ]] || exit 2
  [[ "$(admin_local -c "SELECT current_user='supabase_admin' AND EXISTS(SELECT 1 FROM pg_roles WHERE rolname=current_user AND rolsuper) AND EXISTS(SELECT 1 FROM pg_database WHERE datname='postgres' AND datallowconn) AND NOT EXISTS(SELECT 1 FROM pg_database WHERE datname='pr359_runtime_integration_test') AND current_setting('cron.launch_active_jobs',true)='off';")" == t ]] ||
    { echo 'PR359_CBA_LOCAL_TEMPLATE_PREREQUISITES_BLOCKED' >&2; exit 1; }
  # A physical copy preserves the source catalogs, including object OIDs,
  # ACLs, RLS, and owners. Compare catalog fingerprints before installing
  # the draft. Database-level ACL/settings are not copied by CREATE DATABASE
  # and are not covered by this non-authorizing composition.
  catalog_fingerprint() {
    docker_local exec -i "$source" psql -X -w -h /var/run/postgresql -U postgres -d "$1" -v ON_ERROR_STOP=1 -qAt <<'SQL'
WITH objects AS (
 SELECT 'schema:'||oid AS key, to_jsonb(n)::text AS value
 FROM pg_namespace n WHERE nspname IN ('public','private','powerhub_private','auth','storage','cron')
 UNION ALL
 SELECT 'relation:'||c.oid, (to_jsonb(c)-ARRAY['relpages','reltuples','relallvisible','relallfrozen','relfrozenxid','relminmxid'])::text
 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname IN ('public','private','powerhub_private','auth','storage','cron')
 UNION ALL
 SELECT 'routine:'||p.oid, to_jsonb(p)::text
 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE n.nspname IN ('public','private','powerhub_private','auth','storage','cron')
 UNION ALL
 SELECT 'extension:'||oid, to_jsonb(e)::text FROM pg_extension e
 UNION ALL
 SELECT 'attribute:'||a.attrelid||':'||a.attnum, to_jsonb(a)::text
 FROM pg_attribute a JOIN pg_class c ON c.oid=a.attrelid JOIN pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname IN ('public','private','powerhub_private','auth','storage','cron')
 UNION ALL
 SELECT 'default:'||a.oid, to_jsonb(a)::text
 FROM pg_attrdef a JOIN pg_class c ON c.oid=a.adrelid JOIN pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname IN ('public','private','powerhub_private','auth','storage','cron')
 UNION ALL
 SELECT 'constraint:'||c.oid, to_jsonb(c)::text
 FROM pg_constraint c JOIN pg_namespace n ON n.oid=c.connamespace
 WHERE n.nspname IN ('public','private','powerhub_private','auth','storage','cron')
 UNION ALL
 SELECT 'index:'||i.indexrelid, to_jsonb(i)::text
 FROM pg_index i JOIN pg_class c ON c.oid=i.indrelid JOIN pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname IN ('public','private','powerhub_private','auth','storage','cron')
 UNION ALL
 SELECT 'trigger:'||t.oid, to_jsonb(t)::text
 FROM pg_trigger t JOIN pg_class c ON c.oid=t.tgrelid JOIN pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname IN ('public','private','powerhub_private','auth','storage','cron')
 UNION ALL
 SELECT 'policy:'||p.oid, to_jsonb(p)::text
 FROM pg_policy p JOIN pg_class c ON c.oid=p.polrelid JOIN pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname IN ('public','private','powerhub_private','auth','storage','cron')
 UNION ALL
 SELECT 'dependency:'||dep.classid||':'||dep.objid||':'||dep.objsubid||':'||dep.refclassid||':'||dep.refobjid||':'||dep.refobjsubid||':'||dep.deptype::text,
   to_jsonb(dep)::text
 FROM pg_depend dep
 -- Local database catalog only; cross-database shared dependencies are
 -- separate from this template-copy comparison.
)
SELECT md5(string_agg(key||':'||value,E'\n' ORDER BY key)) FROM objects;
SQL
  }
  # Fingerprint only security/definition metadata, not mutable relation
  # statistics (a checkpoint/autovacuum may update those during copying).
  source_catalog="$(catalog_fingerprint postgres)"
  [[ "$source_catalog" =~ ^[a-f0-9]{32}$ ]] || exit 1
  # Block new connections before draining sessions, strictly to the local
  # postgres database; maintenance remains connected via template1.
  admin_local -c 'ALTER DATABASE postgres ALLOW_CONNECTIONS false;'
  source_fenced=true
  # A session may exit between pg_stat_activity and pg_terminate_backend.
  # Run 48152343570 observed a non-backend PID warning in that window.
  # Never signal extension/background workers; only client backends may be
  # terminated. Do not ignore SQL failures or remaining sessions: the fresh census
  # after fencing is authoritative, and CREATE DATABASE checks again.
  if ! drain_result="$(admin_local -c "SELECT coalesce(bool_and(pg_terminate_backend(pid,5000)),true) FROM pg_stat_activity WHERE datname='postgres' AND backend_type='client backend';")"; then
    echo 'PR359_CBA_LOCAL_TEMPLATE_SESSION_DRAIN_FAILED' >&2; exit 1
  fi
  [[ "$drain_result" == t || "$drain_result" == f ]] ||
    { echo 'PR359_CBA_LOCAL_TEMPLATE_SESSION_DRAIN_FAILED' >&2; exit 1; }
  # A departing worker may briefly remain visible after fencing. Keep the
  # all-backend guard; do not signal workers or retry the clone itself.
  for census_attempt in 1 2 3 4 5; do
    if ! remaining="$(admin_local -c "SELECT count(*) FROM pg_stat_activity WHERE datname='postgres';")" ||
       [[ ! "$remaining" =~ ^[0-9]+$ ]]; then
      echo 'PR359_CBA_LOCAL_TEMPLATE_SESSION_CENSUS_FAILED' >&2; exit 1
    fi
    [[ "$remaining" == 0 ]] && break
    if [[ "$census_attempt" != 5 ]]; then sleep 0.2; fi
  done
  if [[ "$remaining" != 0 ]]; then
    echo 'PR359_CBA_LOCAL_TEMPLATE_SESSIONS_REMAIN' >&2
    if backend_counts="$(admin_local -c "SELECT backend_type || '=' || count(*) FROM pg_stat_activity WHERE datname='postgres' GROUP BY backend_type ORDER BY backend_type;")"; then
      printf 'PR359_CBA_LOCAL_TEMPLATE_BACKEND_COUNTS\n%s\n' "$backend_counts" >&2
    fi
    exit 1
  fi
  if [[ "$drain_result" == f ]]; then
    echo 'PR359_CBA_LOCAL_TEMPLATE_SESSION_EXIT_RACE_RESOLVED'
  fi
  admin_local -c 'CREATE DATABASE pr359_runtime_integration_test WITH TEMPLATE postgres OWNER postgres;'
  created=true
  restore_source_connections
  [[ "$(admin_local -c "SELECT EXISTS(SELECT 1 FROM pg_database WHERE datname='postgres' AND datallowconn) AND current_setting('cron.launch_active_jobs',true)='off';")" == t ]] || exit 1
  clone_catalog="$(catalog_fingerprint "$clone")"
  [[ "$clone_catalog" == "$source_catalog" ]] || { echo 'PR359_CBA_LOCAL_TEMPLATE_CATALOG_MISMATCH' >&2; exit 1; }
  echo 'PR359_CBA_LOCAL_TEMPLATE_CATALOG_PARITY_PASS; expanded object, constraint, index, policy, trigger and local dependency comparison; database-level settings acceptance unresolved'
  # CREATE DATABASE TEMPLATE does not copy all per-database properties.
  # Measure equality separately. Never print settings/ACL contents, copy
  # privileges, modify settings or treat a match as hosted acceptance.
  db_metadata="$(admin_local -c "/* CBA_DATABASE_METADATA_COMPARE */
    WITH src AS (SELECT * FROM pg_database WHERE datname='postgres'),
         dst AS (SELECT * FROM pg_database WHERE datname='pr359_runtime_integration_test'),
         cfg AS (
          SELECT setdatabase, jsonb_agg(jsonb_build_array(setrole,to_jsonb(setconfig)) ORDER BY setrole) AS settings
          FROM pg_db_role_setting WHERE setdatabase IN ((SELECT oid FROM src),(SELECT oid FROM dst))
          GROUP BY setdatabase
         )
    SELECT (s.datdba=d.datdba), (s.datacl IS NOT DISTINCT FROM d.datacl),
           (s.encoding=d.encoding AND s.datcollate=d.datcollate AND s.datctype=d.datctype
            AND s.datlocprovider=d.datlocprovider AND s.dattablespace=d.dattablespace AND s.datconnlimit=d.datconnlimit),
           (coalesce(sc.settings,'[]'::jsonb)=coalesce(dc.settings,'[]'::jsonb))
    FROM src s CROSS JOIN dst d LEFT JOIN cfg sc ON sc.setdatabase=s.oid LEFT JOIN cfg dc ON dc.setdatabase=d.oid;")"
  [[ "$db_metadata" =~ ^[tf][|][tf][|][tf][|][tf]$ ]] || { echo 'PR359_CBA_LOCAL_DATABASE_METADATA_UNCONFIRMED' >&2; exit 1; }
  IFS='|' read -r db_owner_equal db_acl_equal db_properties_equal db_settings_equal <<< "$db_metadata"
  echo "PR359_CBA_LOCAL_DATABASE_METADATA_OBSERVED owner=$db_owner_equal acl=$db_acl_equal properties=$db_properties_equal role_settings=$db_settings_equal; non-authorizing"
  if [[ "$db_metadata" != 't|t|t|t' ]]; then
    echo 'PR359_CBA_LOCAL_DATABASE_METADATA_DIFFERENCE; no changes applied; acceptance unresolved'
  fi
  # Distinguish raw ACL representation from actual explicit/default grant
  # tuples. Compare per-database role settings as sets, without logging values,
  # role identities or configuration names. This is read-only characterization.
  metadata_counts="$(admin_local -c "/* CBA_DATABASE_METADATA_COUNTS */
    WITH db AS (
      SELECT oid,datname,datdba,datacl FROM pg_database WHERE datname IN ('postgres','pr359_runtime_integration_test')
    ), grants AS (
      SELECT d.datname,a.grantor,a.grantee,a.privilege_type,a.is_grantable
      FROM db d CROSS JOIN LATERAL aclexplode(coalesce(d.datacl,acldefault('d',d.datdba))) a
    ), settings AS (
      SELECT d.datname,s.setrole,c.setting
      FROM db d JOIN pg_db_role_setting s ON s.setdatabase=d.oid
      CROSS JOIN LATERAL unnest(s.setconfig) c(setting)
    ), src_grants AS (SELECT grantor,grantee,privilege_type,is_grantable FROM grants WHERE datname='postgres'),
    dst_grants AS (SELECT grantor,grantee,privilege_type,is_grantable FROM grants WHERE datname='pr359_runtime_integration_test'),
    src_settings AS (SELECT setrole,setting FROM settings WHERE datname='postgres'),
    dst_settings AS (SELECT setrole,setting FROM settings WHERE datname='pr359_runtime_integration_test')
    SELECT (SELECT count(*) FROM (SELECT * FROM src_grants EXCEPT SELECT * FROM dst_grants) x),
           (SELECT count(*) FROM (SELECT * FROM dst_grants EXCEPT SELECT * FROM src_grants) x),
           (SELECT count(*) FROM (SELECT * FROM src_settings EXCEPT SELECT * FROM dst_settings) x),
           (SELECT count(*) FROM (SELECT * FROM dst_settings EXCEPT SELECT * FROM src_settings) x)
    WHERE (SELECT count(*) FROM db)=2;")"
  [[ "$metadata_counts" =~ ^[0-9]+[|][0-9]+[|][0-9]+[|][0-9]+$ ]] || { echo 'PR359_CBA_LOCAL_DATABASE_METADATA_COUNTS_UNCONFIRMED' >&2; exit 1; }
  IFS='|' read -r source_only_grants clone_only_grants source_only_settings clone_only_settings <<< "$metadata_counts"
  echo "PR359_CBA_LOCAL_DATABASE_METADATA_COUNTS source_only_grants=$source_only_grants clone_only_grants=$clone_only_grants source_only_settings=$source_only_settings clone_only_settings=$clone_only_settings; non-authorizing"
else
  # Retain the existing behavior for other workflows; no privilege changes.
  docker_local exec "$source" createdb -w -h /var/run/postgresql -U postgres "$clone"
  created=true
  docker_local exec "$source" pg_dump -w -h /var/run/postgresql -U postgres -d postgres -Fc |
    docker_local exec -i "$source" pg_restore -w -h /var/run/postgresql -U postgres -d "$clone" --exit-on-error
fi
sql() { docker_local exec -i "$source" psql -X -w -h /var/run/postgresql -U postgres -d "$clone" -v ON_ERROR_STOP=1 "$@"; }
# Snapshot the raw candidate before installing any draft contracts. The
# local template fingerprint above establishes source/clone metadata parity.
if [[ "$snapshot_requested" == true ]]; then
  test "$(git hash-object scripts/pr359-cba-candidate-catalog.sql)" = 4525aa4bfd5c5a8293dc4f76086ed1f677210053
  test ! -e "$RUNNER_TEMP/cba-raw-probe-catalog.json"
  sql -qAt < scripts/pr359-cba-candidate-catalog.sql > "$RUNNER_TEMP/cba-raw-probe-catalog.json"
  node -e 'const a=require("assert/strict"),fs=require("fs");const c=JSON.parse(fs.readFileSync(process.argv[1]));a.deepEqual(c.schemas,["powerhub_private","private","public"]);a.ok(c.objects.length>0);console.log("PR359_CBA_RAW_PROBE_CATALOG_CAPTURED objects="+c.objects.length)' "$RUNNER_TEMP/cba-raw-probe-catalog.json"
  sql -qAt < scripts/pr359-cba-raw-dependency-evidence.sql > "$RUNNER_TEMP/cba-raw-probe-dependencies.json"
  printf '%s\n' "$GITHUB_SHA" > "$RUNNER_TEMP/cba-raw-probe-revision.txt"
fi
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
# Run 48158413758: the November 4 allow-list omitted the lifecycle type
# already written by the October 7 lifecycle RPC. Reconcile only the disposable
# historical candidate, preserving every existing type and refusing catalog drift.
if [[ "$kind" == historical-candidate ]]; then
  {
    cat <<'SQL'
BEGIN;
DO $lifecycle_operation_type$
DECLARE actual text; expected text;
BEGIN
  SELECT pg_get_constraintdef(oid) INTO STRICT actual
  FROM pg_constraint
  WHERE conrelid='public.offline_sync_operations'::regclass
    AND conname='offline_sync_operations_operation_type_check'
    AND contype='c' AND convalidated AND conislocal AND coninhcount=0;
  CREATE TEMP TABLE cba_expected_offline_operation_types
    (LIKE public.offline_sync_operations) ON COMMIT DROP;
  ALTER TABLE pg_temp.cba_expected_offline_operation_types
    ADD CONSTRAINT cba_expected_operation_type CHECK (operation_type = ANY (ARRAY[
    'subscriber_create',
    'subscriber_update',
    'generator_create',
    'generator_update',
    'invoice_issue',
    'payment_create',
    'account_movement_create',
    'account_transfer_create',
    'expense_create',
    'employee_create',
    'site_create',
    'collector_session_open',
    'tariff_create',
    'company_account_create',
    'staff_create',
    'subscription_renew',
    'subscription_update',
    'subscription_quick_upgrade',
    'reading_update',
    'reading_delete',
    'subscriber_bulk_import',
    'security_deposit_receipt',
    'security_deposit_refund'
    ]::text[]));
  SELECT pg_get_constraintdef(oid) INTO STRICT expected
  FROM pg_constraint
  WHERE conrelid='pg_temp.cba_expected_offline_operation_types'::regclass
    AND conname='cba_expected_operation_type';
  IF actual IS DISTINCT FROM expected THEN
    RAISE EXCEPTION 'CB_A_OFFLINE_OPERATION_TYPE_SOURCE_DRIFT';
  END IF;
  ALTER TABLE public.offline_sync_operations
    DROP CONSTRAINT offline_sync_operations_operation_type_check;
  ALTER TABLE public.offline_sync_operations
    ADD CONSTRAINT offline_sync_operations_operation_type_check
    CHECK (operation_type = ANY (ARRAY[
    'subscriber_create',
    'subscriber_update',
    'generator_create',
    'generator_update',
    'invoice_issue',
    'payment_create',
    'account_movement_create',
    'account_transfer_create',
    'expense_create',
    'employee_create',
    'site_create',
    'collector_session_open',
    'tariff_create',
    'company_account_create',
    'staff_create',
    'subscription_renew',
    'subscription_update',
    'subscription_quick_upgrade',
    'reading_update',
    'reading_delete',
    'subscriber_bulk_import',
    'security_deposit_receipt',
    'security_deposit_refund',
    'subscriber_lifecycle'
    ]::text[]));
  RAISE NOTICE 'PR359_CBA_LIFECYCLE_OPERATION_TYPE_CANDIDATE_PASS; historical allow-list plus one existing writer type';
END $lifecycle_operation_type$;
COMMIT;
SQL
    cat docs/security/pr359-cb-a-runtime-integration-draft-20261207.sql
  } | sql
else
  sql < docs/security/pr359-cb-a-runtime-integration-draft-20261207.sql
fi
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
# The positive automation fixture is independent of the subscriber fixture.
# Run both in separate psql sessions; a failure must not hide the other result.
# Keep the existing behavior for other composition modes.
if [[ "$kind" == historical-candidate ]]; then
  # Retry only a read-only connection probe before business fixtures.
  # Never retry a mutating SQL file, change database settings or waive a failure.
  candidate_ready=false
  for attempt in {1..12}; do
    if readiness="$(sql -qAt -c "SELECT current_database()='pr359_runtime_integration_test' AND NOT pg_is_in_recovery();" </dev/null 2>&1)"; then
      if [[ "$readiness" == t ]]; then
        candidate_ready=true
        echo "PR359_CBA_LOCAL_READINESS_PASS attempts=$attempt"
        break
      fi
      echo 'PR359_CBA_LOCAL_READINESS_UNEXPECTED_RESULT' >&2
      exit 1
    fi
    if [[ "$readiness" != *'database system is in recovery mode'* && "$readiness" != *'database system is starting up'* ]]; then
      echo 'PR359_CBA_LOCAL_READINESS_UNEXPECTED_FAILURE' >&2
      exit 1
    fi
    echo "PR359_CBA_LOCAL_READINESS_RECOVERY_WAIT attempt=$attempt"
    if [[ "$attempt" != 12 ]]; then sleep 2; fi
  done
  [[ "$candidate_ready" == true ]] || { echo 'PR359_CBA_LOCAL_READINESS_RECOVERY_TIMEOUT' >&2; exit 1; }
  # Establish the clean-start boundary before any business fixtures.
  if sql -v cba_expected_correction_tables=0 < supabase/tests/pr359_cba_clean_start_boundary.sql; then
    echo 'PR359_CBA_CLEAN_START_GROUP_PASS'
  else
    echo 'PR359_CBA_CLEAN_START_GROUP_FAIL' >&2
    exit 1
  fi
  runtime_failed=0
  # Install the previously isolated immutable-intent candidate only here.
  # Exact source anchors and unchanged writer ACL/owner are mandatory.
  # Failure is reported separately; independent A2/race tests still run.
  if sql < supabase/tests/fixtures/pr359_cba_composed_intent_candidate_20261209.sql; then
    writer_acl_intent="$(sql -qAt < supabase/tests/pr359_cba_composed_writer_acl.sql)" || exit 1
    [[ "$writer_acl_intent" == "$writer_acl_before" ]] || { echo PR359_CBA_INTENT_WRITER_OWNER_OR_ACL_DRIFT >&2; exit 1; }
    echo PR359_CBA_COMPOSED_INTENT_CANDIDATE_INSTALL_PASS
  else
    echo PR359_CBA_COMPOSED_INTENT_CANDIDATE_INSTALL_FAIL >&2
    runtime_failed=1
  fi
  # Recover the exact archived owner main-site attachment in the disposable
  # candidate; fail closed on definition or behavior drift.
  if sql < supabase/tests/fixtures/pr359_cba_owner_main_site_attachment_candidate_20261210.sql; then
    echo PR359_CBA_OWNER_MAIN_SITE_ATTACHMENT_GROUP_PASS
  else
    echo PR359_CBA_OWNER_MAIN_SITE_ATTACHMENT_GROUP_FAIL >&2
    runtime_failed=1
  fi
  # A3: deterministic field-reader settings traversal on the same candidate.
  if sql < supabase/tests/fixtures/pr359_cba_field_reader_order_candidate_20261210.sql; then
    echo PR359_CBA_FIELD_RECONCILIATION_ORDER_GROUP_PASS
  else
    echo PR359_CBA_FIELD_RECONCILIATION_ORDER_GROUP_FAIL >&2
    runtime_failed=1
  fi
  # Separate the locked-settlement trigger from single-bigint application keys.
  if sql < supabase/tests/fixtures/pr359_cba_settlement_guard_lock_candidate_20261218.sql; then
    echo 'PR359_CBA_SETTLEMENT_GUARD_NAMESPACE_GROUP_PASS'
  else
    echo 'PR359_CBA_SETTLEMENT_GUARD_NAMESPACE_GROUP_FAIL' >&2
    runtime_failed=1
  fi
  if sql < supabase/tests/fixtures/pr359_cba_collector_lock_candidate_20261218.sql; then
    echo 'PR359_CBA_COLLECTOR_LOCK_GROUP_PASS'
  else
    echo 'PR359_CBA_COLLECTOR_LOCK_GROUP_FAIL' >&2
    runtime_failed=1
  fi
  # Promote the independently proved inventory ranks into the clean package.
  # They must be present before the independent restore exercises real writers.
  if sql < supabase/tests/fixtures/pr359_cba_inventory_rank_candidate_20261220.sql; then
    echo 'PR359_CBA_INVENTORY_RANK_GROUP_PASS'
  else
    echo 'PR359_CBA_INVENTORY_RANK_GROUP_FAIL' >&2
    runtime_failed=1
  fi
  if sql < supabase/tests/fixtures/pr359_cba_reading_cycle_lock_candidate_20261220.sql; then
    echo 'PR359_CBA_READING_CYCLE_LOCK_GROUP_PASS'
  else
    echo 'PR359_CBA_READING_CYCLE_LOCK_GROUP_FAIL' >&2
    runtime_failed=1
  fi
  if sql < supabase/tests/fixtures/pr359_cba_exceptional_payment_candidate_20261220.sql; then
    echo 'PR359_CBA_EXCEPTIONAL_EDIT_GROUP_PASS'
  else
    echo 'PR359_CBA_EXCEPTIONAL_EDIT_GROUP_FAIL' >&2
    runtime_failed=1
  fi
  # Protect field-reading replay intent before extracting the clean schema.
  if sql < supabase/tests/fixtures/pr359_cba_mobile_reading_intent_candidate_20261216.sql; then
    echo 'PR359_CBA_MOBILE_READING_INTENT_GROUP_PASS'
  else
    echo 'PR359_CBA_MOBILE_READING_INTENT_GROUP_FAIL' >&2
    runtime_failed=1
  fi
  # Make unmapped refundable-deposit liability explicit in financial reconciliation.
  if sql < supabase/tests/fixtures/pr359_cba_deposit_reconciliation_candidate_20261210.sql; then
    echo PR359_CBA_DEPOSIT_REPORT_GATE_GROUP_PASS
  else
    echo PR359_CBA_DEPOSIT_REPORT_GATE_GROUP_FAIL >&2
    runtime_failed=1
  fi
  # Install receipt-only GL mapping; reconciliation gate remains non-authorizing.
  if sql < supabase/tests/fixtures/pr359_cba_deposit_posting_candidate_20261210.sql; then
    echo PR359_CBA_DEPOSIT_RECEIPT_POSTING_GROUP_PASS
  else
    echo PR359_CBA_DEPOSIT_RECEIPT_POSTING_GROUP_FAIL >&2
    runtime_failed=1
  fi
  # Retire the legacy automation RPC entrypoints on the clean candidate.
  # A live worker drain and direct writer closure are still separate gates.
  if sql < supabase/tests/fixtures/pr359_cba_legacy_automation_cutover_candidate_20261213.sql; then
    echo 'PR359_CBA_LEGACY_AUTOMATION_RPC_FENCE_GROUP_PASS'
  else
    echo 'PR359_CBA_LEGACY_AUTOMATION_RPC_FENCE_GROUP_FAIL' >&2
    runtime_failed=1
  fi
  # A2: the shared dispatch claim must reject stale/invalid receipt sources.
  if sql < supabase/tests/fixtures/pr359_cba_sms_receipt_claim_candidate_20261216.sql; then
    echo 'PR359_CBA_SMS_RECEIPT_CLAIM_GROUP_PASS'
  else
    echo 'PR359_CBA_SMS_RECEIPT_CLAIM_GROUP_FAIL' >&2
    runtime_failed=1
  fi
  # Restore source-observed restrictive application ACL before extraction.
  if sql < supabase/tests/fixtures/pr359_cba_historical_acl_hardening_candidate_20261217.sql &&
     sql < supabase/tests/pr359_cba_historical_acl_boundary.sql; then
    echo PR359_CBA_HISTORICAL_RESTRICTIVE_ACL_GROUP_PASS
  else
    echo PR359_CBA_HISTORICAL_RESTRICTIVE_ACL_GROUP_FAIL >&2
    runtime_failed=1
  fi
  # Capture only the application schema after candidate installation and
  # before any business fixture. Managed schemas, data and globals are excluded.
  if [[ "$snapshot_requested" == true && "$runtime_failed" == 0 ]]; then
    snapshot_stage="$(mktemp -d "$RUNNER_TEMP/cba-schema-stage.XXXXXX")"
    node scripts/pr359-cba-source-package.mjs "$snapshot_stage/source-inventory.json"
    if docker_local exec "$source" pg_dump -w -h /var/run/postgresql -U postgres -d "$clone" \
        --schema-only --schema=public --format=plain --no-comments --no-security-labels \
        > "$snapshot_stage/public-schema.sql" && [[ -s "$snapshot_stage/public-schema.sql" ]] &&
       docker_local exec "$source" pg_dump -w -h /var/run/postgresql -U postgres -d "$clone" \
         --schema-only --schema=public --schema=private --schema=powerhub_private --strict-names --format=plain --no-comments --no-security-labels \
         > "$snapshot_stage/application-schema.sql" && [[ -s "$snapshot_stage/application-schema.sql" ]] &&
       sql -qAt < scripts/pr359-cba-candidate-catalog.sql > "$snapshot_stage/candidate-catalog.json" &&
       node scripts/pr359-cba-candidate-catalog.mjs "$snapshot_stage/candidate-catalog.json" "$snapshot_stage/candidate-identity-comparison.json" &&
       { printf 'BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\n'; cat scripts/pr359-cba-reference-seed-payload.sql; printf 'ROLLBACK;\n'; } |
         sql -qAt > "$snapshot_stage/reference-seed-candidate.json" &&
       node -e 'const fs=require("fs");const p=process.argv[1];const raw=fs.readFileSync(p,"utf8");
         if(Buffer.byteLength(raw)>100000)throw Error("reference seed size boundary");
         const x=JSON.parse(raw);if(x.format!=="powerhub-cba-reference-seed-v1"||x.catalog?.setting_key!=="subscription_package_catalog"||x.catalog?.is_enabled!==true||
          !Array.isArray(x.catalog?.value?.packages)||!x.catalog.value.packages.length||!Array.isArray(x.features)||!x.features.length||
          !Array.isArray(x.policies)||!x.policies.length)throw Error("incomplete reference seed");
         for(const k of ["supportCategories","supportSla","supportSettings","supportTags","supportQuickReplies","smsPlans","supportCapability","globalSettings"]){
          if(!Array.isArray(x[k])||!x[k].length)throw Error("missing reference section "+k);
         }
         if(x.aiDefaults?.enabled!==false||x.aiDefaults.model!=="gemini-2.5-flash"||
           x.globalSettings.length!==2||x.globalSettings[0].setting_key!=="payment_documentation"||
           x.globalSettings[1].setting_key!=="public_plan_visibility"||x.supportCapability.length!==1||
           x.supportCapability[0].platform_role!=="platform_support"||
           x.supportCapability[0].capability!=="manageSupportChat"||
           x.supportCapability[0].is_allowed!==true)throw Error("private bootstrap source drift");
         console.log("PR359_CBA_REFERENCE_SEED_CAPTURE_PASS features="+x.features.length+" policies="+x.policies.length+"; disposable migration data only");
       ' "$snapshot_stage/reference-seed-candidate.json"; then
      printf '%s\n' "commit=$(git rev-parse HEAD)" 'scope=public and selected application namespace candidates; no table data or cluster globals' \
         'application_schema_candidates=public,private,powerhub_private; ownership not approved' \
        'ownership and ACL statements retained; managed dependencies not included' \
        'reference_seed=separate allowlisted local migration data; not accepted or installed' \
        'release_authorized=false' 'historical_replay_accepted=false' > "$snapshot_stage/manifest.txt"
      (cd "$snapshot_stage" && sha256sum public-schema.sql application-schema.sql candidate-catalog.json candidate-identity-comparison.json manifest.txt source-inventory.json reference-seed-candidate.json > SHA256SUMS)
      echo 'PR359_CBA_PUBLIC_SCHEMA_SNAPSHOT_CAPTURED; candidate only'
    else
      echo 'PR359_CBA_PUBLIC_SCHEMA_SNAPSHOT_FAIL' >&2
      runtime_failed=1
    fi
  fi
  if sql < supabase/tests/pr359_cba_composed_runtime_role.sql; then
    echo 'PR359_CBA_RUNTIME_ROLE_GROUP_PASS'
  else
    echo 'PR359_CBA_RUNTIME_ROLE_GROUP_FAIL' >&2
    runtime_failed=1
  fi
  # Install the exact historical knowledge payload after the positive A2 fixture
  # has provisioned its disposable author. Both groups share the outer rollback.
  if {
    sed '$d' supabase/tests/pr359_cba_composed_a2_positive_run.sql
    cat docs/security/pr359-cb-a-knowledge-seed-candidate-20261209.sql supabase/tests/fixtures/pr359_cba_knowledge_author_gate_local.sql
    cat supabase/tests/fixtures/pr359_cba_knowledge_seed_candidate_20261209.sql
    printf '\nROLLBACK;\n'
  } | sql; then
    echo 'PR359_CBA_A2_POSITIVE_RUN_GROUP_PASS'
  else
    echo 'PR359_CBA_A2_POSITIVE_RUN_GROUP_FAIL' >&2
    runtime_failed=1
  fi
  # The preceding positive and runtime-role fixtures must roll back every
  # business/queue row. Check this before the intentionally committed races.
  if sql -v cba_expected_correction_tables=5 < supabase/tests/pr359_cba_clean_start_boundary.sql; then
    echo 'PR359_CBA_POST_TRANSACTION_CLEAN_BOUNDARY_PASS'
  else
    echo 'PR359_CBA_POST_TRANSACTION_CLEAN_BOUNDARY_FAIL' >&2
    runtime_failed=1
  fi
  # Independent real-payment visibility test. Its committed fixture is
  # confined to this clone, which cleanup drops on success or failure.
  source scripts/pr359-cba-observed-transaction.sh
  source scripts/pr359-cba-composed-payment-visibility.sh
  if cba_payment_visibility; then
    echo 'PR359_CBA_A2_PAYMENT_VISIBILITY_GROUP_PASS'
  else
    echo 'PR359_CBA_A2_PAYMENT_VISIBILITY_GROUP_FAIL' >&2
    runtime_failed=1
  fi
  # Two real correction approvals, including rollback/retry. Keep independent
  # of payment and quota groups so no failure masks the other evidence.
  source scripts/pr359-cba-composed-correction-race.sh
  if cba_correction_race; then
    echo 'PR359_CBA_CORRECTION_RACE_GROUP_PASS'
  else
    echo 'PR359_CBA_CORRECTION_RACE_GROUP_FAIL' >&2
    runtime_failed=1
  fi
  source scripts/pr359-cba-composed-quota-race.sh
  if cba_quota_race && cba_quota_race_reverse; then
    echo 'PR359_CBA_A1_QUOTA_RACE_GROUP_PASS'
  else
    echo 'PR359_CBA_A1_QUOTA_RACE_GROUP_FAIL' >&2
    runtime_failed=1
  fi
  # Run each mixed writer pair independently; do not short-circuit on a failure.
  for quota_case in offline_deposit deposit_offline restore_bulk bulk_restore; do
    if "cba_quota_race_$quota_case"; then
      echo "PR359_CBA_A1_MIXED_QUOTA_CASE_PASS $quota_case"
    else
      echo "PR359_CBA_A1_MIXED_QUOTA_CASE_FAIL $quota_case" >&2
      runtime_failed=1
    fi
  done
  # Bounded concurrency: four independent tenant pairs, eight writer sessions.
  matrix_passed=0
  matrix_pids=()
  matrix_names=()
  matrix_reap_batch() {
    local index
    for index in "${!matrix_pids[@]}"; do
      if wait "${matrix_pids[index]}"; then
        matrix_passed=$((matrix_passed+1))
      else
        echo "PR359_CBA_COMPOSED_A1_MATRIX_DIRECTION_FAIL ${matrix_names[index]}" >&2
        runtime_failed=1
      fi
    done
    matrix_pids=()
    matrix_names=()
  }
  for matrix_case in plain-offline plain-deposit plain-restore plain-bulk opening-offline opening-deposit opening-restore opening-bulk offline-plain offline-opening offline-restore offline-bulk deposit-plain deposit-opening deposit-restore deposit-bulk restore-plain restore-opening restore-offline restore-deposit bulk-plain bulk-opening bulk-offline bulk-deposit; do
    cba_quota_race_matrix_case "${matrix_case%%-*}" "${matrix_case#*-}" &
    matrix_pids+=("$!")
    matrix_names+=("$matrix_case")
    if [[ "${#matrix_pids[@]}" == 4 ]]; then matrix_reap_batch; fi
  done
  matrix_reap_batch
  if [[ "$matrix_passed" == 24 ]]; then
    echo 'PR359_CBA_COMPOSED_A1_SUPPLEMENTAL_MATRIX_PASS count=24'
  else
    echo "PR359_CBA_COMPOSED_A1_SUPPLEMENTAL_MATRIX_FAIL count=$matrix_passed" >&2
    runtime_failed=1
  fi
  # Independent final stored-state reconciliation after every quota writer commits.
  if sql < supabase/tests/pr359_cba_composed_quota_matrix_reconciliation.sql; then
    echo 'PR359_CBA_A1_A2_MATRIX_RECONCILIATION_GROUP_PASS'
  else
    echo 'PR359_CBA_A1_A2_MATRIX_RECONCILIATION_GROUP_FAIL' >&2
    runtime_failed=1
  fi
  if sql < supabase/tests/pr359_cba_composed_late_payment_fixture.sql && sql < supabase/tests/pr359_cba_composed_late_payment.sql; then
    echo 'PR359_CBA_A2_LATE_PAYMENT_DISCOVERY_GROUP_PASS'
  else
    echo 'PR359_CBA_A2_LATE_PAYMENT_DISCOVERY_GROUP_FAIL' >&2
    runtime_failed=1
  fi
  source scripts/pr359-cba-composed-queue-race.sh
  if cba_queue_race; then
    echo 'PR359_CBA_A2_CONCURRENT_QUEUE_GROUP_PASS'
  else
    echo 'PR359_CBA_A2_CONCURRENT_QUEUE_GROUP_FAIL' >&2
    runtime_failed=1
  fi
  [[ "$runtime_failed" == 0 ]] || exit 1
else
  sql < supabase/tests/pr359_cba_composed_runtime_role.sql
fi
# Do not publish an incomplete or failed snapshot. Cleanup the clone first;
# preserve the staged files only after every runtime group has passed.
if [[ "$snapshot_requested" == true ]]; then
  [[ -n "$snapshot_stage" && -s "$snapshot_stage/SHA256SUMS" ]] || exit 1
  restore_source_connections
  docker_local exec "$source" dropdb -w -h /var/run/postgresql -U postgres "$clone"
  created=false
  mv -T -- "$snapshot_stage" "$CBA_SCHEMA_SNAPSHOT"
  snapshot_stage=''
  echo 'PR359_CBA_PUBLIC_SCHEMA_SNAPSHOT_READY; not a restore artifact'
else
  cleanup
  created=false
fi
trap - EXIT
echo 'PR359_CBA_LOCAL_COMPOSITION_ONLY; FULL_SCHEMA_ACCEPTANCE=FALSE; CB_A_FINAL_APPROVED=FALSE'
