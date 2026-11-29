#!/usr/bin/env bash
# Disposable PostgreSQL fixtures already created by the integration workflow.
# No hosted calls; no changes to application migration definitions.
set -Eeuo pipefail
[[ "${GITHUB_ACTIONS:-}" == true && "${PGPASSWORD:-}" == postgres && "$#" == 0 ]] || exit 2
tmp="$(mktemp -d)"
a_pid=''; b_pid=''
cleanup() {
 for pid in "$a_pid" "$b_pid"; do
  if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; fi
 done
 rm -rf "$tmp"
}
trap cleanup EXIT
db=company_account_delta_sync_test
run_sql() {
 psql -X -w -qAt -h 127.0.0.1 -p 5432 -U postgres -d "$db" -v ON_ERROR_STOP=1 -v VERBOSITY=verbose
}
run_sql <<'SQL'
DO $guard$ BEGIN
 IF current_database()<>'company_account_delta_sync_test'
 OR to_regprocedure('public.powerhub_publish_company_account_delta(bigint,bigint,bigint[],boolean)') IS NULL
 OR EXISTS(SELECT 1 FROM public.company_accounts WHERE id=390001)
 OR EXISTS(SELECT 1 FROM public.account_transactions WHERE id IN (390001,390002,390003,390004))
 THEN RAISE EXCEPTION 'disposable company concurrency fixture required'; END IF;
END $guard$;
INSERT INTO public.company_accounts(id,tenant_id,name,account_type,opening_balance,is_active)
VALUES(390001,1,'PR359 concurrent shared account','cash',100,true);
INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(1,390001,10),(1,390001,20);
SQL
# A holds actual trigger-produced scope locks. B uses a distinct ledger row
# on the other branch; no external pre-locking or injected sleep.
wait_pair() {
 local first="$1" second="$2" finish="$3" n blocked=0
 coproc WRITER { run_sql 2>"$tmp/a.err"; }
 a_pid="$WRITER_PID"
 local a_in="${WRITER[1]}" a_out="${WRITER[0]}"
 printf '%s\n' "SET application_name='pr359_delta_producer_a';" "SET statement_timeout='30s';" 'BEGIN;' "$first" "SELECT 'WRITER_HELD';" >&"$a_in"
 IFS= read -r -t 20 n <&"$a_out"
 [[ "$n" == WRITER_HELD ]]
 {
  printf '%s\n' "SET application_name='pr359_delta_producer_b';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$second" 'COMMIT;'
 } | run_sql >"$tmp/b.out" 2>"$tmp/b.err" &
 b_pid="$!"
 for i in $(seq 1 100); do
  n="$(run_sql <<'SQL'
SELECT count(*) FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid))
WHERE a.datname=current_database() AND b.datname=current_database()
 AND a.application_name='pr359_delta_producer_a' AND b.application_name='pr359_delta_producer_b'
 AND b.wait_event_type='Lock';
