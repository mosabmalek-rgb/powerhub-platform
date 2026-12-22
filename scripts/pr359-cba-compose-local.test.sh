#!/usr/bin/env bash
# Mock Docker protocol only: no real database, no hosted access.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export CBA_TEST_LOG="$work/log"
export CBA_TEST_STATE="$work/state"
export GITHUB_ACTIONS=true GITHUB_REF=refs/heads/test/cba-runtime-integration-20261207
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
  pg_dump)
    if [[ "$*" == *'--schema-only --schema=public'* ]]; then
      [[ "$CASE" != snapshot_failure ]] || exit 1
      printf '%s\n' 'CREATE TABLE public.fixture_only (id bigint);'
    else
      printf mock; [[ "$CASE" != dump_failure ]]
    fi;;
  pg_restore) cat >/dev/null; [[ "$CASE" != restore_failure ]];;
  dropdb) ;;
  psql)
    input=$(cat)
    if [[ "$*" == *'-U supabase_admin -d template1'* ]]; then
      [[ "$*" == *'-c '* ]] || exit 98
      query="${*: -1}"
      case "$query" in
        "SELECT current_user="*)
          echo preflight >> "$CBA_TEST_STATE"
          if [[ "$CASE" == template_preflight ]]; then echo f; else echo t; fi;;
        'ALTER DATABASE postgres ALLOW_CONNECTIONS false;')
          echo fence >> "$CBA_TEST_STATE";;
        'ALTER DATABASE postgres ALLOW_CONNECTIONS true;')
          echo unfence >> "$CBA_TEST_STATE";;
        'SELECT coalesce(bool_and(pg_terminate_backend(pid,5000)),true) FROM pg_stat_activity WHERE datname='\''postgres'\'' AND backend_type='\''client backend'\'';')
          echo drain >> "$CBA_TEST_STATE"
          if [[ "$CASE" == template_sql_error ]]; then exit 1; fi
          if [[ "$CASE" == template_drain || "$CASE" == template_exit_race ]]; then echo f; else echo t; fi;;
        'SELECT count(*) FROM pg_stat_activity WHERE datname='\''postgres'\'';')
          if [[ "$CASE" == template_census_error ]]; then exit 1; fi
          if [[ "$CASE" == template_worker_departure ]] && ! grep -qx census-pending "$CBA_TEST_STATE"; then
            echo census-pending >> "$CBA_TEST_STATE"; echo 1
          elif [[ "$CASE" == template_sessions || "$CASE" == template_drain ]]; then echo 1
          else echo 0; fi;;
        'SELECT backend_type || '\''='\'' || count(*) FROM pg_stat_activity'*) echo 'pg_cron launcher=1';;
        'CREATE DATABASE pr359_runtime_integration_test WITH TEMPLATE postgres OWNER postgres;')
          echo create >> "$CBA_TEST_STATE"
          [[ "$CASE" != template_create ]];;
        'SELECT EXISTS(SELECT 1 FROM pg_database WHERE datname='*)
          echo t;;
        '/* CBA_DATABASE_METADATA_COMPARE */'*)
          if [[ "$CASE" == template_metadata_invalid ]]; then echo unknown
          elif [[ "$CASE" == template_metadata_difference ]]; then echo 't|f|t|f'
          else echo 't|t|t|t'; fi;;
        '/* CBA_DATABASE_METADATA_COUNTS */'*)
          if [[ "$CASE" == template_metadata_counts_invalid ]]; then echo unknown
          elif [[ "$CASE" == template_metadata_difference ]]; then echo '2|0|3|0'
          else echo '0|0|0|0'; fi;;
        *) exit 98;;
      esac
    elif [[ "$input" == *'Explicit reference-data projection, never a general data dump.'* ]]; then
      [[ "$CASE" != reference_seed_failure ]] || exit 1
      printf '%s\n' '{"format":"powerhub-cba-reference-seed-v1","catalog":{"setting_key":"subscription_package_catalog","is_enabled":true,"value":{"packages":[{"code":"fixture"}]},"message":"Synthetic mock"},"features":[{"feature_key":"subscriber_management"}],"policies":[{"package_code":"fixture","feature_key":"subscriber_management"}],"supportCategories":[{"code":"fixture"}],"supportSla":[{"priority":"normal"}],"supportSettings":[{"id":true}],"supportTags":[{"code":"fixture"}],"supportQuickReplies":[{"shortcut":"fixture"}],"smsPlans":[{"code":"fixture"}],"supportCapability":[{"platform_role":"platform_support","capability":"manageSupportChat","is_allowed":true}],"aiDefaults":{"id":true,"enabled":false,"model":"gemini-2.5-flash","min_retrieval_score":0.05,"max_articles":5,"max_history_messages":12,"handoff_on_unknown":true},"globalSettings":[{"setting_key":"payment_documentation","is_enabled":true,"value":{"feature":"payment_documentation","defaultPolicy":"addon"}},{"setting_key":"public_plan_visibility","is_enabled":true,"value":{"showPlans":true}}]}'
    elif [[ "$input" == *'Candidate-only catalog identities.'* ]]; then
      if [[ "$CASE" == catalog_failure ]]; then
        printf '%s\n' '{"schemas":["public"],"objects":[]}'
      else
        printf '%s\n' '{"schemas":["powerhub_private","private","public"],"objects":[{"schema":"public","name":"fixture_only","id":"public.fixture_only#r","kind":"relation","owner":"postgres","extension_name":"","acl_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","relkind":"r","rls":true,"force_rls":false,"catalog_structure_not_full_ddl":true,"catalog_structure_sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","directApplicationDependencies":{"count":0,"sha256":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"}}],"archivedAlgorithmRootDependencies":[{"kind":"relation","identity":"public.fixture_only#r","incoming_edges":0,"outgoing_edges":0,"managed_incoming":0,"managed_outgoing":0,"unidentified_incoming":0,"unidentified_outgoing":0,"incoming_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","outgoing_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}],"managedRootDependencyEdges":[]}'
      fi
    elif [[ "$input" == *'WITH objects AS ('* ]]; then
      if [[ "$*" == *'-d postgres '* ]]; then
        echo source_digest >> "$CBA_TEST_STATE"
        printf '%032d\n' 1
      else
        echo clone_digest >> "$CBA_TEST_STATE"
        if [[ "$CASE" == template_drift ]]; then printf '%032d\n' 2; else printf '%032d\n' 1; fi
      fi
    elif [[ "$*" == *'-At -F |'* ]]; then
      for label in plain offline opening deposit lifecycle bulk; do
        [[ "$CASE" != missing || "$label" != lifecycle ]] || continue
        anchor=t; delegate=''
        [[ "$label" != deposit ]] || delegate=t
        if [[ "$CASE" == delegate && "$label" == deposit ]]; then delegate=f; fi
        if [[ "$CASE" == anchor && "$label" == opening ]]; then anchor=f; fi
        printf '%s|signature|t|%s|%s\n' "$label" "$anchor" "$delegate"
      done
    elif [[ "$*" == *'CBA_ORDERING_OBSERVE:'* ]]; then
      case "$*" in
        *CBA_ORDERING_OBSERVE:initial*) echo '0|0|0|0|0|0';;
        *CBA_ORDERING_OBSERVE:while_blocked*) echo '0|0|0|0|0|0';;
        *CBA_ORDERING_OBSERVE:after_serial_commits*)
          if [[ "$CASE" == ordering_failure ]]; then echo '2|1|1|1|1|1'; else echo '2|1|1|1|2|1'; fi;;
        *) exit 98;;
      esac
    elif [[ "$*" == *'CBA_VISIBILITY_OBSERVE:'* ]]; then
      case "$*" in
        *CBA_VISIBILITY_OBSERVE:initial*|*CBA_VISIBILITY_OBSERVE:before_COMMIT*) echo '0|0|0|0';;
        *CBA_VISIBILITY_OBSERVE:after_COMMIT*) if [[ "$CASE" == visibility_failure ]]; then echo '0|0|0|0'; else echo '1|1|1|1'; fi;;
        *CBA_VISIBILITY_OBSERVE:before_ROLLBACK*|*CBA_VISIBILITY_OBSERVE:after_ROLLBACK*) echo '1|1|1|1';;
        *) exit 98;;
      esac
    elif [[ "$*" == *"application_name='cba_correction_first'"* ]]; then
      echo t
    elif [[ "$*" == *"SELECT count(*) FROM public.financial_deposit_receipt_corrections_cba WHERE operation_id="* ||
             "$*" == *"SELECT count(*) FROM public.financial_deposit_refund_recoveries_cba WHERE operation_id="* ||
             "$*" == *"SELECT count(*) FROM public.financial_deposit_application_executions_cba WHERE operation_id="* ]]; then
      echo 0
    elif [[ "$input" == *CB_A_CORRECTION_RACE_* || "$input" == *PR359_CBA_CORRECTION_RACE_FIXTURE_READY* ]]; then
      if [[ "$CASE" == correction_race_failure && "$input" == *CB_A_CORRECTION_RACE_FINAL_RECONCILIATION* ]]; then exit 1; fi
      :
    elif [[ "$*" == *CBA_QUEUE_RACE_READY* || "$*" == *CBA_QUEUE_RACE_BLOCKED* ]]; then
      echo t
    elif [[ "$*" == *CBA_QUEUE_RACE_OBSERVE:* ]]; then
      if [[ "$*" == *CBA_QUEUE_RACE_OBSERVE:after_commit* ]]; then
        if [[ "$CASE" == queue_race_failure ]]; then echo 2; else echo 1; fi
      else echo 0; fi
    elif [[ "$input" == *CB_A_QUEUE_RACE_* || "$input" == *PR359_CBA_QUEUE_RACE_FIXTURE_READY* ]]; then
      if [[ "$CASE" == claim_race_failure && "$input" == *CB_A_QUEUE_RACE_CLAIM_FINAL_STATE* ]]; then exit 1; fi
      :
    elif [[ "$*" == *CBA_QUOTA_RACE_BLOCKED* ]]; then
      if [[ "$*" == *cba_matrix_* ]]; then
        [[ "$*" =~ a.application_name=\'cba_matrix_([a-z]+_[a-z]+)_second\' ]] || exit 98
        pair="${BASH_REMATCH[1]}"
        [[ "$*" == *"b.application_name='cba_matrix_${pair}_first'"* ]] || exit 98
      fi
      echo t
    elif [[ "$*" == *CBA_QUOTA_MATRIX_READY* ]]; then
      [[ "$*" == *"state='idle in transaction' AND wait_event='ClientRead'"* ]] || exit 98
      [[ "$*" =~ application_name=\'cba_matrix_[a-z]+_[a-z]+_first\' ]] || exit 98
      echo t
    elif [[ "$*" == *"application_name='cba_quota_race_first'"* ]]; then
      [[ "$*" == *"state='idle in transaction' AND wait_event='ClientRead'"* ]] || exit 98
      echo t
    elif [[ "$input" == *CB_A_QUOTA_RACE_* || "$input" == *PR359_CBA_QUOTA_RACE_FIXTURE_READY* || "$input" == *CB_A_LATE_REDISCOVERY_MISMATCH* || "$input" == *PR359_CBA_LATE_PAYMENT_FIXTURE_READY* ]]; then
      if [[ "$CASE" == late_payment_failure && "$input" == *CB_A_LATE_REDISCOVERY_MISMATCH* ]]; then exit 1; fi
      if [[ "$CASE" == matrix_case_failure && "$input" == *CB_A_QUOTA_RACE_MATRIX_FINAL_STATE_MISMATCH* && "$input" == *"opening-restore"* ]]; then exit 1; fi
      :
    elif [[ "$*" == *CBA_SITE_SETTLEMENT_BLOCKED* ]]; then
      echo t
    elif [[ "$*" == *"application_name='cba_visibility_writer'"* ]]; then
      echo t
    elif [[ "$input" == *CB_A_VIS_WRITER_EVENT_MISSING* ]]; then
      :
    elif [[ "$input" == *PR359_CBA_VISIBILITY_FIXTURE_READY* ]]; then
      echo PR359_CBA_VISIBILITY_FIXTURE_READY
    elif [[ "$*" == *"SELECT current_database()='pr359_runtime_integration_test' AND NOT pg_is_in_recovery();"* ]]; then
      if [[ "$CASE" == readiness_failure ]]; then echo 'unavailable' >&2; exit 1; fi
      if [[ "$CASE" == readiness_recovery ]] && ! grep -q '^readiness-recovery$' "$CBA_TEST_LOG"; then
        echo readiness-recovery >> "$CBA_TEST_LOG"
        echo 'FATAL:  the database system is in recovery mode' >&2
        exit 1
      fi
      echo t
    elif [[ "$*" == *'-qAt'* ]]; then
      if [[ "$CASE" == writer_acl_failure ]]; then exit 1; fi
      if [[ "$CASE" == writer_acl_drift && $(grep -c '^psql$' "$CBA_TEST_LOG") == 5 ]]; then
        printf '%032d\n' 2
      else
        printf '%032d\n' 1
      fi
    else
      [[ "$CASE" != install_failure ]] || exit 1
      if [[ "$CASE" == runtime_failure && "$input" == *PR359_CBA_COMPOSED_A2_SERVICE_ROLE_NEGATIVE_PATHS_PASS* ]]; then exit 1; fi
      if [[ "$CASE" == positive_run_failure && "$input" == *PR359_CBA_COMPOSED_A2_POSITIVE_RUN_LIFECYCLE_PASS* ]]; then exit 1; fi
      if [[ "$CASE" == clean_boundary_failure && "$input" == *CB_A_CLEAN_START_BUSINESS_OR_QUEUE_ROWS_PRESENT* ]]; then exit 1; fi
    fi;;
  *) exit 99;;
esac
MOCK
chmod +x "$work/docker"
export PATH="$work:$PATH"
bash -n scripts/pr359-cba-compose-local.sh
bash -n scripts/pr359-cba-composed-payment-visibility.sh
bash -n scripts/pr359-cba-composed-quota-race.sh
(
  source scripts/pr359-cba-observed-transaction.sh
  sql() { cat; }
  gate="$work/quota-gate"
  mkdir "$gate"
  cba_hold_until_observed "$gate" > "$gate/log" <<<'BEGIN;' &
  worker=$!
  for _ in $(seq 1 60); do
    if grep -qx 'BEGIN;' "$gate/log"; then break; fi
    sleep .05
  done
  grep -qx 'BEGIN;' "$gate/log"
  ! grep -Eq 'COMMIT|ROLLBACK' "$gate/log"
  : >"$gate/release"
  wait "$worker"
  [[ "$(cat "$gate/log")" == $'BEGIN;\nCOMMIT;' ]]
  cba_hold_until_observed "$gate" ROLLBACK > "$gate/log" <<<'BEGIN;'
  [[ "$(cat "$gate/log")" == $'BEGIN;\nROLLBACK;' ]]
  sql() { printf '%s\n' "$@" > "$gate/arguments"; cat; }
  cba_hold_until_observed "$gate" COMMIT -v 'version=fixture exact value' > "$gate/log" <<<'BEGIN;'
  [[ "$(cat "$gate/log")" == $'BEGIN;\nCOMMIT;' ]]
  [[ "$(cat "$gate/arguments")" == $'-qAt\n-v\nversion=fixture exact value' ]]
  : >"$gate/abort"
  if cba_hold_until_observed "$gate" > "$gate/log" 2> "$gate/error" <<<'BEGIN;'; then exit 1; fi
  [[ "$(cat "$gate/log")" == $'BEGIN;\nROLLBACK;' ]]
  grep -q PR359_CBA_TEST_RELEASE_NOT_OBSERVED "$gate/error"
)
bash -n scripts/pr359-cba-composed-queue-race.sh
bash -n scripts/pr359-cba-composed-correction-race.sh
run_case() {
  export CASE="$1"; local expected="$2"; shift 2
  : > "$CBA_TEST_LOG"
  : > "$CBA_TEST_STATE"
  if bash scripts/pr359-cba-compose-local.sh "$@" > "$work/out" 2>&1; then actual=pass; else actual=fail; fi
  [[ "$actual" == "$expected" ]] || { cat "$work/out"; exit 1; }
  if [[ "$expected" == pass ]]; then
    grep -q 'PR359_CBA_LOCAL_COMPOSITION_ONLY' "$work/out"
    grep -q 'PR359_CBA_COMPOSED_WRITER_OWNER_ACL_PARITY_PASS' "$work/out"
    if [[ "$CASE" != historical_candidate && "$CASE" != template_exit_race && "$CASE" != template_worker_departure && "$CASE" != template_metadata_difference && "$CASE" != readiness_recovery ]]; then [[ $(grep -c '^psql$' "$CBA_TEST_LOG") == 6 ]]; fi
  else
    ! grep -q 'PR359_CBA_LOCAL_COMPOSITION_ONLY' "$work/out"
  fi
  case "$CASE" in
    historical_candidate|template_exit_race|template_worker_departure|template_metadata_difference|readiness_recovery)
      grep -q PR359_CBA_POST_TRANSACTION_CLEAN_BOUNDARY_PASS "$work/out"
      grep -q PR359_CBA_OWNER_MAIN_SITE_ATTACHMENT_GROUP_PASS "$work/out"
      if [[ "$CASE" == readiness_recovery ]]; then grep -q 'PR359_CBA_LOCAL_READINESS_PASS attempts=2' "$work/out"; fi
      grep -q PR359_CBA_LOCAL_TEMPLATE_CATALOG_PARITY_PASS "$work/out"
      if [[ "$CASE" == template_metadata_difference ]]; then
        grep -q 'PR359_CBA_LOCAL_DATABASE_METADATA_OBSERVED owner=t acl=f properties=t role_settings=f' "$work/out"
        grep -q PR359_CBA_LOCAL_DATABASE_METADATA_DIFFERENCE "$work/out"
        grep -q 'PR359_CBA_LOCAL_DATABASE_METADATA_COUNTS source_only_grants=2 clone_only_grants=0 source_only_settings=3 clone_only_settings=0' "$work/out"
      else
        grep -q 'PR359_CBA_LOCAL_DATABASE_METADATA_OBSERVED owner=t acl=t properties=t role_settings=t' "$work/out"
        ! grep -q PR359_CBA_LOCAL_DATABASE_METADATA_DIFFERENCE "$work/out"
        grep -q 'PR359_CBA_LOCAL_DATABASE_METADATA_COUNTS source_only_grants=0 clone_only_grants=0 source_only_settings=0 clone_only_settings=0' "$work/out"
      fi
      if [[ "$CASE" == template_exit_race ]]; then grep -q PR359_CBA_LOCAL_TEMPLATE_SESSION_EXIT_RACE_RESOLVED "$work/out"; fi
      if [[ "$CASE" == template_worker_departure ]]; then
        [[ "$(paste -sd, "$CBA_TEST_STATE")" == preflight,source_digest,fence,drain,census-pending,create,unfence,clone_digest ]]
      else
        [[ "$(paste -sd, "$CBA_TEST_STATE")" == preflight,source_digest,fence,drain,create,unfence,clone_digest ]]
      fi
      ! grep -Eq '^(pg_dump|pg_restore|createdb)$' "$CBA_TEST_LOG"
      [[ $(grep -c '^dropdb$' "$CBA_TEST_LOG") == 1 ]];;
    template_preflight)
      [[ "$(cat "$CBA_TEST_STATE")" == preflight ]]
      ! grep -q '^dropdb$' "$CBA_TEST_LOG";;
    template_drain|template_sessions|template_create|template_sql_error|template_census_error)
      if [[ "$CASE" == template_drain || "$CASE" == template_sessions ]]; then
        grep -q PR359_CBA_LOCAL_TEMPLATE_SESSIONS_REMAIN "$work/out"
        grep -Fxq 'pg_cron launcher=1' "$work/out"
      elif [[ "$CASE" == template_census_error ]]; then
        grep -q PR359_CBA_LOCAL_TEMPLATE_SESSION_CENSUS_FAILED "$work/out"
      elif [[ "$CASE" == template_sql_error ]]; then
        grep -q PR359_CBA_LOCAL_TEMPLATE_SESSION_DRAIN_FAILED "$work/out"
      fi
      ! grep -q '^clone_digest$' "$CBA_TEST_STATE"
      [[ "$(tail -1 "$CBA_TEST_STATE")" == unfence ]]
      [[ $(grep -c '^unfence$' "$CBA_TEST_STATE") == 1 ]]
      ! grep -q '^dropdb$' "$CBA_TEST_LOG";;
    template_metadata_counts_invalid)
      grep -q PR359_CBA_LOCAL_DATABASE_METADATA_COUNTS_UNCONFIRMED "$work/out"
      [[ $(grep -c '^unfence$' "$CBA_TEST_STATE") == 1 ]]
      [[ $(grep -c '^dropdb$' "$CBA_TEST_LOG") == 1 ]];;
    template_metadata_invalid)
      grep -q PR359_CBA_LOCAL_DATABASE_METADATA_UNCONFIRMED "$work/out"
      [[ $(grep -c '^unfence$' "$CBA_TEST_STATE") == 1 ]]
      [[ $(grep -c '^dropdb$' "$CBA_TEST_LOG") == 1 ]];;
    template_drift)
      grep -q PR359_CBA_LOCAL_TEMPLATE_CATALOG_MISMATCH "$work/out"
      [[ $(grep -c '^unfence$' "$CBA_TEST_STATE") == 1 ]]
      [[ $(grep -c '^dropdb$' "$CBA_TEST_LOG") == 1 ]];;
    existing) ! grep -q '^dropdb$' "$CBA_TEST_LOG";;
    wrong_network|external|bad_mode) [[ ! -s "$CBA_TEST_LOG" ]];;
    missing|delegate|anchor) [[ $(grep -c '^psql$' "$CBA_TEST_LOG") == 1 ]]; grep -q '^dropdb$' "$CBA_TEST_LOG";;
    writer_acl_failure) [[ $(grep -c '^psql$' "$CBA_TEST_LOG") == 2 ]]; grep -q '^dropdb$' "$CBA_TEST_LOG";;
    writer_acl_drift) [[ $(grep -c '^psql$' "$CBA_TEST_LOG") == 5 ]]; grep -q '^dropdb$' "$CBA_TEST_LOG";;
    runtime_failure)
      if [[ "$1" == historical-candidate ]]; then
        grep -q PR359_CBA_RUNTIME_ROLE_GROUP_FAIL "$work/out"
        grep -q PR359_CBA_A2_POSITIVE_RUN_GROUP_PASS "$work/out"
      else
        [[ $(grep -c '^psql$' "$CBA_TEST_LOG") == 6 ]]
      fi
      grep -q '^dropdb$' "$CBA_TEST_LOG";;
    ordering_failure)
      grep -q PR359_CBA_RUNTIME_ROLE_GROUP_PASS "$work/out"
      grep -q PR359_CBA_A2_POSITIVE_RUN_GROUP_PASS "$work/out"
      grep -q PR359_CBA_PAYMENT_ORDERING_SERIAL_MISMATCH "$work/out"
      grep -q PR359_CBA_A2_PAYMENT_VISIBILITY_GROUP_FAIL "$work/out"
      [[ $(grep -c '^dropdb$' "$CBA_TEST_LOG") == 1 ]];;
    visibility_failure)
      grep -q PR359_CBA_RUNTIME_ROLE_GROUP_PASS "$work/out"
      grep -q PR359_CBA_A2_POSITIVE_RUN_GROUP_PASS "$work/out"
      grep -q PR359_CBA_A2_PAYMENT_VISIBILITY_GROUP_FAIL "$work/out"
      [[ $(grep -c '^dropdb$' "$CBA_TEST_LOG") == 1 ]];;
    correction_race_failure)
      grep -q PR359_CBA_CORRECTION_RACE_GROUP_FAIL "$work/out"
      grep -q PR359_CBA_A2_LATE_PAYMENT_DISCOVERY_GROUP_PASS "$work/out"
      grep -q PR359_CBA_A2_CONCURRENT_QUEUE_GROUP_PASS "$work/out";;
    queue_race_failure|claim_race_failure)
      grep -q PR359_CBA_A2_LATE_PAYMENT_DISCOVERY_GROUP_PASS "$work/out"
      grep -q PR359_CBA_A2_CONCURRENT_QUEUE_GROUP_FAIL "$work/out"
      [[ $(grep -c '^dropdb$' "$CBA_TEST_LOG") == 1 ]];;
    matrix_case_failure)
      grep -q 'PR359_CBA_COMPOSED_A1_MATRIX_DIRECTION_FAIL opening-restore' "$work/out"
      grep -q 'PR359_CBA_COMPOSED_A1_SUPPLEMENTAL_MATRIX_FAIL count=23' "$work/out"
      [[ $(grep -c '^PR359_CBA_COMPOSED_A1_MATRIX_DIRECTION_PASS ' "$work/out") == 23 ]]
      grep -q PR359_CBA_A2_LATE_PAYMENT_DISCOVERY_GROUP_PASS "$work/out"
      grep -q PR359_CBA_A2_CONCURRENT_QUEUE_GROUP_PASS "$work/out"
      [[ $(grep -c '^dropdb$' "$CBA_TEST_LOG") == 1 ]];;
    late_payment_failure)
      grep -q PR359_CBA_RUNTIME_ROLE_GROUP_PASS "$work/out"
      grep -q PR359_CBA_A2_POSITIVE_RUN_GROUP_PASS "$work/out"
      grep -q 'PR359_CBA_A1_MIXED_QUOTA_CASE_PASS bulk_restore' "$work/out"
      grep -q PR359_CBA_A2_LATE_PAYMENT_DISCOVERY_GROUP_FAIL "$work/out"
      [[ $(grep -c '^dropdb$' "$CBA_TEST_LOG") == 1 ]];;
    readiness_failure)
      grep -q PR359_CBA_LOCAL_READINESS_UNEXPECTED_FAILURE "$work/out"
      ! grep -q PR359_CBA_CLEAN_START_GROUP_PASS "$work/out"
      [[ $(grep -c '^dropdb$' "$CBA_TEST_LOG") == 1 ]];;
    clean_boundary_failure)
      grep -q PR359_CBA_CLEAN_START_GROUP_FAIL "$work/out"
      ! grep -q PR359_CBA_A2_POSITIVE_RUN_GROUP_PASS "$work/out"
      [[ $(grep -c '^dropdb$' "$CBA_TEST_LOG") == 1 ]];;
    positive_run_failure)
      grep -q PR359_CBA_RUNTIME_ROLE_GROUP_PASS "$work/out"
      grep -q PR359_CBA_A2_POSITIVE_RUN_GROUP_FAIL "$work/out"
      [[ $(grep -c '^dropdb$' "$CBA_TEST_LOG") == 1 ]];;
    *) [[ $(grep -c '^dropdb$' "$CBA_TEST_LOG") == 1 ]];;
  esac
  printf 'PASS mock case %s\n' "$CASE"
}
run_case historical pass historical supabase_db_pr359-cba-local-schema
run_case historical_candidate pass historical-candidate supabase_db_pr359-cba-local-schema
grep -q PR359_CBA_NONAUTHORITATIVE_HISTORICAL_CANDIDATE_DRAFT_INSTALL_PASS "$work/out"
! grep -q "^PR359_CBA_HISTORICAL_SCHEMA_DRAFT_INSTALL_PASS$" "$work/out"
grep -q PR359_CBA_RUNTIME_ROLE_GROUP_PASS "$work/out"
grep -q PR359_CBA_A2_POSITIVE_RUN_GROUP_PASS "$work/out"
grep -q PR359_CBA_A2_PAYMENT_VISIBILITY_GROUP_PASS "$work/out"
grep -q PR359_CBA_CORRECTION_RACE_GROUP_PASS "$work/out"
for family in RECEIPT RECOVERY APPLICATION; do
  for mode in COMMIT ROLLBACK; do
    grep -q "PR359_CBA_CORRECTION_RACE_${family}_${mode}_PASS" "$work/out"
  done
