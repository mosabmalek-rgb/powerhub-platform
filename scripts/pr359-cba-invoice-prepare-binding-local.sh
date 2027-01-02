#!/usr/bin/env bash
# Runs only inside the already guarded independent restored runtime clone.
# No direct business-source inserts, provider/queue action or scheduler.
cba_invoice_prepare_binding() (
 set -euo pipefail
 [[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REF:-}" == refs/heads/test/cba-runtime-integration-20261207 ]]
 revision="$(git rev-parse HEAD)"
 [[ "$revision" =~ ^[a-f0-9]{40}$ && "$revision" == "${GITHUB_SHA:-}" ]]
 [[ "$(runtime_sql -qAt -c "SELECT current_database()='pr359_runtime_integration_test' AND current_user='postgres' AND session_user=current_user AND inet_server_addr() IS NULL AND NOT pg_is_in_recovery() AND current_setting('cron.launch_active_jobs',true)='off' AND current_setting('cron.database_name',true)='pr359_cba_cron_idle' AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle'")" == t ]]
 sql(){ runtime_sql "$@"; }
 source scripts/pr359-cba-observed-transaction.sh
 gate="$(mktemp -d "$work/invoice-prepare-gate.XXXXXX")"
 leader= follower= schema_created=0
 cleanup(){
  status=$?
  trap - EXIT
  touch "$gate/abort"
  [[ -z "$leader" ]] || wait "$leader" || true
  [[ -z "$follower" ]] || wait "$follower" || true
  # Test schema only in the independent disposable clone; exit trap in the
  # enclosing restore also drops the entire clone. Never target another DB.
  if [[ "$schema_created" == 1 && "$(runtime_sql -qAt -c "SELECT current_database()='pr359_runtime_integration_test' AND current_user='postgres' AND inet_server_addr() IS NULL AND NOT pg_is_in_recovery() AND to_regnamespace('cba_invoice_prepare_test') IS NOT NULL")" == t ]]; then
    runtime_sql -qAt -c 'DROP SCHEMA cba_invoice_prepare_test CASCADE;' >/dev/null 2>&1 || status=1
  fi
  rm -f "$gate/release" "$gate/abort" "$gate/lead.out" "$gate/follow.out"
  rmdir "$gate"
  exit "$status"
 }
 trap cleanup EXIT
 runtime_sql -qAt -v revision="$revision" < supabase/candidates/pr359_cba_invoice_prepare_binding_local_v1.sql
 schema_created=1
 # First exact actual zero source, separate committed synthetic positive page.
 runtime_sql -qAt -v revision="$revision" <<'SQL'
SET timezone='UTC';
SELECT cba_invoice_prepare_test.observe(0,'actual',:'revision')='OBSERVED' AS actual_ok \gset
\if :actual_ok
\else
SELECT 1/0;
\endif
SELECT cba_invoice_prepare_test.observe(1,'fixture',:'revision')='OBSERVED' AS fixture_ok \gset
\if :fixture_ok
\else
SELECT 1/0;
\endif
DO $verify$
DECLARE s cba_invoice_prepare_test.scope%ROWTYPE;
BEGIN
 SELECT * INTO STRICT s FROM cba_invoice_prepare_test.scope;
 IF NOT EXISTS(SELECT FROM cba_invoice_prepare_test.observations WHERE occurrence_at=s.anchor AND source_kind='actual'
    AND (observed,planned,tenant_audits,reserved,possible_backlog)=(0,0,0,3,false)
    AND page_sha=encode(sha256(convert_to('invoice-due-page-v1|','UTF8')),'hex'))
 OR NOT EXISTS(SELECT FROM cba_invoice_prepare_test.observations WHERE occurrence_at=s.anchor+interval '1 minute'
    AND source_kind='fixture' AND (observed,planned,tenant_audits,reserved,possible_backlog)=(5,3,2,31,false))
 THEN RAISE EXCEPTION 'CBA_INVOICE_PREPARE_INITIAL_OBSERVATIONS'; END IF;
END $verify$;
-- Reschedule only a plainly synthetic private fixture row, not application
-- notification_messages. Exact same occurrence has immutable preparation.
UPDATE cba_invoice_prepare_test.source_fixture SET scheduled_at=(SELECT anchor+interval '1 day' FROM cba_invoice_prepare_test.scope) WHERE id=2;
SELECT cba_invoice_prepare_test.observe(1,'fixture',:'revision')='EXACT_REPLAY' AS replay_ok \gset
\if :replay_ok
\else
SELECT 1/0;
\endif
SELECT cba_invoice_prepare_test.observe(2,'fixture',:'revision')='OBSERVED' AS next_ok \gset
\if :next_ok
\else
SELECT 1/0;
\endif
DO $verify$
DECLARE s cba_invoice_prepare_test.scope%ROWTYPE;
BEGIN
 SELECT * INTO STRICT s FROM cba_invoice_prepare_test.scope;
 IF NOT EXISTS(SELECT FROM cba_invoice_prepare_test.observations a
 JOIN cba_invoice_prepare_test.observations b ON b.occurrence_at=s.anchor+interval '2 minutes'
 WHERE a.occurrence_at=s.anchor+interval '1 minute'
 AND (a.observed,a.planned,a.tenant_audits,a.reserved)=(5,3,2,31)
 AND (b.observed,b.planned,b.tenant_audits,b.reserved)=(4,3,3,33)
 AND a.page_sha<>b.page_sha AND a.typed_sha<>b.typed_sha AND a.originating_xact<>b.originating_xact)
 THEN RAISE EXCEPTION 'CBA_INVOICE_PREPARE_RESCHEDULE_CUSTODY'; END IF;
END $verify$;
BEGIN;
SELECT cba_invoice_prepare_test.observe(4,'fixture',:'revision')='OBSERVED' AS rollback_ok \gset
\if :rollback_ok
\else
SELECT 1/0;
\endif
ROLLBACK;
DO $verify$
BEGIN
 IF EXISTS(SELECT FROM cba_invoice_prepare_test.observations o JOIN cba_invoice_prepare_test.scope s
  ON o.occurrence_at=s.anchor+interval '4 minutes') THEN RAISE EXCEPTION 'CBA_INVOICE_PREPARE_ROLLBACK_LEAK'; END IF;
END $verify$;
SELECT cba_invoice_prepare_test.observe(4,'fixture',:'revision')='OBSERVED' AS retry_ok \gset
\if :retry_ok
\else
SELECT 1/0;
\endif
SELECT cba_invoice_prepare_test.observe(2,'actual',:'revision')='RECONCILIATION_REQUIRED' AS conflict_ok \gset
\if :conflict_ok
\else
SELECT 1/0;
\endif
SELECT cba_invoice_prepare_test.observe(2,'actual',:'revision')='RECONCILIATION_REQUIRED' AS conflict_replay_ok \gset
\if :conflict_replay_ok
\else
SELECT 1/0;
\endif
SELECT cba_invoice_prepare_test.observe(2,'fixture',repeat('0',40))='RECONCILIATION_REQUIRED' AS revision_conflict_ok \gset
\if :revision_conflict_ok
\else
SELECT 1/0;
\endif
SELECT cba_invoice_prepare_test.observe(2,'fixture',:'revision')='RECONCILIATION_REQUIRED' AS disputed_ok \gset
\if :disputed_ok
\else
SELECT 1/0;
\endif
SQL
 # Real independent sessions. First holds its transaction until the observer
 # sees the second blocked by this exact advisory-lock holder. No timing-only
 # claims, arbitrary backend termination, raw IDs/digests in output.
 printf "BEGIN; SET LOCAL timezone='UTC'; SET LOCAL application_name='cba_invoice_prepare_leader'; SELECT cba_invoice_prepare_test.observe(3,'fixture','%s');\n" "$revision" |
   cba_hold_until_observed "$gate" COMMIT > "$gate/lead.out" &
 leader=$!
 deadline=$((SECONDS+15))
 while [[ "$(runtime_sql -qAt -c "SELECT count(*)=1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_invoice_prepare_leader' AND state='idle in transaction'")" != t ]]; do
   (( SECONDS < deadline )) || { echo 'CBA_INVOICE_PREPARE_LEADER_NOT_READY' >&2; exit 1; }
   sleep .1
 done
 runtime_sql -qAt -c "BEGIN; SET LOCAL timezone='UTC'; SET LOCAL application_name='cba_invoice_prepare_follower'; SELECT cba_invoice_prepare_test.observe(3,'fixture','$revision'); COMMIT;" > "$gate/follow.out" &
 follower=$!
 deadline=$((SECONDS+15))
 while [[ "$(runtime_sql -qAt -c "SELECT EXISTS(SELECT FROM pg_stat_activity f JOIN pg_stat_activity l ON l.pid=ANY(pg_blocking_pids(f.pid)) WHERE f.datname=current_database() AND l.datname=current_database() AND f.application_name='cba_invoice_prepare_follower' AND l.application_name='cba_invoice_prepare_leader' AND f.wait_event_type='Lock' AND f.wait_event='advisory')")" != t ]]; do
   (( SECONDS < deadline )) || { echo 'CBA_INVOICE_PREPARE_OVERLAP_NOT_OBSERVED' >&2; exit 1; }
   sleep .1
 done
 touch "$gate/release"
 wait "$leader"; leader=
 wait "$follower"; follower=
 grep -Fxq OBSERVED "$gate/lead.out"
 grep -Fxq EXACT_REPLAY "$gate/follow.out"
 runtime_sql -qAt <<'SQL'
SET timezone='UTC';
DO $verify$
DECLARE s cba_invoice_prepare_test.scope%ROWTYPE;
BEGIN
 SELECT * INTO STRICT s FROM cba_invoice_prepare_test.scope;
 IF (SELECT count(*) FROM cba_invoice_prepare_test.observations)<>5
 OR (SELECT count(*) FROM cba_invoice_prepare_test.conflicts)<>2
 OR NOT EXISTS(SELECT FROM cba_invoice_prepare_test.observations WHERE occurrence_at=s.anchor+interval '3 minutes'
     AND source_kind='fixture' AND (observed,planned,tenant_audits,reserved)=(4,3,3,33))
 OR (SELECT count(DISTINCT originating_xact) FROM cba_invoice_prepare_test.observations)<>5
 OR cba_invoice_prepare_test.queue_sha()<>s.queue_sha
 OR EXISTS(SELECT FROM cba_invoice_prepare_test.observations WHERE execution_authorized OR activation_authorized OR release_authorized)
 THEN RAISE EXCEPTION 'CBA_INVOICE_PREPARE_FINAL_CUSTODY'; END IF;
 BEGIN
   UPDATE cba_invoice_prepare_test.observations SET observed=observed WHERE occurrence_at=s.anchor;
   RAISE EXCEPTION 'CBA_INVOICE_PREPARE_MUTATION_WAS_ACCEPTED';
 EXCEPTION WHEN raise_exception THEN
   IF SQLERRM<>'CBA_INVOICE_PREPARE_IMMUTABLE' THEN RAISE; END IF;
 END;
END $verify$;
SQL
 echo 'PR359_CBA_INVOICE_PREPARE_DURABLE_BINDING_PASS actual_zero_source=true synthetic_positive_source=true actual_positive_application_source=false exact_replay=true rescheduled_new_occurrence=true concurrent_overlap_observed=true rollback_retry=true conflict_quarantined=true queue_unchanged=true provider_attempts=0 execution_authorized=false activation_authorized=false release_authorized=false'
)
