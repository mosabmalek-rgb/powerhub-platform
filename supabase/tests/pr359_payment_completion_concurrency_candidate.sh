#!/usr/bin/env bash
# Multi-session candidate only. Clone the existing disposable invoice fixture
# and use the exact same candidate definitions, not a second implementation.
set -Eeuo pipefail
[[ "$GITHUB_ACTIONS" == true && "$PGPASSWORD" == postgres && "$#" == 0 ]] || exit 2
db=pr359_payment_completion_concurrency_test
tmp="$(mktemp -d)"
a_pid=''; b_pid=''; created=0
psql_local() { psql -X -w -qAt -h 127.0.0.1 -p 5432 -U postgres -v ON_ERROR_STOP=1 "$@"; }
run_sql() { psql_local -d "$db" "$@"; }
cleanup() {
 for pid in "$a_pid" "$b_pid"; do
  if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; fi
 done
 if [[ "$created" == 1 ]]; then
  psql_local -d postgres -c 'DROP DATABASE pr359_payment_completion_concurrency_test WITH (FORCE)' || :
 fi
 rm -rf "$tmp"
}
trap cleanup EXIT
psql_local -d postgres -c 'CREATE DATABASE pr359_payment_completion_concurrency_test TEMPLATE invoice_issued_automation_test'
created=1
src=supabase/tests/pr359_payment_completion_atomic_queue_candidate.sql
# Fail if the source layout drifts. Preserve the existing single-session test.
[[ "$(grep -c '^DO \$verify\$$' "$src")" == 1 ]]
[[ "$(grep -c '^BEGIN;$' "$src")" == 1 ]]
[[ "$(grep -c '^CREATE TEMP TABLE candidate_' "$src")" == 3 ]]
[[ "$(grep -Fc '\ir ../migrations/0040_powerhub_invoice_share_links.sql' "$src")" == 1 ]]
awk '/^DO \$verify\$$/{exit} {print}' "$src" |
 sed -e "s/current_database()<>'invoice_issued_automation_test'/current_database()<>'pr359_payment_completion_concurrency_test'/g" \
     -e 's/pg_temp\./pr359_candidate./g' \
     -e 's/^CREATE TEMP TABLE candidate_/CREATE TABLE candidate_/' \
     -e 's|^\\ir ../migrations/0040_powerhub_invoice_share_links.sql$|\\i supabase/migrations/0040_powerhub_invoice_share_links.sql|' \
     -e '/^BEGIN;$/a CREATE SCHEMA pr359_candidate;\nSET LOCAL search_path=pr359_candidate,public,pg_temp;' >"$tmp/setup.sql"
printf 'COMMIT;\n' >>"$tmp/setup.sql"
run_sql -f "$tmp/setup.sql"
a="$(run_sql -c "INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type) SELECT 10,20,id,'PR359 multi-session completion','payment_received','automatic' FROM public.powerhub_message_templates WHERE tenant_id=10 AND event_type='invoice_issued' ORDER BY id LIMIT 1 RETURNING id")"
[[ "$a" =~ ^[1-9][0-9]*$ ]]
pending() { run_sql -c "SELECT coalesce(string_agg(payment_id::text,',' ORDER BY payment_id),'') FROM pr359_candidate.pending_completions(10,20,$a)"; }
start_a() {
 local command="$1" response
 coproc SESSION_A { run_sql 2>"$tmp/a.err"; }
 a_pid="$SESSION_A_PID"; a_in="${SESSION_A[1]}"; a_out="${SESSION_A[0]}"
 printf '%s\n' "SET application_name='pr359_completion_a';" "SET statement_timeout='45s';" 'BEGIN;' "$command" "SELECT 'A_HELD';" >&"$a_in"
 while IFS= read -r -t 25 response <&"$a_out"; do
  if [[ "$response" == A_HELD ]]; then return 0; fi
  printf '%s\n' "$response" >>"$tmp/a.out"
 done
 cat "$tmp/a.err" >&2; return 1
}
end_a() {
 printf '%s\n' "$1;" '\q' >&"$a_in"
 wait "$a_pid" || { cat "$tmp/a.err" >&2; return 1; }
 a_pid=''
}
race_b() {
 local command="$1" blocked=0
 { printf '%s\n' "SET application_name='pr359_completion_b';" "SET statement_timeout='40s';" "SET lock_timeout='30s';" "$command"; } |
  run_sql >"$tmp/b.out" 2>"$tmp/b.err" &
 b_pid="$!"
 for i in $(seq 1 100); do
  if [[ "$(run_sql -c "SELECT count(*) FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid)) WHERE a.datname=current_database() AND b.datname=current_database() AND a.application_name='pr359_completion_a' AND b.application_name='pr359_completion_b' AND b.wait_event_type='Lock'")" == 1 ]]; then blocked=1; break; fi
  sleep 0.1
 done
 [[ "$blocked" == 1 ]] || { cat "$tmp/a.err" "$tmp/b.err" >&2; return 1; }
 end_a COMMIT
 wait "$b_pid" || { cat "$tmp/b.err" >&2; return 1; }
 b_pid=''
}
[[ -z "$(pending)" ]]
# An older payment commits after a later payment has already been queued.
# A rollback of a completion must never publish a durable event.
start_a "UPDATE pr359_candidate.candidate_payments SET status='completed' WHERE id=2;"
run_sql -c "INSERT INTO pr359_candidate.candidate_payments VALUES(3,10,20,101,502,now(),now(),'completed')"
[[ "$(pending)" == 3 ]]
[[ "$(run_sql -c "SELECT pr359_candidate.claim_attempt(10,20,$a,'late')")" == 1 ]]
mid="$(run_sql -c "SELECT pr359_candidate.queue_completion(10,20,$a,'late',1,3,'fixture',repeat('a',64))")"
[[ "$mid" =~ ^[1-9][0-9]*$ && -z "$(pending)" ]]
end_a COMMIT
[[ "$(pending)" == 2 ]]
start_a "INSERT INTO pr359_candidate.candidate_payments VALUES(4,10,20,101,502,now(),now(),'completed');"
[[ "$(pending)" == 2 ]]
end_a ROLLBACK
[[ "$(run_sql -c 'SELECT count(*) FROM pr359_candidate.candidate_completions WHERE payment_id=4')" == 0 ]]
[[ "$(pending)" == 2 ]]
echo PR359_PAYMENT_LATE_COMMIT_DISCOVERY_CANDIDATE_PASS