SQL
)"
  if [[ "$n" == 1 ]]; then blocked=1; break; fi
  sleep 0.1
 done
 [[ "$blocked" == 1 ]] || { cat "$tmp/a.err" "$tmp/b.err" >&2; exit 1; }
 printf '%s\n' "$finish;" '\q' >&"$a_in"
 if ! wait "$a_pid"; then cat "$tmp/a.err" >&2; exit 1; fi
 a_pid=''
 if ! wait "$b_pid"; then cat "$tmp/b.err" >&2; exit 1; fi
 b_pid=''
}
tx() {
 printf "INSERT INTO public.account_transactions(id,tenant_id,account_id,site_id,transaction_type,amount,description,reference_no) VALUES(%s,1,390001,%s,'deposit',%s,'PR359 concurrency fixture','PR359-%s');" "$1" "$2" "$3" "$1"
}
account_check() {
 local expected="$1" count="$2" outcome
 outcome="$(run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.account_transactions WHERE tenant_id=1 AND account_id=390001)<>$count
 OR (SELECT sum(amount)+100 FROM public.account_transactions WHERE tenant_id=1 AND account_id=390001) IS DISTINCT FROM $expected::numeric
 OR EXISTS(SELECT 1 FROM public.powerhub_sync_changes WHERE tenant_id=2 AND entity_type IN ('company_accounts','company_accounts_all') AND entity_id='390001')
 THEN RAISE EXCEPTION 'company concurrency committed ledger or tenant scope mismatch'; END IF;
END \$verify\$;
WITH scopes AS (
 SELECT site_id,entity_type FROM (VALUES(10::bigint),(20::bigint)) s(site_id)
 CROSS JOIN (VALUES('company_accounts'),('company_accounts_all')) e(entity_type)
), projections AS (
 SELECT s.*,public.powerhub_delta_sync_project_company_account(1,CASE WHEN s.entity_type='company_accounts' THEN s.site_id ELSE NULL END,390001) AS expected,
 (SELECT c.row_data FROM public.powerhub_sync_changes c WHERE c.tenant_id=1 AND c.site_id=s.site_id AND c.entity_type=s.entity_type AND c.entity_id='390001' ORDER BY c.cursor DESC LIMIT 1) AS published
 FROM scopes s
)
SELECT CASE WHEN count(*) FILTER(WHERE expected IS NOT NULL AND (expected->>'balance')::numeric=$expected)=4
 THEN CASE WHEN count(*) FILTER(WHERE published IS NOT DISTINCT FROM expected)=4 THEN 'MATCH' ELSE 'STALE' END ELSE 'INVALID' END FROM projections;
SQL
)"
 [[ "$outcome" == MATCH || "$outcome" == STALE ]] || { echo "invalid projection $outcome" >&2; exit 1; }
 # A stale projection is an explicitly open defect, not an acceptance PASS.
 echo "PR359_COMPANY_DELTA_$3=$outcome"
 if [[ "$3" == ROLLBACK ]]; then [[ "$outcome" == MATCH ]]; fi
}
wait_pair "$(tx 390001 10 7)" "$(tx 390002 20 11)" ROLLBACK
account_check 111 1 ROLLBACK
wait_pair "$(tx 390003 10 13)" "$(tx 390004 20 17)" COMMIT
account_check 141 3 COMMIT
echo PR359_COMPANY_DELTA_GLOBAL_ORDER_APPROVED=FALSE

# Actual supplier revision function, independent fixture from fuel RPC tests.
# This tests the revision helper, not the complete purchase/payment producer.
db=maintenance_phase_c_test
supplier="$(run_sql <<'SQL'
SELECT id FROM public.suppliers WHERE tenant_id=10 ORDER BY id LIMIT 1;
SQL
)"
[[ "$supplier" =~ ^[1-9][0-9]*$ ]]
revision() {
 run_sql <<'SQL'
SELECT coalesce((SELECT last_cursor FROM public.powerhub_sync_scope_state WHERE tenant_id=10 AND site_id=100 AND entity_type='supplier_ledger'),0);
SQL
}
# DO returns no tuples, allowing the common transaction harness to observe its marker.
bump="DO \$bump\$ BEGIN PERFORM public.powerhub_bump_supplier_ledger_revision(10,100,$supplier); END \$bump\$;"
before="$(revision)"
[[ "$before" =~ ^[0-9]+$ ]]
wait_pair "$bump" "$bump" ROLLBACK
[[ "$(revision)" == "$((before+1))" ]]
echo PR359_SUPPLIER_REVISION_HELPER_ROLLBACK_PASS
before="$(revision)"
wait_pair "$bump" "$bump" COMMIT
[[ "$(revision)" == "$((before+2))" ]]
run_sql <<'SQL'
DO $verify$ BEGIN
 IF EXISTS(SELECT 1 FROM public.powerhub_sync_changes WHERE tenant_id=10 AND site_id=100 AND entity_type='supplier_ledger')
 THEN RAISE EXCEPTION 'supplier revision leaked row journal'; END IF;
END $verify$;
SQL
echo PR359_SUPPLIER_REVISION_HELPER_COMMIT_PASS
echo PR359_SUPPLIER_FULL_PRODUCER_APPROVED=FALSE