done
grep -q PR359_CBA_COMPOSED_A2_SITE_SETTLEMENT_SERIALIZATION_PASS "$work/out"
grep -q 'PR359_CBA_COMPOSED_A1_SUPPLEMENTAL_MATRIX_PASS count=24' "$work/out"
[[ $(grep -c '^PR359_CBA_COMPOSED_A1_MATRIX_DIRECTION_PASS ' "$work/out") == 24 ]]
run_case runtime_failure fail historical-candidate supabase_db_pr359-cba-local-schema
run_case readiness_recovery pass historical-candidate supabase_db_pr359-cba-local-schema
run_case readiness_failure fail historical-candidate supabase_db_pr359-cba-local-schema
run_case clean_boundary_failure fail historical-candidate supabase_db_pr359-cba-local-schema
run_case positive_run_failure fail historical-candidate supabase_db_pr359-cba-local-schema
run_case visibility_failure fail historical-candidate supabase_db_pr359-cba-local-schema
run_case ordering_failure fail historical-candidate supabase_db_pr359-cba-local-schema
run_case matrix_case_failure fail historical-candidate supabase_db_pr359-cba-local-schema
run_case late_payment_failure fail historical-candidate supabase_db_pr359-cba-local-schema
run_case correction_race_failure fail historical-candidate supabase_db_pr359-cba-local-schema
run_case queue_race_failure fail historical-candidate supabase_db_pr359-cba-local-schema
run_case claim_race_failure fail historical-candidate supabase_db_pr359-cba-local-schema
run_case template_exit_race pass historical-candidate supabase_db_pr359-cba-local-schema
run_case template_worker_departure pass historical-candidate supabase_db_pr359-cba-local-schema
run_case template_metadata_difference pass historical-candidate supabase_db_pr359-cba-local-schema
run_case template_metadata_invalid fail historical-candidate supabase_db_pr359-cba-local-schema
run_case template_metadata_counts_invalid fail historical-candidate supabase_db_pr359-cba-local-schema
for c in template_preflight template_drain template_sessions template_create template_drift template_sql_error template_census_error; do
  run_case "$c" fail historical-candidate supabase_db_pr359-cba-local-schema