# Another session races the same operation. It must return the existing
# message identity and must not create a second link or audit.
: >"$tmp/a.out"
start_a "SELECT pr359_candidate.queue_completion(10,20,$a,'late',1,2,'first fixture',repeat('b',64));"
race_b "SELECT pr359_candidate.queue_completion(10,20,$a,'late',1,2,'second fixture',repeat('c',64));"
[[ "$(cat "$tmp/a.out")" =~ ^[1-9][0-9]*$ ]]
[[ "$(cat "$tmp/a.out")" == "$(cat "$tmp/b.out")" ]]
[[ "$(run_sql -c "SELECT count(*) FROM public.invoice_share_links")" == 2 ]]
[[ "$(run_sql -c "SELECT count(*) FROM public.audit_logs")" == 2 ]]
[[ "$(run_sql -c "SELECT recipient FROM public.notification_messages WHERE tenant_id=10 AND operation_key='automation:$a:payment:2'")" == 'first fixture' ]]
echo PR359_PAYMENT_CONCURRENT_QUEUE_REPLAY_CANDIDATE_PASS
run_sql -c "SELECT pr359_candidate.finish_attempt(10,20,$a,'late',1)" >/dev/null

# Claim and takeover across real transactions; only one current owner.
: >"$tmp/a.out"
start_a "SELECT pr359_candidate.claim_attempt(10,20,$a,'race');"
race_b "SELECT coalesce(pr359_candidate.claim_attempt(10,20,$a,'race')::text,'denied');"
[[ "$(cat "$tmp/a.out")" == 1 && "$(cat "$tmp/b.out")" == denied ]]
run_sql -c "UPDATE pr359_candidate.candidate_runs SET lease_until=clock_timestamp()-interval '1 second' WHERE automation_id=$a AND occurrence='race'"
: >"$tmp/a.out"
start_a "SELECT pr359_candidate.claim_attempt(10,20,$a,'race');"
race_b "SELECT coalesce(pr359_candidate.claim_attempt(10,20,$a,'race')::text,'denied');"
[[ "$(cat "$tmp/a.out")" == 2 && "$(cat "$tmp/b.out")" == denied ]]
run_sql -c "SELECT pr359_candidate.finish_attempt(10,20,$a,'race',2)" >/dev/null
[[ "$(run_sql -c "SELECT status||':'||attempt FROM pr359_candidate.candidate_runs WHERE automation_id=$a AND occurrence='race'")" == completed:2 ]]
echo PR359_PRODUCER_MULTI_SESSION_CLAIM_CANDIDATE_PASS
echo PR359_PAYMENT_RUNTIME_INTEGRATION_APPROVED=FALSE