done
run_case restored pass restored 000000000001
run_case wrong_network fail restored 000000000001
run_case external fail historical 'postgres://external.invalid/db'
run_case bad_mode fail invalid supabase_db_pr359-cba-local-schema
for c in existing dump_failure restore_failure missing delegate anchor install_failure writer_acl_failure writer_acl_drift runtime_failure; do
  run_case "$c" fail historical supabase_db_pr359-cba-local-schema
done
# Test snapshot publication separately from the unchanged protocol census.
export RUNNER_TEMP="$work" CBA_SCHEMA_SNAPSHOT="$work/cba-public-schema-candidate"
export CASE=historical_candidate
: > "$CBA_TEST_LOG"; : > "$CBA_TEST_STATE"
bash scripts/pr359-cba-compose-local.sh historical-candidate supabase_db_pr359-cba-local-schema > "$work/out" 2>&1
grep -q PR359_CBA_PUBLIC_SCHEMA_SNAPSHOT_READY "$work/out"
(cd "$CBA_SCHEMA_SNAPSHOT" && sha256sum -c SHA256SUMS)
grep -Fxq 'release_authorized=false' "$CBA_SCHEMA_SNAPSHOT/manifest.txt"
grep -q PR359_CBA_CANDIDATE_IDENTITY_COMPARISON_PASS "$work/out"
grep -q PR359_CBA_CANDIDATE_FINGERPRINT_COMPARISON_PASS "$work/out"
grep -q PR359_CBA_DELTA_SOURCE_REVIEW_PASS "$work/out"
grep -q PR359_CBA_OWNERSHIP_OBSERVATIONS_PASS "$work/out"
grep -q PR359_CBA_COMPARABLE_ROOT_ADJACENCY_PASS "$work/out"
grep -q PR359_CBA_MANAGED_DEPENDENCY_EDGE_COVERAGE_PASS "$work/out"
test -s "$CBA_SCHEMA_SNAPSHOT/application-schema.sql"
test -s "$CBA_SCHEMA_SNAPSHOT/reference-seed-candidate.json"
grep -q PR359_CBA_REFERENCE_SEED_CAPTURE_PASS "$work/out"
rm -f "$CBA_SCHEMA_SNAPSHOT/"{public-schema.sql,application-schema.sql,candidate-catalog.json,candidate-identity-comparison.json,manifest.txt,SHA256SUMS,source-inventory.json,reference-seed-candidate.json}
rmdir "$CBA_SCHEMA_SNAPSHOT"
for CASE in snapshot_failure catalog_failure reference_seed_failure positive_run_failure; do
  export CASE
  : > "$CBA_TEST_LOG"; : > "$CBA_TEST_STATE"
  if bash scripts/pr359-cba-compose-local.sh historical-candidate supabase_db_pr359-cba-local-schema > "$work/out" 2>&1; then cat "$work/out"; exit 1; fi
  [[ ! -e "$CBA_SCHEMA_SNAPSHOT" ]]
  ! grep -q PR359_CBA_PUBLIC_SCHEMA_SNAPSHOT_READY "$work/out"
  [[ $(grep -c '^dropdb$' "$CBA_TEST_LOG") == 1 ]]
done
unset CBA_SCHEMA_SNAPSHOT RUNNER_TEMP
echo PR359_CBA_COMPOSE_MOCK_PROTOCOL_PASS
